# Mriya test agent

Remote hands on a test machine. The screensaver has to be measured where it is
slow - a laptop with Intel graphics - which is not the machine it is built on.
This program runs on that laptop and does over the local network what a person
sitting at it would do: take a new build, run it with arguments, and hand back
the log, the frame times, the GPU memory it used and the pictures it dumped.

One file, no dependencies beyond Windows. Copy it, double-click it, done.

## On the test machine

1. Copy `mriya-testagent-v2.exe` into a folder of its own (it makes `work\` and
   `token.txt` beside itself).
2. Double-click it. A window opens and prints the addresses it can be reached
   at, and the token.
3. Windows asks to allow it through the firewall the first time: **allow it for
   private networks**, or nothing outside that machine can reach it.
4. Tell the person testing the address and the token, for example
   `http://192.168.1.42:8771` and `2c1d5d2de34da99d`.

Close the window when the testing is done. Anything still running is closed
with it. The token is kept in `token.txt`, so the address and token stay the
same when it is started again; delete that file for a new token.

## What it does

| Call | What it does |
|---|---|
| `GET /ping` | answers `mriya-testagent 2 <host>` - no token, for finding it |
| `GET /info?t=T` | machine, CPU, RAM, every GPU with its memory, every display with its resolution and refresh |
| `POST /upload?t=T&name=Mriya.scr` | the build, as the body of the request |
| `POST /run?t=T&exe=Mriya.scr&args=...&timeout=120` | runs it in the work folder; answers with a run id |
| `GET /runs?t=T` | every run, newest first |
| `GET /runs/<id>?t=T&tail=20000` | one run: state, exit code, seconds, peak GPU memory, what it printed, and the screensaver's own log |
| `GET /files?t=T` | what is in the work folder |
| `GET /file?t=T&name=shot.png` | one file, byte for byte |
| `POST /kill?t=T` | stop the run that is going |
| `POST /clean?t=T` | empty the work folder |

While a run is going the agent samples Windows' own GPU counters for that
process - the same figures Task Manager shows - and keeps the peaks: dedicated
memory, shared memory and how busy the 3D engine was. That is what answers
"does it fit in 2 GB".

A screensaver is a GUI program, so pass `--log run.log` in the arguments to be
sure of a log. The agent also copies `%LOCALAPPDATA%\Mriya\last-run.log` back
after every run, whether or not it was asked to.

## From the other end

```sh
T=2c1d5d2de34da99d
A=http://192.168.1.42:8771

curl -s "$A/info?t=$T"
curl -s -X POST --data-binary @build/win-mingw/Mriya.scr "$A/upload?t=$T&name=Mriya.scr"
curl -s -X POST "$A/run?t=$T&timeout=120" \
     --data-urlencode "args=--window 1920x1080 --weather towering --frames 600 --log run.log"
curl -s "$A/runs/1?t=$T"
curl -s -o shot.png "$A/file?t=$T&name=shot.png"
```

## What it is not

It takes a program over the network and runs it. That is the whole point of it,
and it is why it belongs on a test machine on a network you trust, started when
it is wanted and closed when it is not. The token keeps a stray request out; it
is not a defence against someone already on the network who wants in.

## Building it

```bat
tools\testagent\build.cmd
```

Same toolchain as the screensaver (`tools\env.cmd`): GCC from w64devkit. The
result is static - no runtime to install on the test machine.
