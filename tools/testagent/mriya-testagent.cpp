/* Mriya test agent - remote hands on a test machine.
 *
 * The screensaver has to be measured where it is slow: a laptop with Intel
 * graphics, which is not the machine it is built on. This is a small Windows
 * program that runs there and does, over the local network, what a person at
 * that laptop would do by hand: take a new build, run it with arguments, and
 * hand back the log, the frame times and the pictures it dumped.
 *
 * It is deliberately one file with no dependencies beyond Windows itself, so
 * it can be copied to any test machine and double-clicked.
 *
 *   GET  /ping                      is anyone there
 *   GET  /info                      machine, GPU, displays, memory
 *   POST /upload?name=Mriya.scr     the build, as the request's body
 *   POST /run?args=...&timeout=120  run it; answers with a run id
 *   GET  /runs                      every run, newest first
 *   GET  /runs/7                    one run: state, exit code, output, GPU use
 *   GET  /files                     what is in the work folder
 *   GET  /file?name=shot.png        one file, as it is
 *   POST /kill                      stop the run that is going
 *   POST /clean                     empty the work folder
 *
 * Every call but /ping needs the token: ?t=<token>, shown in the window and
 * kept in token.txt beside the program. The agent accepts a program from the
 * network and runs it, so it is meant for a test machine on a network you
 * trust, started when it is wanted and closed when it is not.
 */
#define WIN32_LEAN_AND_MEAN
#define _WIN32_WINNT 0x0A00
#include <winsock2.h>
#include <ws2tcpip.h>
#include <windows.h>
#include <psapi.h>
#include <pdh.h>
#include <pdhmsg.h>
#include <dxgi1_4.h>
#include <shellapi.h>
#include <stdio.h>
#include <string>
#include <vector>
#include <deque>
#include <mutex>
#include <thread>
#include <atomic>
#include <algorithm>

#pragma comment(lib, "ws2_32")
#pragma comment(lib, "pdh")
#pragma comment(lib, "dxgi")

static const int   AGENT_VERSION = 2;
static const char *AGENT_NAME    = "mriya-testagent";

/* ---------------------------------------------------------------- strings */

static std::string wide_to_utf8(const wchar_t *w) {
    if (!w || !*w) return std::string();
    int n = WideCharToMultiByte(CP_UTF8, 0, w, -1, NULL, 0, NULL, NULL);
    std::string s((size_t)(n > 0 ? n - 1 : 0), '\0');
    if (n > 1) WideCharToMultiByte(CP_UTF8, 0, w, -1, &s[0], n, NULL, NULL);
    return s;
}

static std::wstring utf8_to_wide(const std::string &s) {
    if (s.empty()) return std::wstring();
    int n = MultiByteToWideChar(CP_UTF8, 0, s.c_str(), (int)s.size(), NULL, 0);
    std::wstring w((size_t)n, L'\0');
    MultiByteToWideChar(CP_UTF8, 0, s.c_str(), (int)s.size(), &w[0], n);
    return w;
}

static std::string fmt(const char *f, ...) {
    char buf[4096];
    va_list ap;
    va_start(ap, f);
    _vsnprintf_s(buf, sizeof buf, _TRUNCATE, f, ap);
    va_end(ap);
    return std::string(buf);
}

/* A JSON string, with the few characters that must not go in raw taken out. */
static std::string json_str(const std::string &in) {
    std::string o = "\"";
    for (unsigned char c : in) {
        switch (c) {
        case '"':  o += "\\\""; break;
        case '\\': o += "\\\\"; break;
        case '\n': o += "\\n"; break;
        case '\r': o += "\\r"; break;
        case '\t': o += "\\t"; break;
        default:
            if (c < 0x20) o += fmt("\\u%04x", c);
            else o += (char)c;
        }
    }
    return o + "\"";
}

static std::string url_decode(const std::string &s) {
    std::string o;
    for (size_t i = 0; i < s.size(); ++i) {
        if (s[i] == '%' && i + 2 < s.size()) {
            auto hex = [](char c) -> int {
                if (c >= '0' && c <= '9') return c - '0';
                if (c >= 'a' && c <= 'f') return c - 'a' + 10;
                if (c >= 'A' && c <= 'F') return c - 'A' + 10;
                return -1;
            };
            int a = hex(s[i + 1]), b = hex(s[i + 2]);
            if (a >= 0 && b >= 0) { o += (char)(a * 16 + b); i += 2; continue; }
        }
        if (s[i] == '+') { o += ' '; continue; }
        o += s[i];
    }
    return o;
}

/* ------------------------------------------------------------------- log */

static std::mutex              g_log_mutex;
static std::deque<std::string> g_log_lines;
static HWND                    g_log_window = NULL;
static std::atomic<bool>       g_log_dirty{false};

static void logf(const char *f, ...) {
    char buf[2048];
    va_list ap;
    va_start(ap, f);
    _vsnprintf_s(buf, sizeof buf, _TRUNCATE, f, ap);
    va_end(ap);
    SYSTEMTIME t;
    GetLocalTime(&t);
    std::string line = fmt("%02d:%02d:%02d  %s", t.wHour, t.wMinute, t.wSecond, buf);
    {
        std::lock_guard<std::mutex> lock(g_log_mutex);
        g_log_lines.push_back(line);
        while (g_log_lines.size() > 500) g_log_lines.pop_front();
    }
    g_log_dirty = true;
    OutputDebugStringA((line + "\n").c_str());
}

/* ------------------------------------------------------------ the machine */

struct GpuInfo {
    std::string name;
    uint64_t    dedicated = 0;     /* bytes of its own memory */
    uint64_t    shared = 0;        /* bytes it may borrow from system RAM */
};

struct DisplayInfo {
    std::string name;
    int w = 0, h = 0, hz = 0;
    bool primary = false;
};

struct Machine {
    std::string              host, os, cpu;
    uint64_t                 ram = 0;
    std::vector<GpuInfo>     gpus;
    std::vector<DisplayInfo> displays;
};

