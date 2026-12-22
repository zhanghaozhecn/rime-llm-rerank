@echo off
rem build_test_edit_host.bat - build the Edit/RichEdit fast-channel test host window (2026-12-22)
call "C:\Program Files (x86)\Microsoft Visual Studio\2022\BuildTools\VC\Auxiliary\Build\vcvars64.bat" >nul 2>&1
cd /d %~dp0
cl /O2 /utf-8 /W3 test_edit_host.c /Fe:test_edit_host.exe user32.lib
if errorlevel 1 (echo BUILD FAILED & exit /b 1)
echo BUILD OK
