@echo off
rem Starts NerdyTeK Audio. Double-click me.
rem It changes nothing by itself: a volume only moves when you move it.
where conhost.exe >nul 2>nul && (
  start "" conhost.exe --headless powershell.exe -NoProfile -STA -ExecutionPolicy Bypass -WindowStyle Hidden -File "%~dp0NerdyTeK Audio.ps1"
) || (
  start "" powershell.exe -NoProfile -STA -ExecutionPolicy Bypass -WindowStyle Hidden -File "%~dp0NerdyTeK Audio.ps1"
)