static Machine gather_machine(void) {
    Machine m;

    wchar_t host[256] = L"";
    DWORD hn = 256;
    GetComputerNameW(host, &hn);
    m.host = wide_to_utf8(host);

    /* The build number is the honest answer about which Windows this is:
     * GetVersionEx lies to programs without a manifest. */
    {
        HMODULE nt = GetModuleHandleW(L"ntdll.dll");
        typedef LONG (WINAPI *RtlGetVersionFn)(PRTL_OSVERSIONINFOW);
        RtlGetVersionFn rtl = nt ? (RtlGetVersionFn)(void *)GetProcAddress(nt, "RtlGetVersion") : NULL;
        RTL_OSVERSIONINFOW vi;
        ZeroMemory(&vi, sizeof vi);
        vi.dwOSVersionInfoSize = sizeof vi;
        if (rtl && rtl(&vi) == 0)
            m.os = fmt("Windows %lu.%lu build %lu", vi.dwMajorVersion, vi.dwMinorVersion, vi.dwBuildNumber);
        else
            m.os = "Windows";
    }

    {
        HKEY k;
        wchar_t name[256] = L"";
        DWORD sz = sizeof name;
        if (RegOpenKeyExW(HKEY_LOCAL_MACHINE, L"HARDWARE\\DESCRIPTION\\System\\CentralProcessor\\0",
                          0, KEY_READ, &k) == ERROR_SUCCESS) {
            if (RegQueryValueExW(k, L"ProcessorNameString", NULL, NULL, (LPBYTE)name, &sz) == ERROR_SUCCESS)
                m.cpu = wide_to_utf8(name);
            RegCloseKey(k);
        }
    }

    MEMORYSTATUSEX ms;
    ms.dwLength = sizeof ms;
    if (GlobalMemoryStatusEx(&ms)) m.ram = ms.ullTotalPhys;

    /* The adapters, through DXGI: the name the driver gives, and how much
     * memory it has of its own. On integrated graphics the dedicated figure
     * is small and the shared one is what matters. */
    {
        IDXGIFactory1 *factory = NULL;
        if (SUCCEEDED(CreateDXGIFactory1(__uuidof(IDXGIFactory1), (void **)&factory)) && factory) {
            for (UINT i = 0;; ++i) {
                IDXGIAdapter1 *ad = NULL;
                if (factory->EnumAdapters1(i, &ad) == DXGI_ERROR_NOT_FOUND) break;
                DXGI_ADAPTER_DESC1 d;
                if (ad && SUCCEEDED(ad->GetDesc1(&d))) {
                    /* the software renderer is not a graphics card */
                    if (!(d.Flags & DXGI_ADAPTER_FLAG_SOFTWARE)) {
                        GpuInfo g;
                        g.name = wide_to_utf8(d.Description);
                        g.dedicated = d.DedicatedVideoMemory;
                        g.shared = d.SharedSystemMemory;
                        m.gpus.push_back(g);
                    }
                }
                if (ad) ad->Release();
            }
            factory->Release();
        }
    }

    for (int i = 0;; ++i) {
        DISPLAY_DEVICEW dd;
        ZeroMemory(&dd, sizeof dd);
        dd.cb = sizeof dd;
        if (!EnumDisplayDevicesW(NULL, (DWORD)i, &dd, 0)) break;
        if (!(dd.StateFlags & DISPLAY_DEVICE_ATTACHED_TO_DESKTOP)) continue;
        DEVMODEW dm;
        ZeroMemory(&dm, sizeof dm);
        dm.dmSize = sizeof dm;
        if (!EnumDisplaySettingsW(dd.DeviceName, ENUM_CURRENT_SETTINGS, &dm)) continue;
        DisplayInfo di;
        di.name = wide_to_utf8(dd.DeviceString);
        di.w = (int)dm.dmPelsWidth;
        di.h = (int)dm.dmPelsHeight;
        di.hz = (int)dm.dmDisplayFrequency;
        di.primary = (dd.StateFlags & DISPLAY_DEVICE_PRIMARY_DEVICE) != 0;
        m.displays.push_back(di);
    }
    return m;
}

static std::string machine_json(const Machine &m) {
    std::string j = "{\n";
    j += "  \"agent\": " + json_str(AGENT_NAME) + ",\n";
    j += fmt("  \"version\": %d,\n", AGENT_VERSION);
    j += "  \"host\": " + json_str(m.host) + ",\n";
    j += "  \"os\": " + json_str(m.os) + ",\n";
    j += "  \"cpu\": " + json_str(m.cpu) + ",\n";
    j += fmt("  \"ram_mb\": %llu,\n", (unsigned long long)(m.ram / (1024 * 1024)));
    j += "  \"gpus\": [";
    for (size_t i = 0; i < m.gpus.size(); ++i) {
        j += fmt("%s\n    {\"name\": %s, \"dedicated_mb\": %llu, \"shared_mb\": %llu}",
                 i ? "," : "", json_str(m.gpus[i].name).c_str(),
                 (unsigned long long)(m.gpus[i].dedicated / (1024 * 1024)),
                 (unsigned long long)(m.gpus[i].shared / (1024 * 1024)));
    }
    j += m.gpus.empty() ? "]," : "\n  ],";
    j += "\n  \"displays\": [";
    for (size_t i = 0; i < m.displays.size(); ++i) {
        j += fmt("%s\n    {\"name\": %s, \"w\": %d, \"h\": %d, \"hz\": %d, \"primary\": %s}",
                 i ? "," : "", json_str(m.displays[i].name).c_str(), m.displays[i].w,
                 m.displays[i].h, m.displays[i].hz, m.displays[i].primary ? "true" : "false");
    }
    j += m.displays.empty() ? "]\n" : "\n  ]\n";
    j += "}\n";
    return j;
}

