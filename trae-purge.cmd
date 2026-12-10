@echo off
rem ASCII-only launcher: all Chinese text is printed by trae-purge.ps1 (encoding-safe)
setlocal
set "PSX=powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0trae-purge.ps1""
where pwsh.exe >nul 2>nul && set "PSX=pwsh.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0trae-purge.ps1""

if not "%~1"=="" (
  %PSX% -Action %*
  goto end
)
%PSX% -Action menu
echo.
pause

:end
endlocal
