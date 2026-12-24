@echo off
if exist "%~dp0..\.venv-decode\python.exe" (
   "%~dp0..\.venv-decode\python.exe" "%~dp0generate_csr.py" %*
) else (
   python "%~dp0generate_csr.py" %*
)
exit /b %errorlevel%
