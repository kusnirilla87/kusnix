@echo off
start "" "https://wiki.boosterx.org/en/settings/interrupts/interrupt-routing-lock"
echo First, read the Wiki to check compatibility, see what this tweak does, and decide if you actually need it enabled.
echo If the Wiki does not load, turn on a VPN and try again.
echo [1] Enable [2] Disable (default)
set /p choice=Enter your choice: 

if "%choice%"=="1" reg.exe add "HKLM\SYSTEM\CurrentControlSet\Control\Session Manager\kernel" /v "InterruptSteeringFlags" /t REG_DWORD /d 1 /f
if "%choice%"=="2" reg.exe delete "HKLM\SYSTEM\CurrentControlSet\Control\Session Manager\kernel" /v "InterruptSteeringFlags" /f
pause