/* --------------------------------------------------- the GPU, while it runs
 *
 * Task Manager's own figures come from performance counters, and they are the
 * only ones that report another process's use of the GPU. The instances are
 * named pid_1234_luid_..., so every instance belonging to the run is summed:
 * one process can have several.
 */
struct GpuSampler {
    PDH_HQUERY   query = NULL;
    PDH_HCOUNTER dedicated = NULL, shared = NULL, util = NULL;
    bool         ok = false;
    bool         found = false;     /* the process has shown up in the counters */

    bool start(DWORD pid) {
        if (PdhOpenQueryW(NULL, 0, &query) != ERROR_SUCCESS) return false;
        std::wstring p = utf8_to_wide(fmt("pid_%lu_", pid));
        std::wstring dpath = L"\\GPU Process Memory(" + p + L"*)\\Dedicated Usage";
        std::wstring spath = L"\\GPU Process Memory(" + p + L"*)\\Shared Usage";
        std::wstring upath = L"\\GPU Engine(" + p + L"*engtype_3D)\\Utilization Percentage";
        PdhAddEnglishCounterW(query, dpath.c_str(), 0, &dedicated);
        PdhAddEnglishCounterW(query, spath.c_str(), 0, &shared);
        PdhAddEnglishCounterW(query, upath.c_str(), 0, &util);
        ok = PdhCollectQueryData(query) == ERROR_SUCCESS;
        return ok;
    }

    /* The sum over every instance, in bytes (or percent, for the engine). */
    double sum(PDH_HCOUNTER c) {
        if (!c) return 0.0;
        DWORD size = 0, count = 0;
        PDH_STATUS st = PdhGetFormattedCounterArrayW(c, PDH_FMT_DOUBLE, &size, &count, NULL);
        if (st != PDH_MORE_DATA || size == 0) return 0.0;
        std::vector<unsigned char> buf(size);
        PDH_FMT_COUNTERVALUE_ITEM_W *items = (PDH_FMT_COUNTERVALUE_ITEM_W *)buf.data();
        if (PdhGetFormattedCounterArrayW(c, PDH_FMT_DOUBLE, &size, &count, items) != ERROR_SUCCESS)
            return 0.0;
        double total = 0.0;
        for (DWORD i = 0; i < count; ++i)
            if (items[i].FmtValue.CStatus == PDH_CSTATUS_VALID_DATA ||
                items[i].FmtValue.CStatus == PDH_CSTATUS_NEW_DATA)
                total += items[i].FmtValue.doubleValue;
        return total;
    }

    /* The wildcard is expanded once, when the counter is added, and a process
     * has no GPU instances until it has made a context. So until something is
     * found the counters are added afresh every time. */
    void sample(DWORD pid, double *ded_mb, double *shr_mb, double *gpu_pct) {
        if (!found) { stop(); start(pid); }
        if (!ok || PdhCollectQueryData(query) != ERROR_SUCCESS) return;
        *ded_mb = sum(dedicated) / (1024.0 * 1024.0);
        *shr_mb = sum(shared) / (1024.0 * 1024.0);
        if (*ded_mb > 0.0 || *shr_mb > 0.0) found = true;
        *gpu_pct = sum(util);
    }

    void stop(void) {
        if (query) PdhCloseQuery(query);
        query = NULL;
        dedicated = shared = util = NULL;
        ok = false;
    }
};

/* ------------------------------------------------------------------- runs */

struct Run {
    int         id = 0;
    std::string args;
    std::string exe;
    std::string out_file;       /* what it printed */
    std::string log_file;       /* the screensaver's own log, if it wrote one */
    std::string state = "starting";   /* starting | running | done | timeout | failed | killed */
    DWORD       pid = 0;
    int         exit_code = -1;
    double      seconds = 0.0;
    /* what the GPU was doing while it ran */
    double      vram_peak_mb = 0.0, vram_last_mb = 0.0;
    double      shared_peak_mb = 0.0;
    double      gpu_busy_peak = 0.0;
    int         samples = 0;
};

static std::mutex       g_runs_mutex;
static std::vector<Run> g_runs;
static std::atomic<int> g_next_run_id{1};
static HANDLE           g_job = NULL;              /* kills children with the parent */
static std::atomic<DWORD> g_running_pid{0};
static HANDLE           g_running_process = NULL;
static std::mutex       g_process_mutex;

static std::string g_work_dir;      /* where builds and results live */
static std::string g_token;

static Run *find_run(int id) {
    for (auto &r : g_runs) if (r.id == id) return &r;
    return NULL;
}

static std::string run_json(const Run &r) {
    std::string j = "{";
    j += fmt("\"id\": %d, ", r.id);
    j += "\"state\": " + json_str(r.state) + ", ";
    j += "\"exe\": " + json_str(r.exe) + ", ";
    j += "\"args\": " + json_str(r.args) + ", ";
    j += fmt("\"pid\": %lu, ", r.pid);
    j += fmt("\"exit_code\": %d, ", r.exit_code);
    j += fmt("\"seconds\": %.2f, ", r.seconds);
    j += fmt("\"vram_peak_mb\": %.1f, ", r.vram_peak_mb);
    j += fmt("\"vram_last_mb\": %.1f, ", r.vram_last_mb);
    j += fmt("\"shared_peak_mb\": %.1f, ", r.shared_peak_mb);
    j += fmt("\"gpu_busy_peak\": %.1f, ", r.gpu_busy_peak);
    j += fmt("\"samples\": %d, ", r.samples);
    j += "\"out_file\": " + json_str(r.out_file) + ", ";
    j += "\"log_file\": " + json_str(r.log_file);
    j += "}";
    return j;
}

