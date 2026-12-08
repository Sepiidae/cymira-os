# Cymira: RemoteApp (RAIL) windows from the Windows personality on the
# desktop. Run as SYSTEM by Windows' cym agent: /usr/libexec/cymira/guiapp
# pipes this script to `powershell` over the agent's stdin (so nothing here,
# notably the password, appears on a command line), after lines that set:
#   $Mode   'connect': make sure RDP and RemoteApp are enabled (idempotent:
#                      this is how an already installed Windows gets them),
#                      then give the RDP account (the install's auto-logon
#                      user, normally "cymira") the one-time password $Pw
#                      for the connection guiapp is about to open.
#           'run':     start $Exe $Arg in $User's RemoteApp session, which
#                      guiapp's RDP connection already shows.
#           'apps':    list the user's Start menu: lines "app<TAB>NAME<TAB>LAUNCH<TAB>PNG"
#                      (LAUNCH: shell:AppsFolder\AUMID or a .lnk path, which
#                      `start` and explorer.exe both open; PNG: a base64 48 px
#                      icon or empty), then "end". Read as SYSTEM, without
#                      anyone logged on (see below).
# Prints one line: "ok USER", "started" or "nosession" (no RemoteApp session);
# 'apps' prints its list.
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

# Progress on stderr, which guiapp appends to its log.
function Step($m) { [Console]::Error.WriteLine("windows-rail: $m") }

function Set-Reg($Path, $Name, $Value, $Type = 'DWord') {
  if (-not (Test-Path $Path)) { New-Item -Path $Path -Force | Out-Null }
  $cur = (Get-ItemProperty -Path $Path -Name $Name -ErrorAction SilentlyContinue).$Name
  if ("$cur" -ne "$Value") { New-ItemProperty -Path $Path -Name $Name -Value $Value -PropertyType $Type -Force | Out-Null }
}

