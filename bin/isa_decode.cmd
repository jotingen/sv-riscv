@echo off
if exist "%~dp0..\.venv-decode\python.exe" (
   "%~dp0..\.venv-decode\python.exe" "%~dp0isa_decode.py" %*
) else (
   python "%~dp0isa_decode.py" %*
)
exit /b %errorlevel%