static std::string read_file(const std::string &path, size_t limit, bool *truncated) {
    if (truncated) *truncated = false;
    HANDLE h = CreateFileA(path.c_str(), GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                           NULL, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, NULL);
    if (h == INVALID_HANDLE_VALUE) return std::string();
    LARGE_INTEGER sz;
    sz.QuadPart = 0;
    GetFileSizeEx(h, &sz);
    uint64_t total = (uint64_t)sz.QuadPart;
    uint64_t want = total;
    uint64_t from = 0;
    if (limit && total > limit) {
        /* the end of a log is the interesting part */
        want = limit;
        from = total - limit;
        if (truncated) *truncated = true;
    }
    LARGE_INTEGER mv;
    mv.QuadPart = (LONGLONG)from;
    SetFilePointerEx(h, mv, NULL, FILE_BEGIN);
    std::string s((size_t)want, '\0');
    DWORD got = 0;
    if (want) ReadFile(h, &s[0], (DWORD)want, &got, NULL);
    s.resize(got);
    CloseHandle(h);
    return s;
}

/* The screensaver writes its own diagnostics to %LOCALAPPDATA%\Mriya. When a
 * run did not say --log, that file is still the best record of it. */
static std::string mriya_last_run_log(void) {
    char base[MAX_PATH] = "";
    if (!GetEnvironmentVariableA("LOCALAPPDATA", base, MAX_PATH)) return std::string();
    return std::string(base) + "\\Mriya\\last-run.log";
}

static void watch_run(int id, HANDLE process, DWORD pid, int timeout_s) {
    GpuSampler gpu;
    gpu.start(pid);
    ULONGLONG t0 = GetTickCount64();
    bool timed_out = false;
    for (;;) {
        DWORD w = WaitForSingleObject(process, 250);
        double ded = 0, shr = 0, pct = 0;
        gpu.sample(pid, &ded, &shr, &pct);
        {
            std::lock_guard<std::mutex> lock(g_runs_mutex);
            Run *r = find_run(id);
            if (r) {
                if (ded > 0 || shr > 0) {
                    r->vram_last_mb = ded;
                    if (ded > r->vram_peak_mb) r->vram_peak_mb = ded;
                    if (shr > r->shared_peak_mb) r->shared_peak_mb = shr;
                    if (pct > r->gpu_busy_peak) r->gpu_busy_peak = pct;
                    r->samples++;
                }
                r->state = "running";
                r->seconds = (double)(GetTickCount64() - t0) / 1000.0;
            }
        }
        if (w == WAIT_OBJECT_0) break;
        if (timeout_s > 0 && (GetTickCount64() - t0) > (ULONGLONG)timeout_s * 1000ull) {
            timed_out = true;
            TerminateProcess(process, 1);
            WaitForSingleObject(process, 2000);
            break;
        }
    }
    gpu.stop();

    DWORD code = 0;
    GetExitCodeProcess(process, &code);
    std::string copied_log;
    {
        /* keep the screensaver's own log beside the run's output */
        std::string src = mriya_last_run_log();
        if (!src.empty()) {
            std::string dst = g_work_dir + fmt("\\run_%d_mriya.log", id);
            if (CopyFileA(src.c_str(), dst.c_str(), FALSE)) copied_log = fmt("run_%d_mriya.log", id);
        }
    }
    {
        std::lock_guard<std::mutex> lock(g_runs_mutex);
        Run *r = find_run(id);
        if (r) {
            r->exit_code = (int)code;
            r->seconds = (double)(GetTickCount64() - t0) / 1000.0;
            if (r->state != "killed") r->state = timed_out ? "timeout" : "done";
            if (!copied_log.empty()) r->log_file = copied_log;
        }
    }
    {
        std::lock_guard<std::mutex> lock(g_process_mutex);
        if (g_running_process == process) g_running_process = NULL;
    }
    g_running_pid = 0;
    CloseHandle(process);
    logf("run %d finished: exit %lu after %.1fs", id, code, (double)(GetTickCount64() - t0) / 1000.0);
}

static bool safe_name(const std::string &n) {
    if (n.empty() || n.size() > 120) return false;
    if (n.find("..") != std::string::npos) return false;
    for (char c : n)
        if (c == '/' || c == '\\' || c == ':' || c == '*' || c == '?' || c == '"' ||
            c == '<' || c == '>' || c == '|')
            return false;
    return true;
}

/* ------------------------------------------------------------------ http */

struct Request {
    std::string method, path, query, body;
    bool        form_body = false;    /* the body is key=value&..., not a file */

    static std::string find_in(const std::string &s, const std::string &key) {
        size_t at = 0;
        while (at < s.size()) {
            size_t amp = s.find('&', at);
            std::string pair = s.substr(at, amp == std::string::npos ? std::string::npos : amp - at);
            size_t eq = pair.find('=');
            if (eq != std::string::npos && pair.substr(0, eq) == key)
                return url_decode(pair.substr(eq + 1));
            if (amp == std::string::npos) break;
            at = amp + 1;
        }
        return std::string();
    }

    /* A long argument list does not belong in a URL, so a form body carries
     * the same names: the query is looked at first, then the body. */
    std::string param(const std::string &key) const {
        std::string v = find_in(query, key);
        if (!v.empty() || !form_body) return v;
        return find_in(body, key);
    }
};

static void send_all(SOCKET s, const char *data, size_t n) {
    size_t sent = 0;
    while (sent < n) {
        int k = send(s, data + sent, (int)std::min<size_t>(n - sent, 1 << 16), 0);
        if (k <= 0) return;
        sent += (size_t)k;
    }
}

static void respond(SOCKET s, int code, const char *type, const std::string &body) {
    const char *what = code == 200 ? "OK" : code == 404 ? "Not Found" :
                       code == 403 ? "Forbidden" : code == 400 ? "Bad Request" : "Error";
    std::string head = fmt("HTTP/1.1 %d %s\r\nContent-Type: %s\r\nContent-Length: %llu\r\n"
                           "Access-Control-Allow-Origin: *\r\nConnection: close\r\n\r\n",
                           code, what, type, (unsigned long long)body.size());
    send_all(s, head.c_str(), head.size());
    send_all(s, body.data(), body.size());
}

