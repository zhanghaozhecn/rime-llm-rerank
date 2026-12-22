@echo off
rem build_test_edit_probe.bat - build the Edit/RichEdit fast-channel cross-process probe (2026-12-22)
call "C:\Program Files (x86)\Microsoft Visual Studio\2022\BuildTools\VC\Auxiliary\Build\vcvars64.bat" >nul 2>&1
cd /d %~dp0
cl /O2 /EHsc /utf-8 /W3 test_edit_probe.cpp /Fe:test_edit_probe.exe user32.lib
if errorlevel 1 (echo BUILD FAILED & exit /b 1)
echo BUILD OK
