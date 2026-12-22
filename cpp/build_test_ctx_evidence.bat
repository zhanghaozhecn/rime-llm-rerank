@echo off
rem build_test_ctx_evidence.bat - build the context evidence-chain unit test (2026-12-22)
call "C:\Program Files (x86)\Microsoft Visual Studio\2022\BuildTools\VC\Auxiliary\Build\vcvars64.bat" >nul 2>&1
cd /d %~dp0
cl /O2 /EHsc /utf-8 /W3 test_ctx_evidence.cpp /Fe:test_ctx_evidence.exe
if errorlevel 1 (echo BUILD FAILED & exit /b 1)
echo BUILD OK