static void respond_file(SOCKET s, const std::string &path, const std::string &name) {
    std::string body = read_file(path, 0, NULL);
    if (body.empty()) {
        HANDLE h = CreateFileA(path.c_str(), GENERIC_READ, FILE_SHARE_READ, NULL, OPEN_EXISTING, 0, NULL);
        if (h == INVALID_HANDLE_VALUE) { respond(s, 404, "text/plain", "no such file\n"); return; }
        CloseHandle(h);
    }
    const char *type = "application/octet-stream";
    auto ends = [&](const char *e) {
        size_t n = strlen(e);
        return name.size() >= n && _stricmp(name.c_str() + name.size() - n, e) == 0;
    };
    if (ends(".png")) type = "image/png";
    else if (ends(".log") || ends(".txt") || ends(".csv")) type = "text/plain; charset=utf-8";
    else if (ends(".json")) type = "application/json";
    respond(s, 200, type, body);
}

static std::string start_run(const std::string &exe_name, const std::string &args, int timeout_s,
                             std::string *error) {
    std::string exe = g_work_dir + "\\" + exe_name;
    if (GetFileAttributesA(exe.c_str()) == INVALID_FILE_ATTRIBUTES) {
        *error = "no such build in the work folder: " + exe_name;
        return std::string();
    }
    if (g_running_pid != 0) {
        *error = "a run is already going; POST /kill first";
        return std::string();
    }

    int id = g_next_run_id++;
    Run r;
    r.id = id;
    r.exe = exe_name;
    r.args = args;
    r.out_file = fmt("run_%d_out.txt", id);

    std::string out_path = g_work_dir + "\\" + r.out_file;
    SECURITY_ATTRIBUTES sa;
    sa.nLength = sizeof sa;
    sa.lpSecurityDescriptor = NULL;
    sa.bInheritHandle = TRUE;
    HANDLE out = CreateFileA(out_path.c_str(), GENERIC_WRITE, FILE_SHARE_READ, &sa,
                             CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, NULL);

    STARTUPINFOA si;
    ZeroMemory(&si, sizeof si);
    si.cb = sizeof si;
    if (out != INVALID_HANDLE_VALUE) {
        si.dwFlags = STARTF_USESTDHANDLES;
        si.hStdOutput = out;
        si.hStdError = out;
        si.hStdInput = NULL;
    }
    PROCESS_INFORMATION pi;
    ZeroMemory(&pi, sizeof pi);

    /* A screensaver is a GUI program: nothing it prints reaches a pipe unless
     * it was told to log to a file, so the command line usually carries
     * --log. The redirection is kept anyway for console tools. */
    std::string cmd = "\"" + exe + "\" " + args;
    std::vector<char> cmdbuf(cmd.begin(), cmd.end());
    cmdbuf.push_back('\0');

    BOOL ok = CreateProcessA(NULL, cmdbuf.data(), NULL, NULL, TRUE,
                             CREATE_NEW_PROCESS_GROUP, NULL, g_work_dir.c_str(), &si, &pi);
    if (out != INVALID_HANDLE_VALUE) CloseHandle(out);
    if (!ok) {
        *error = fmt("could not start it: error %lu", GetLastError());
        return std::string();
    }
    if (g_job) AssignProcessToJobObject(g_job, pi.hProcess);
    CloseHandle(pi.hThread);

    r.pid = pi.dwProcessId;
    r.state = "running";
    {
        std::lock_guard<std::mutex> lock(g_runs_mutex);
        g_runs.push_back(r);
    }
    {
        std::lock_guard<std::mutex> lock(g_process_mutex);
        g_running_process = pi.hProcess;
    }
    g_running_pid = pi.dwProcessId;
    logf("run %d: %s %s", id, exe_name.c_str(), args.c_str());
    std::thread(watch_run, id, pi.hProcess, pi.dwProcessId, timeout_s).detach();
    return fmt("{\"id\": %d, \"pid\": %lu}\n", id, pi.dwProcessId);
}

static const char *HELP =
    "mriya-testagent\n\n"
    "GET  /ping\n"
    "GET  /info?t=TOKEN\n"
    "POST /upload?t=TOKEN&name=Mriya.scr      (the file as the body)\n"
    "POST /run?t=TOKEN&exe=Mriya.scr&args=... [&timeout=120]\n"
    "GET  /runs?t=TOKEN        GET /runs/<id>?t=TOKEN [&tail=20000]\n"
    "GET  /files?t=TOKEN       GET /file?t=TOKEN&name=run_1_out.txt\n"
    "POST /kill?t=TOKEN        POST /clean?t=TOKEN\n";

