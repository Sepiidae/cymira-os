@echo off
rem Cymira Windows personality: runs in the specialize pass (as SYSTEM) from
rem the CYMIRA setup ISO and makes Windows run setup.cmd from it once Setup is
rem complete (SetupComplete.cmd: as SYSTEM, after OOBE, before the first logon).
mkdir %WINDIR%\Setup\Scripts 2>nul
> %WINDIR%\Setup\Scripts\SetupComplete.cmd echo @call %~d0\cymira\setup.cmd
exit /b 0
