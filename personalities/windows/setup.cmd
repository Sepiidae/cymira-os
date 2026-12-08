@echo off
rem Cymira Windows personality: provisioning. Runs once, as SetupComplete.cmd
rem (see stage.cmd, as SYSTEM), from the CYMIRA setup ISO. finish.cmd then
rem completes it at the first logon and powers the VM off.
setlocal
set SRC=%~d0\cymira
set DST=C:\cymira
mkdir %DST% 2>nul
call :main > %DST%\setup.log 2>&1
rem The rest needs OOBE to have run (it creates the @USER@ account), and on
rem some builds SetupComplete runs before OOBE: finish.cmd runs as SYSTEM at
rem the first logon (the auto-logon after OOBE), then deletes its own task.
copy /y %SRC%\finish.cmd %DST%\finish.cmd >nul
schtasks /create /f /tn cymira-finish /sc onlogon /ru SYSTEM /rl highest /tr "cmd /c %DST%\finish.cmd" >> %DST%\setup.log 2>&1
exit /b 0

:main
echo cymira setup from %SRC%

rem 1. virtio drivers for the installed OS: viostor (disk) and netkvm (net)
rem    were injected by Setup; add all the others (rng, serial, fs, balloon,
rem    input, gpu, ...), so devices added later are recognised too.
pnputil /add-driver %SRC%\drivers\*.inf /subdirs /install

rem 2. WinFsp: virtio-fs needs it to mount the shared /home at C:\home
rem    (wired up in docs/WINDOWS.md step 3; the nucleus side isn't there yet).
if exist %SRC%\winfsp.msi msiexec /i %SRC%\winfsp.msi /qn /norestart INSTALLLEVEL=1000
mkdir C:\home 2>nul

rem 3. UTF-8 everywhere: ANSI, OEM (console) and Mac code pages -> 65001, so
rem    console programs talk UTF-8 over the agent's pipes and ConPTY.
reg add HKLM\SYSTEM\CurrentControlSet\Control\Nls\CodePage /v ACP /t REG_SZ /d 65001 /f
reg add HKLM\SYSTEM\CurrentControlSet\Control\Nls\CodePage /v OEMCP /t REG_SZ /d 65001 /f
reg add HKLM\SYSTEM\CurrentControlSet\Control\Nls\CodePage /v MACCP /t REG_SZ /d 65001 /f

rem 4. The cym agent, as an auto-start service restarted on failure. It
rem    listens on TCP 5555; only the nucleus can reach it (QEMU hostfwd).
copy /y %SRC%\cym-agent.exe %DST%\cym-agent.exe
sc create cymagent binPath= "%DST%\cym-agent.exe --service" start= auto DisplayName= "Cymira agent"
sc description cymagent "Runs commands for other Cymira personalities (cym protocol, TCP 5555)"
sc failure cymagent reset= 60 actions= restart/2000/restart/2000/restart/2000
netsh advfirewall firewall add rule name="Cymira agent" dir=in action=allow protocol=TCP localport=5555

rem 5. Remote Desktop for RemoteApp windows on Cymira's desktop (FreeRDP in
rem    the Alpine personality, /usr/libexec/cymira/guiapp). Only the nucleus
rem    reaches 3389 (PORTS=3389: QEMU forwards it to the nucleus's loopback, or
rem    to a 0700 unix socket on a macOS host). NLA stays on. Any program may
rem    run as a RemoteApp, not just a registered list. guiapp re-applies all
rem    of this (idempotently) to disks installed before it existed.
reg add "HKLM\SYSTEM\CurrentControlSet\Control\Terminal Server" /v fDenyTSConnections /t REG_DWORD /d 0 /f
reg add "HKLM\SYSTEM\CurrentControlSet\Control\Terminal Server\WinStations\RDP-Tcp" /v UserAuthentication /t REG_DWORD /d 1 /f
reg add "HKLM\SOFTWARE\Policies\Microsoft\Windows NT\Terminal Services" /v fAllowUnlistedRemotePrograms /t REG_DWORD /d 1 /f
reg add "HKLM\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Terminal Server\TSAppAllowList" /v fDisabledAllowList /t REG_DWORD /d 1 /f
powershell -NoProfile -Command "Enable-NetFirewallRule -Group '@FirewallAPI.dll,-28752'"

rem 6. A VM that is booted on demand shouldn't hibernate or nag.
powercfg /hibernate off
powercfg /change standby-timeout-ac 0
powercfg /change monitor-timeout-ac 0
echo cymira setup complete
exit /b 0