static void handle(SOCKET s, const Request &req, const Machine &machine) {
    /* /ping says who is listening without the token, so the connection can be
     * found before anything else is tried. */
    if (req.path == "/ping") {
        respond(s, 200, "text/plain",
                fmt("%s %d %s\n", AGENT_NAME, AGENT_VERSION, machine.host.c_str()));
        return;
    }
    if (req.path == "/" || req.path == "/help") {
        respond(s, 200, "text/plain", HELP);
        return;
    }
    if (req.param("t") != g_token) {
        logf("refused %s %s (wrong token)", req.method.c_str(), req.path.c_str());
        respond(s, 403, "text/plain", "the token is wrong; it is shown in the agent's window\n");
        return;
    }

    if (req.path == "/info") {
        respond(s, 200, "application/json", machine_json(machine));
        return;
    }

    if (req.path == "/upload" && req.method == "POST") {
        std::string name = req.param("name");
        if (!safe_name(name)) { respond(s, 400, "text/plain", "bad name\n"); return; }
        std::string path = g_work_dir + "\\" + name;
        HANDLE h = CreateFileA(path.c_str(), GENERIC_WRITE, 0, NULL, CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, NULL);
        if (h == INVALID_HANDLE_VALUE) {
            respond(s, 400, "text/plain", fmt("cannot write it: error %lu\n", GetLastError()));
            return;
        }
        DWORD wrote = 0;
        if (!req.body.empty()) WriteFile(h, req.body.data(), (DWORD)req.body.size(), &wrote, NULL);
        CloseHandle(h);
        logf("upload: %s, %llu bytes", name.c_str(), (unsigned long long)req.body.size());
        respond(s, 200, "application/json",
                fmt("{\"name\": %s, \"bytes\": %lu}\n", json_str(name).c_str(), wrote));
        return;
    }

    if (req.path == "/run" && req.method == "POST") {
        std::string exe = req.param("exe");
        if (exe.empty()) exe = "Mriya.scr";
        if (!safe_name(exe)) { respond(s, 400, "text/plain", "bad exe name\n"); return; }
        std::string args = req.param("args");
        /* a plain body, not a form, is the argument list as it stands */
        if (args.empty() && !req.form_body) args = req.body;
        int timeout_s = atoi(req.param("timeout").c_str());
        if (timeout_s <= 0) timeout_s = 180;
        std::string error;
        std::string answer = start_run(exe, args, timeout_s, &error);
        if (answer.empty()) respond(s, 400, "text/plain", error + "\n");
        else respond(s, 200, "application/json", answer);
        return;
    }

    if (req.path == "/kill" && req.method == "POST") {
        HANDLE p = NULL;
        {
            std::lock_guard<std::mutex> lock(g_process_mutex);
            p = g_running_process;
        }
        if (!p) { respond(s, 200, "text/plain", "nothing is running\n"); return; }
        TerminateProcess(p, 1);
        {
            std::lock_guard<std::mutex> lock(g_runs_mutex);
            for (auto &r : g_runs)
                if (r.pid == g_running_pid) r.state = "killed";
        }
        logf("killed the run that was going");
        respond(s, 200, "text/plain", "killed\n");
        return;
    }

    if (req.path == "/runs" || req.path.rfind("/runs/", 0) == 0) {
        std::lock_guard<std::mutex> lock(g_runs_mutex);
        if (req.path == "/runs") {
            std::string j = "[";
            for (size_t i = g_runs.size(); i-- > 0;) {
                j += (j.size() > 1 ? ",\n " : "\n ") + run_json(g_runs[i]);
            }
            j += g_runs.empty() ? "]\n" : "\n]\n";
            respond(s, 200, "application/json", j);
            return;
        }
        int id = atoi(req.path.c_str() + 6);
        Run *r = find_run(id);
        if (!r) { respond(s, 404, "text/plain", "no such run\n"); return; }
        size_t tail = (size_t)atoi(req.param("tail").c_str());
        if (tail == 0) tail = 20000;
        bool cut_out = false, cut_log = false;
        std::string out = read_file(g_work_dir + "\\" + r->out_file, tail, &cut_out);
        std::string lg = r->log_file.empty() ? std::string()
                                             : read_file(g_work_dir + "\\" + r->log_file, tail, &cut_log);
        std::string j = run_json(*r);
        j.pop_back();                     /* reopen the object to add the text */
        j += ", \"out_truncated\": " + std::string(cut_out ? "true" : "false");
        j += ", \"out\": " + json_str(out);
        j += ", \"log_truncated\": " + std::string(cut_log ? "true" : "false");
        j += ", \"log\": " + json_str(lg);
        j += "}\n";
        respond(s, 200, "application/json", j);
        return;
    }

    if (req.path == "/files") {
        std::string j = "[";
        WIN32_FIND_DATAA fd;
        HANDLE h = FindFirstFileA((g_work_dir + "\\*").c_str(), &fd);
        bool first = true;
        if (h != INVALID_HANDLE_VALUE) {
            do {
                if (fd.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) continue;
                uint64_t sz = ((uint64_t)fd.nFileSizeHigh << 32) | fd.nFileSizeLow;
                j += fmt("%s\n {\"name\": %s, \"bytes\": %llu}", first ? "" : ",",
                         json_str(fd.cFileName).c_str(), (unsigned long long)sz);
                first = false;
            } while (FindNextFileA(h, &fd));
            FindClose(h);
        }
        j += first ? "]\n" : "\n]\n";
        respond(s, 200, "application/json", j);
        return;
    }

    if (req.path == "/file") {
        std::string name = req.param("name");
        if (!safe_name(name)) { respond(s, 400, "text/plain", "bad name\n"); return; }
        respond_file(s, g_work_dir + "\\" + name, name);
        return;
    }

    if (req.path == "/clean" && req.method == "POST") {
        WIN32_FIND_DATAA fd;
        HANDLE h = FindFirstFileA((g_work_dir + "\\*").c_str(), &fd);
        int n = 0;
        if (h != INVALID_HANDLE_VALUE) {
            do {
                if (fd.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) continue;
                if (DeleteFileA((g_work_dir + "\\" + fd.cFileName).c_str())) n++;
            } while (FindNextFileA(h, &fd));
            FindClose(h);
        }
        {
            std::lock_guard<std::mutex> lock(g_runs_mutex);
            g_runs.clear();
        }
        logf("work folder emptied: %d files", n);
        respond(s, 200, "application/json", fmt("{\"deleted\": %d}\n", n));
        return;
    }

    respond(s, 404, "text/plain", "no such thing here\n");
}