if ($Mode -eq 'connect') {
  $wl = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon'
  $User = (Get-ItemProperty $wl -Name DefaultUserName -ErrorAction SilentlyContinue).DefaultUserName
  if (-not $User) { $User = 'cymira' }
  $ts = 'HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server'
  # Remote Desktop on. Only the nucleus reaches port 3389 (QEMU forwards it
  # to the nucleus's loopback, or to a 0700 unix socket on a macOS host).
  Step 'enabling RDP'
  Set-Reg $ts fDenyTSConnections 0
  # NLA stays on (FreeRDP does CredSSP).
  Set-Reg "$ts\WinStations\RDP-Tcp" UserAuthentication 1
  # RemoteApp for any program, not just a registered list. Windows 11 Pro
  # honours both: the policy and the TSAppAllowList switch.
  Set-Reg 'HKLM:\SOFTWARE\Policies\Microsoft\Windows NT\Terminal Services' fAllowUnlistedRemotePrograms 1
  Set-Reg 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Terminal Server\TSAppAllowList' fDisabledAllowList 1
  # The "Remote Desktop" firewall group, by its locale-independent name.
  Step 'firewall'
  Get-NetFirewallRule -Group '@FirewallAPI.dll,-28752' | Where-Object { $_.Enabled -ne 'True' } | Enable-NetFirewallRule
  # No console auto-logon: a desktop session at the console would be taken
  # over by the RDP connection as a full desktop instead of RemoteApp
  # windows. Log that session off once, when auto-logon is first turned off.
  if ((Get-ItemProperty $wl -Name AutoAdminLogon -ErrorAction SilentlyContinue).AutoAdminLogon -ne '0') {
    Step 'auto-logon off; logging off the console session'
    Set-Reg $wl AutoAdminLogon '0' String
    Remove-ItemProperty $wl -Name DefaultPassword -ErrorAction SilentlyContinue
    $q = (query session console 2>$null) -match "^\S*console\s+$User\s+(\d+)"
    if ($q) { logoff (($q[0] -split '\s+') | Where-Object { $_ -match '^\d+$' } | Select-Object -First 1) }
  }
  if ((Get-Service TermService).Status -ne 'Running') { Start-Service TermService }
  # A fresh password for every connection: no long-lived secret exists
  # anywhere (anyone who can reach this agent is SYSTEM here anyway).
  Step "password for $User"
  $u = Get-LocalUser -Name $User
  $u | Set-LocalUser -Password (ConvertTo-SecureString $Pw -AsPlainText -Force) -PasswordNeverExpires $true
  if (-not $u.Enabled) { $u | Enable-LocalUser }
  "ok $User"
} elseif ($Mode -eq 'run') {
  # Is there a RemoteApp session? rdpshell.exe is its shell.
  $rail = Get-CimInstance Win32_Process -Filter "Name='rdpshell.exe'" |
    Where-Object { (Invoke-CimMethod -InputObject $_ -MethodName GetOwner).User -eq $User }
  if (-not $rail) { 'nosession'; exit 0 }
  # A one-shot task as the interactive user runs in that session, where the
  # RemoteApp connection shows its windows.
  Step "starting $Exe in the RemoteApp session"
  $name = 'cymira-rail-' + [guid]::NewGuid().ToString('N')
  # Through `start`, like the Run box: it resolves Store apps' aliases (mspaint,
  # the new Notepad: they live in the user's WindowsApps, on no system PATH)
  # and App Paths. cmd exits at once, so removing the task can't touch the app.
  $q = if ($Exe -match '\s') { "`"$Exe`"" } else { $Exe }
  $act = New-ScheduledTaskAction -Execute "$env:SystemRoot\System32\cmd.exe" -Argument "/d /c start `"`" $q $Arg"
  $pr = New-ScheduledTaskPrincipal -UserId "$env:COMPUTERNAME\$User" -LogonType Interactive
  # No time limit (the default stops the program after 72 hours).
  $set = New-ScheduledTaskSettingsSet -ExecutionTimeLimit ([TimeSpan]::Zero) -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
  Register-ScheduledTask -TaskName $name -Action $act -Principal $pr -Settings $set -Force | Out-Null
  Start-ScheduledTask -TaskName $name
  Start-Sleep -Seconds 2
  Unregister-ScheduledTask -TaskName $name -Confirm:$false
  'started'
} elseif ($Mode -eq 'apps') {
  # The Start menu of the RDP user, read as SYSTEM: the user needn't be
  # logged on (Get-StartApps only shows the caller's own apps, and SYSTEM may
  # not schedule a task as a logged-off user). Store apps come from the
  # user's packages (names from each package's resources.pri), classic
  # programs from the Start menu shortcuts, the rest from Get-StartApps.
  $ErrorActionPreference = 'Continue'
  $wl = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon'
  $User = (Get-ItemProperty $wl -Name DefaultUserName -ErrorAction SilentlyContinue).DefaultUserName
  if (-not $User) { $User = 'cymira' }
  Add-Type -AssemblyName System.Drawing
  if (-not ('CymInd' -as [type])) {
    Add-Type -TypeDefinition @'
using System; using System.Runtime.InteropServices; using System.Text;
public static class CymInd {
  [DllImport("shlwapi.dll", CharSet = CharSet.Unicode)]
  public static extern int SHLoadIndirectString(string src, StringBuilder buf, int cap, IntPtr r);
}
'@
  }
  function Get-ResString($pkg, $s) {
    if ($s -notlike 'ms-resource:*') { return $s }
    $k = $s.Substring(12)
    $cands = if ($k -like '//*') { @($k) } elseif ($k -like '/*') { @("//$($pkg.Name)$k") } else { @("//$($pkg.Name)/Resources/$k", "//$($pkg.Name)/$k") }
    foreach ($c in $cands) {
      $sb = New-Object System.Text.StringBuilder 1024
      # By resources.pri path: SYSTEM hasn't the user's packages registered.
      $src = '@{' + (Join-Path $pkg.InstallLocation 'resources.pri') + '? ms-resource:' + $c + '}'
      if ([CymInd]::SHLoadIndirectString($src, $sb, 1024, [IntPtr]::Zero) -eq 0) { return $sb.ToString() }
    }
    $null
  }
  function ConvertTo-Png64($img) {
    $bmp = New-Object System.Drawing.Bitmap 48, 48
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $g.InterpolationMode = 'HighQualityBicubic'
    $g.DrawImage($img, 0, 0, 48, 48); $g.Dispose()
    $ms = New-Object System.IO.MemoryStream
    $bmp.Save($ms, [System.Drawing.Imaging.ImageFormat]::Png); $bmp.Dispose()
    [Convert]::ToBase64String($ms.ToArray())
  }
  function Get-StoreIcon($dir, $logo) {
    if (-not $logo) { return '' }
    $base = Join-Path $dir ([IO.Path]::ChangeExtension($logo, $null).TrimEnd('.'))
    $files = Get-ChildItem -Path (Split-Path $base) -Filter ((Split-Path $base -Leaf) + '*.png') -ErrorAction SilentlyContinue |
      Where-Object { $_.Name -notmatch 'contrast|altform-lightunplated|_light' }
    $pick = $files | Sort-Object @{e={ if ($_.Name -match 'targetsize-48(_|\.)') {0} elseif ($_.Name -match 'scale-200') {1} elseif ($_.Name -match 'targetsize-(\d+)') {2} else {3} }} | Select-Object -First 1
    if (-not $pick) { return '' }
    try { $i = [System.Drawing.Image]::FromFile($pick.FullName); $r = ConvertTo-Png64 $i; $i.Dispose(); $r } catch { '' }
  }
  function Get-FileIcon($path) {
    if (-not $path) { return '' }
    $path = [Environment]::ExpandEnvironmentVariables($path)
    # x64 tools live in System32 for us, as SYSTEM, without redirection.
    if (-not (Test-Path -LiteralPath $path)) { return '' }
    try { $ic = [System.Drawing.Icon]::ExtractAssociatedIcon($path); $b = $ic.ToBitmap(); $r = ConvertTo-Png64 $b; $b.Dispose(); $ic.Dispose() } catch { return '' }
    # A fully transparent result (icon resources by index, e.g. shell32.dll) is tiny: no icon.
    if ($r.Length -lt 400) { '' } else { $r }
  }
  $seen = @{}
  function Out-App($name, $launch, $icon) {
    if (-not $name -or $seen.ContainsKey($name)) { return }
    $seen[$name] = 1
    ($name -replace "[`t`r`n]", ' ') + "`t" + $launch + "`t" + $icon
  }
  # The user name equals the computer name ("cymira"): Get-AppxPackage needs the SID.
  $sid = (Get-LocalUser -Name $User).SID.Value
  foreach ($p in Get-AppxPackage -User $sid) {
    if ($p.IsFramework -or -not $p.InstallLocation) { continue }
    $mf = Join-Path $p.InstallLocation 'AppxManifest.xml'
    if (-not (Test-Path -LiteralPath $mf)) { continue }
    try { [xml]$x = Get-Content -LiteralPath $mf -Raw } catch { continue }
    foreach ($a in @($x.Package.Applications.Application)) {
      if (-not $a -or -not $a.VisualElements -or $a.VisualElements.AppListEntry -eq 'none') { continue }
      $n = Get-ResString $p $a.VisualElements.DisplayName
      if (-not $n) { continue }
      $logo = $a.VisualElements.Square44x44Logo
      if (-not $logo) { $logo = $a.VisualElements.Square150x150Logo }
      $o = Out-App $n "shell:AppsFolder\$($p.PackageFamilyName)!$($a.Id)" (Get-StoreIcon $p.InstallLocation $logo)
      if ($o) { "app`t$o" }
    }
  }
  $sh = New-Object -ComObject WScript.Shell
  $shapp = New-Object -ComObject Shell.Application   # localized shortcut names (desktop.ini)
  foreach ($dir in "$env:ProgramData\Microsoft\Windows\Start Menu\Programs", "C:\Users\$User\AppData\Roaming\Microsoft\Windows\Start Menu\Programs") {
    if (-not (Test-Path $dir)) { continue }
    foreach ($l in Get-ChildItem $dir -Recurse -Filter *.lnk) {
      if ($l.BaseName -match '(?i)uninstall|readme|help$|^website') { continue }
      $lk = $sh.CreateShortcut($l.FullName)
      $ico = ($lk.IconLocation -split ',')[0]
      if (-not $ico -or -not (Test-Path -LiteralPath ([Environment]::ExpandEnvironmentVariables($ico)))) { $ico = $lk.TargetPath }
      $n = $shapp.NameSpace($l.DirectoryName).ParseName($l.Name).Name
      if (-not $n) { $n = $l.BaseName }
      $n = $n -replace '\.lnk$', ''
      $o = Out-App $n $l.FullName (Get-FileIcon $ico)
      if ($o) { "app`t$o" }
    }
  }
  foreach ($s in Get-StartApps) {
    if ($s.AppID -match '!|^https?:') { continue }
    $o = Out-App $s.Name "shell:AppsFolder\$($s.AppID)" ''
    if ($o) { "app`t$o" }
  }
  'end'
} else {
  throw "windows-rail.ps1: unknown mode '$Mode'"
}
