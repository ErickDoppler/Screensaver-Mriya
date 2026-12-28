@echo off
rem Builds the test agent: one static .exe to copy to a test machine.
rem Needs the same toolchain as the screensaver (tools\env.cmd).
setlocal
call "%~dp0..\env.cmd" >nul 2>&1
rem the version is in the name, the same as AGENT_VERSION in the source
set OUT=%~dp0mriya-testagent-v2.exe
g++ -std=c++17 -O2 -mwindows -o "%OUT%" "%~dp0mriya-testagent.cpp" ^
    -static -static-libgcc -static-libstdc++ ^
    -lws2_32 -lpdh -ldxgi -lole32 -lshell32 -lgdi32 -luser32 -ladvapi32 -lpsapi
if errorlevel 1 (
  echo BUILD FAILED
  exit /b 1
)
strip "%OUT%"
echo Built %OUT%
endlocal