static bool recv_request(SOCKET s, Request *req) {
    std::string buf;
    char tmp[8192];
    size_t header_end = std::string::npos;
    /* the head first, to learn how long the body is */
    while (header_end == std::string::npos) {
        int n = recv(s, tmp, sizeof tmp, 0);
        if (n <= 0) return false;
        buf.append(tmp, (size_t)n);
        header_end = buf.find("\r\n\r\n");
        if (buf.size() > (1u << 20) && header_end == std::string::npos) return false;
    }
    std::string head = buf.substr(0, header_end);
    size_t line_end = head.find("\r\n");
    std::string line = head.substr(0, line_end);
    size_t sp1 = line.find(' ');
    size_t sp2 = line.find(' ', sp1 == std::string::npos ? 0 : sp1 + 1);
    if (sp1 == std::string::npos || sp2 == std::string::npos) return false;
    req->method = line.substr(0, sp1);
    std::string target = line.substr(sp1 + 1, sp2 - sp1 - 1);
    size_t q = target.find('?');
    req->path = q == std::string::npos ? target : target.substr(0, q);
    req->query = q == std::string::npos ? std::string() : target.substr(q + 1);

    uint64_t length = 0;
    {
        size_t at = line_end;
        while (at != std::string::npos && at < head.size()) {
            size_t next = head.find("\r\n", at + 2);
            std::string h = head.substr(at + 2, next == std::string::npos ? std::string::npos : next - at - 2);
            if (h.size() > 15 && _strnicmp(h.c_str(), "Content-Length:", 15) == 0)
                length = _strtoui64(h.c_str() + 15, NULL, 10);
            if (h.size() > 13 && _strnicmp(h.c_str(), "Content-Type:", 13) == 0 &&
                h.find("x-www-form-urlencoded") != std::string::npos)
                req->form_body = true;
            at = next;
        }
    }
    /* a build is tens of megabytes; anything beyond a hundred is a mistake */
    if (length > (100ull << 20)) return false;
    req->body = buf.substr(header_end + 4);
    while (req->body.size() < length) {
        int n = recv(s, tmp, sizeof tmp, 0);
        if (n <= 0) break;
        req->body.append(tmp, (size_t)n);
    }
    return true;
}

static void server_thread(int port, Machine machine) {
    SOCKET listener = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP);
    if (listener == INVALID_SOCKET) { logf("socket failed: %d", WSAGetLastError()); return; }
    BOOL yes = TRUE;
    setsockopt(listener, SOL_SOCKET, SO_REUSEADDR, (const char *)&yes, sizeof yes);
    sockaddr_in a;
    ZeroMemory(&a, sizeof a);
    a.sin_family = AF_INET;
    a.sin_addr.s_addr = INADDR_ANY;      /* the point is to be reached from the network */
    a.sin_port = htons((u_short)port);
    if (bind(listener, (sockaddr *)&a, sizeof a) != 0) {
        logf("port %d is taken (error %d) - start with --port N for another", port, WSAGetLastError());
        return;
    }
    if (listen(listener, 8) != 0) { logf("listen failed: %d", WSAGetLastError()); return; }
    logf("listening on port %d", port);

    for (;;) {
        sockaddr_in from;
        int flen = sizeof from;
        SOCKET c = accept(listener, (sockaddr *)&from, &flen);
        if (c == INVALID_SOCKET) continue;
        DWORD to = 30000;
        setsockopt(c, SOL_SOCKET, SO_RCVTIMEO, (const char *)&to, sizeof to);
        setsockopt(c, SOL_SOCKET, SO_SNDTIMEO, (const char *)&to, sizeof to);
        Request req;
        if (recv_request(c, &req)) {
            char who[64] = "?";
            inet_ntop(AF_INET, &from.sin_addr, who, sizeof who);
            if (req.path != "/runs" && req.path.rfind("/runs/", 0) != 0)
                logf("%s %s from %s", req.method.c_str(), req.path.c_str(), who);
            handle(c, req, machine);
        }
        shutdown(c, SD_BOTH);
        closesocket(c);
    }
}

/* ----------------------------------------------------------------- window */

static std::vector<std::string> local_addresses(void) {
    std::vector<std::string> out;
    char host[256] = "";
    if (gethostname(host, sizeof host) != 0) return out;
    addrinfo hints;
    ZeroMemory(&hints, sizeof hints);
    hints.ai_family = AF_INET;
    hints.ai_socktype = SOCK_STREAM;
    addrinfo *res = NULL;
    if (getaddrinfo(host, NULL, &hints, &res) != 0) return out;
    for (addrinfo *p = res; p; p = p->ai_next) {
        char ip[64] = "";
        sockaddr_in *sa = (sockaddr_in *)p->ai_addr;
        inet_ntop(AF_INET, &sa->sin_addr, ip, sizeof ip);
        if (strncmp(ip, "127.", 4) == 0) continue;
        out.push_back(ip);
    }
    freeaddrinfo(res);
    return out;
}

static LRESULT CALLBACK wndproc(HWND wnd, UINT msg, WPARAM wp, LPARAM lp) {
    switch (msg) {
    case WM_SIZE:
        if (g_log_window) MoveWindow(g_log_window, 0, 0, LOWORD(lp), HIWORD(lp), TRUE);
        return 0;
    case WM_DESTROY:
        PostQuitMessage(0);
        return 0;
    }
    return DefWindowProcW(wnd, msg, wp, lp);
}

static void refresh_log_window(void) {
    if (!g_log_window || !g_log_dirty.exchange(false)) return;
    std::string all;
    {
        std::lock_guard<std::mutex> lock(g_log_mutex);
        for (const auto &l : g_log_lines) all += l + "\r\n";
    }
    SetWindowTextA(g_log_window, all.c_str());
    int lines = (int)SendMessageW(g_log_window, EM_GETLINECOUNT, 0, 0);
    SendMessageW(g_log_window, EM_LINESCROLL, 0, (LPARAM)lines);
}

static std::string make_token(void) {
    unsigned char raw[8];
    LARGE_INTEGER q;
    QueryPerformanceCounter(&q);
    unsigned long long seed = (unsigned long long)q.QuadPart ^ ((unsigned long long)GetCurrentProcessId() << 32)
                              ^ GetTickCount64();
    for (int i = 0; i < 8; ++i) {
        seed = seed * 6364136223846793005ull + 1442695040888963407ull;
        raw[i] = (unsigned char)(seed >> 33);
    }
    std::string t;
    for (int i = 0; i < 8; ++i) t += fmt("%02x", raw[i]);
    return t;
}

