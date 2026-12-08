@echo off
rem Cymira Windows personality: last provisioning step. Runs once as SYSTEM at
rem the first logon (scheduled task "cymira-finish", made by setup.cmd), i.e.
rem after OOBE has created the @USER@ account. Reports success to install.sh
rem (personalities/windows/install.sh) and powers the VM off.
setlocal
set LOG=C:\cymira\setup.log
echo cymira finish >> %LOG%
rem The auto-logon account is an Administrator; it is the account RemoteApp
rem windows run as (guiapp gives it a fresh password for each connection).
rem The unattend <Group> doesn't do it, nor does `net localgroup ... @USER@`:
rem with the user named like the computer (cymira), the bare name resolves to
rem the machine, not the user. Passing the LocalUser object avoids the lookup.
powershell -NoProfile -Command "$u = Get-LocalUser '@USER@'; Add-LocalGroupMember -Group Administrators -Member $u; Add-LocalGroupMember -Group Users -Member $u" >> %LOG% 2>&1
schtasks /delete /f /tn cymira-finish >> %LOG% 2>&1
rem Auto-logon was only needed to get here. Off from now on: a desktop session
rem at the console would be taken over by RDP as a full desktop instead of
rem RemoteApp windows. (DefaultUserName stays: guiapp uses it as the account.)
reg add "HKLM\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon" /v AutoAdminLogon /t REG_SZ /d 0 /f >> %LOG% 2>&1
reg delete "HKLM\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon" /v DefaultPassword /f >> %LOG% 2>&1

rem Wait (up to ~2 min) for QEMU's DHCP lease; ping stands in for sleep.
set n=0
:waitnet
ipconfig | findstr /c:"10.0.2.15" >nul && goto signal
set /a n+=1
if %n% lss 60 (ping -n 3 127.0.0.1 >nul & goto waitnet)
:signal
rem Tell install.sh it worked: a QEMU guestfwd turns 10.0.2.100:5000 into a
rem marker file. curl.exe is inbox since Windows 10 1803 / Server 2019.
if exist %SystemRoot%\System32\curl.exe (
  curl.exe -s -m 5 --data cymira-provisioned http://10.0.2.100:5000/ >nul 2>&1
) else (
  powershell -NoProfile -Command "try { $c = New-Object Net.Sockets.TcpClient('10.0.2.100', 5000); $w = New-Object IO.StreamWriter($c.GetStream()); $w.Write('cymira-provisioned'); $w.Flush(); $c.Close() } catch {}"
)
echo cymira finish complete >> %LOG%
shutdown /s /t 5 /c "cymira: provisioning complete"
exit /b 0
