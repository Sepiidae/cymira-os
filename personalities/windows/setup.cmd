@echo off
rem Cymira Windows personality: first-logon provisioning. Runs once from the
rem CYMIRA setup ISO (see autounattend.xml), then powers the VM off, which
rem tells personalities/windows/build.sh that the image is ready.
setlocal
set SRC=%~d0\cymira
set DST=C:\cymira
mkdir %DST% 2>nul
call :main > %DST%\setup.log 2>&1
shutdown /s /t 10 /c "cymira: provisioning complete"
exit /b 0

:main
echo cymira setup from %SRC%

rem 1. virtio drivers for the installed OS: viostor (disk) and netkvm (net)
rem    were injected by Setup; add vioserial and viofs too.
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

rem 5. A VM that is booted on demand shouldn't hibernate or nag.
powercfg /hibernate off
powercfg /change standby-timeout-ac 0
powercfg /change monitor-timeout-ac 0
echo cymira setup complete
exit /b 0