int WINAPI WinMain(HINSTANCE inst, HINSTANCE, LPSTR, int show) {
    int port = 8771;
    {   /* --port N, when 8771 is taken */
        int argc = 0;
        LPWSTR *argv = CommandLineToArgvW(GetCommandLineW(), &argc);
        for (int i = 1; argv && i + 1 < argc; ++i)
            if (wcscmp(argv[i], L"--port") == 0) port = _wtoi(argv[i + 1]);
        if (argv) LocalFree(argv);
    }

    /* everything lives beside the program, so a test machine keeps no secrets
     * anywhere else and the folder can simply be deleted afterwards */
    {
        char exe[MAX_PATH] = "";
        GetModuleFileNameA(NULL, exe, MAX_PATH);
        std::string dir(exe);
        size_t slash = dir.find_last_of('\\');
        dir = slash == std::string::npos ? std::string(".") : dir.substr(0, slash);
        g_work_dir = dir + "\\work";
        CreateDirectoryA(g_work_dir.c_str(), NULL);

        std::string token_path = dir + "\\token.txt";
        std::string saved = read_file(token_path, 128, NULL);
        while (!saved.empty() && (saved.back() == '\n' || saved.back() == '\r' || saved.back() == ' '))
            saved.pop_back();
        if (saved.size() >= 8) {
            g_token = saved;
        } else {
            g_token = make_token();
            HANDLE h = CreateFileA(token_path.c_str(), GENERIC_WRITE, 0, NULL, CREATE_ALWAYS,
                                   FILE_ATTRIBUTE_NORMAL, NULL);
            if (h != INVALID_HANDLE_VALUE) {
                DWORD w = 0;
                WriteFile(h, g_token.c_str(), (DWORD)g_token.size(), &w, NULL);
                CloseHandle(h);
            }
        }
    }

    WSADATA wsa;
    if (WSAStartup(MAKEWORD(2, 2), &wsa) != 0) {
        MessageBoxW(NULL, L"Windows sockets would not start.", L"Mriya test agent", MB_ICONERROR);
        return 1;
    }
    CoInitializeEx(NULL, COINIT_APARTMENTTHREADED);

    /* A job object so that killing a run kills whatever it started, and so
     * that closing the agent does not leave a screensaver running. */
    g_job = CreateJobObjectW(NULL, NULL);
    if (g_job) {
        JOBOBJECT_EXTENDED_LIMIT_INFORMATION li;
        ZeroMemory(&li, sizeof li);
        li.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
        SetInformationJobObject(g_job, JobObjectExtendedLimitInformation, &li, sizeof li);
    }

    Machine machine = gather_machine();

    WNDCLASSW wc;
    ZeroMemory(&wc, sizeof wc);
    wc.lpfnWndProc = wndproc;
    wc.hInstance = inst;
    wc.hCursor = LoadCursor(NULL, IDC_ARROW);
    wc.hbrBackground = (HBRUSH)(COLOR_WINDOW + 1);
    wc.lpszClassName = L"MriyaTestAgent";
    RegisterClassW(&wc);

    std::string title = fmt("Mriya test agent - port %d - token %s", port, g_token.c_str());
    HWND wnd = CreateWindowExW(0, L"MriyaTestAgent", utf8_to_wide(title).c_str(),
                               WS_OVERLAPPEDWINDOW, CW_USEDEFAULT, CW_USEDEFAULT, 900, 560,
                               NULL, NULL, inst, NULL);
    g_log_window = CreateWindowExW(0, L"EDIT", L"",
                                   WS_CHILD | WS_VISIBLE | WS_VSCROLL | ES_MULTILINE | ES_READONLY |
                                   ES_AUTOVSCROLL, 0, 0, 10, 10, wnd, NULL, inst, NULL);
    {
        HFONT f = CreateFontW(-14, 0, 0, 0, FW_NORMAL, FALSE, FALSE, FALSE, DEFAULT_CHARSET,
                              OUT_DEFAULT_PRECIS, CLIP_DEFAULT_PRECIS, CLEARTYPE_QUALITY,
                              FIXED_PITCH | FF_MODERN, L"Consolas");
        SendMessageW(g_log_window, WM_SETFONT, (WPARAM)f, TRUE);
    }
    ShowWindow(wnd, show);

    logf("%s %d on %s", AGENT_NAME, AGENT_VERSION, machine.host.c_str());
    logf("%s", machine.os.c_str());
    logf("%s", machine.cpu.c_str());
    for (const auto &g : machine.gpus)
        logf("GPU: %s (%llu MB of its own, %llu MB shared)", g.name.c_str(),
             (unsigned long long)(g.dedicated / (1024 * 1024)),
             (unsigned long long)(g.shared / (1024 * 1024)));
    for (const auto &d : machine.displays)
        logf("display: %dx%d at %d Hz%s", d.w, d.h, d.hz, d.primary ? " (primary)" : "");
    logf("work folder: %s", g_work_dir.c_str());
    logf("");
    logf("Give these to the person testing:");
    for (const auto &ip : local_addresses())
        logf("    http://%s:%d/ping", ip.c_str(), port);
    logf("    token: %s", g_token.c_str());
    logf("");
    logf("Windows may ask to allow this program through the firewall: say yes");
    logf("for private networks, or nothing outside this machine can reach it.");
    logf("");

    std::thread(server_thread, port, machine).detach();

    MSG msg;
    for (;;) {
        while (PeekMessageW(&msg, NULL, 0, 0, PM_REMOVE)) {
            if (msg.message == WM_QUIT) goto done;
            TranslateMessage(&msg);
            DispatchMessageW(&msg);
        }
        refresh_log_window();
        Sleep(50);
    }
done:
    if (g_job) CloseHandle(g_job);      /* takes any run with it */
    WSACleanup();
    return 0;
}
