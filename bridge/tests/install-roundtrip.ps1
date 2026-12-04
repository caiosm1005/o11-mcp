<#
.SYNOPSIS
    Windows counterpart of install-roundtrip.sh: runs bridge\scripts\install.ps1 and uninstall.ps1
    against a temporary home folder (SSBRIDGE_HOME), with a file standing in for your user
    DOTNET_STARTUP_HOOKS (SSBRIDGE_TEST_HOOKS_FILE). Your environment variables and
    %LOCALAPPDATA%\ServiceStudioBridge are never touched.

.DESCRIPTION
    Usage: powershell -NoProfile -ExecutionPolicy Bypass -File bridge\tests\install-roundtrip.ps1

    It also starts a stand-in ServiceStudio.exe (tests\fake-host) that loads the installed hook
    and bridge, as Service Studio does, to check that an update and an uninstall work while a
    program holds them. Windows PowerShell 5.1 or PowerShell 7 runs the scripts with itself.
    Needs the .NET SDK 10.
#>
$ErrorActionPreference = 'Stop'

$repo = Split-Path -Parent $PSScriptRoot
$scripts = Join-Path $repo 'scripts'
$shell = (Get-Process -Id $PID).Path
$work = Join-Path ([IO.Path]::GetTempPath()) ('ssbridge-roundtrip-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
$support = Join-Path $work 'home'
$hooksFile = Join-Path $work 'hooks'
$bin = Join-Path $support 'bin'
$dll = Join-Path $bin 'ServiceStudioBridge.Hook.dll'
$config = Join-Path $support 'config.json'
$tokenFile = Join-Path $support 'token'
$downloads = Join-Path $support 'downloads'
$other = 'C:\Somewhere\Other Hook.dll'
$testPort = 48731
$failures = 0
$lastOutput = ''
$log = ''
$hostProcess = $null

function Check([string]$Name, $Expected, $Actual) {
    if ("$Expected" -ceq "$Actual") { Write-Output "ok   $Name" }
    else {
        Write-Output "FAIL ${Name}: expected [$Expected], got [$Actual]"
        $script:failures++
    }
}

function YesNo([bool]$Value) { if ($Value) { 'yes' } else { 'no' } }

function Read-Text([string]$Path) { if (Test-Path -LiteralPath $Path) { [IO.File]::ReadAllText($Path) } else { '(absent)' } }

function Names([string]$Folder) { (Get-ChildItem -LiteralPath $Folder -Force | ForEach-Object { $_.Name } | Sort-Object) -join ' ' }

# Runs a script from bridge\scripts in a child PowerShell like this one; returns its exit code and
# keeps what it printed in $lastOutput.
function Invoke-Script([string]$Name, [string[]]$Arguments = @()) {
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try { $output = & $shell -NoProfile -NonInteractive -ExecutionPolicy Bypass -File (Join-Path $scripts $Name) @Arguments 2>&1 | ForEach-Object { "$_" } }
    finally { $ErrorActionPreference = $previous }
    $code = $LASTEXITCODE
    $script:lastOutput = $output -join [Environment]::NewLine
    $script:log += "`n--- $Name $Arguments (exit $code)`n$($script:lastOutput)"
    return $code
}

# Runs a headersHelper command as Claude Code does on Windows: cmd.exe /d /s /c "<command>".
function Invoke-Helper([string]$Command) {
    $info = New-Object System.Diagnostics.ProcessStartInfo
    $info.FileName = if ($env:ComSpec) { $env:ComSpec } else { 'cmd.exe' }
    $info.Arguments = '/d /s /c "' + $Command + '"'
    $info.UseShellExecute = $false
    $info.RedirectStandardOutput = $true
    $info.CreateNoWindow = $true
    $process = [Diagnostics.Process]::Start($info)
    $out = $process.StandardOutput.ReadToEnd()
    $process.WaitForExit()
    return "$($process.ExitCode) $($out.Trim())"
}

function Test-Port([int]$Number) {
    $client = New-Object Net.Sockets.TcpClient
    try { $client.Connect('127.0.0.1', $Number); return $true } catch { return $false } finally { $client.Close() }
}

# The stand-in Service Studio, with the installed hook in its DOTNET_STARTUP_HOOKS only.
function Start-FakeStudio {
    $info = New-Object System.Diagnostics.ProcessStartInfo
    $info.FileName = Join-Path (Join-Path $work 'host') 'ServiceStudio.exe'
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    $info.RedirectStandardOutput = $true
    $info.EnvironmentVariables['DOTNET_STARTUP_HOOKS'] = $dll
    $info.EnvironmentVariables['SSBRIDGE_HOME'] = $support
    $process = [Diagnostics.Process]::Start($info)
    for ($i = 0; $i -lt 50 -and -not (Test-Port $testPort); $i++) { Start-Sleep -Milliseconds 200 }
    return $process
}

function Stop-FakeStudio {
    if ($script:hostProcess -and -not $script:hostProcess.HasExited) {
        $script:hostProcess.Kill()
        $script:hostProcess.WaitForExit()
    }
    $script:hostProcess = $null
}

# What must come out unchanged: your user variable and an installed bridge (its log aside, which a
# running Service Studio writes to).
function Fingerprint-RealInstall {
    $real = Join-Path $env:LOCALAPPDATA 'ServiceStudioBridge'
    $items = @('bin', 'config.json', 'token', 'headers.cmd') | ForEach-Object { Join-Path $real $_ } | Where-Object { Test-Path -LiteralPath $_ }
    $lines = @($items | ForEach-Object { Get-Item -LiteralPath $_ -Force; if (Test-Path -LiteralPath $_ -PathType Container) { Get-ChildItem -LiteralPath $_ -Recurse -Force } } |
        ForEach-Object { "$($_.FullName)|$($_.LastWriteTimeUtc.Ticks)" })
    if ($lines.Count -eq 0) { return 'absent' }
    return ($lines -join "`n")
}

$realHooks = [Environment]::GetEnvironmentVariable('DOTNET_STARTUP_HOOKS', 'User')
$realInstall = Fingerprint-RealInstall
$savedHome = $env:SSBRIDGE_HOME
$savedHooksFile = $env:SSBRIDGE_TEST_HOOKS_FILE
New-Item -ItemType Directory -Path $work | Out-Null
$env:SSBRIDGE_HOME = $support
$env:SSBRIDGE_TEST_HOOKS_FILE = $hooksFile
$leftovers = @()

try {
    [IO.File]::WriteAllText($hooksFile, $other)   # another hook already set, as on a real machine

    Check "refuses a port next to Service Studio's MCP" 2 (Invoke-Script 'install.ps1' @('-Port', '41821'))
    Check "refuses a port that doesn't exist" 2 (Invoke-Script 'install.ps1' @('-Port', '70000'))
    $code = Invoke-Script 'install.ps1' @('-AllowHost', 'x')
    Check "refuses unknown options, installing nothing" yes (YesNo ($code -ne 0 -and -not (Test-Path -LiteralPath $support)))

    Check "install succeeds" 0 (Invoke-Script 'install.ps1')
    $installOutput = $lastOutput
    Check "hook built" yes (YesNo (Test-Path -LiteralPath $dll))
    Check "bridge built next to the hook" yes (YesNo (Test-Path -LiteralPath (Join-Path $bin 'ServiceStudioBridge.dll')))
    $version = [regex]::Match([IO.File]::ReadAllText((Join-Path $repo 'src\Directory.Build.props')), '<Version>([^<]+)</Version>').Groups[1].Value
    Check "install records the version" $version (Read-Text (Join-Path $bin 'VERSION')).Trim()
    Check "config has the default port and nothing else" '{ "port": 48720 }' ((Read-Text $config) -replace '\s+', ' ').Trim()
    $token = Read-Text $tokenFile
    Check "token is 64 hex characters" yes (YesNo ($token -cmatch '^[0-9a-f]{64}$'))
    $acl = Get-Acl -LiteralPath $tokenFile
    $rules = @($acl.Access)
    $me = [Security.Principal.WindowsIdentity]::GetCurrent().User
    Check "token readable by the user only" yes (YesNo ($acl.AreAccessRulesProtected -and $rules.Count -eq 1 -and -not $rules[0].IsInherited -and
        $rules[0].IdentityReference.Translate([Security.Principal.SecurityIdentifier]).Equals($me)))
    Check "variable keeps the other hook and adds ours" "$other;$dll" (Read-Text $hooksFile)

    # The registration the installer prints: parse its JSON and run its headersHelper as Claude Code would.
    $printed = [regex]::Match($installOutput, '\{"type":"http"[^\r\n]*\}').Value
    $entry = $null
    try { $entry = $printed | ConvertFrom-Json } catch { }
    Check "install prints the registration's JSON" yes (YesNo ($null -ne $entry))
    if ($entry) {
        Check "registration has the bridge's address" 'http://127.0.0.1:48720/mcp' $entry.url
        Check "registration runs headers.cmd" ('"' + (Join-Path $support 'headers.cmd') + '"') $entry.headersHelper
        Check "headersHelper prints the header, run as Claude Code runs it" "0 {`"Authorization`":`"Bearer $token`"}" (Invoke-Helper $entry.headersHelper)
    }

    Check "re-install with -Port succeeds" 0 (Invoke-Script 'install.ps1' @('-Port', "$testPort"))
    Check "re-install keeps the token" $token (Read-Text $tokenFile)
    Check "re-install with -Port changes the port" yes (YesNo ((Read-Text $config) -match "`"port`": $testPort"))
    Check "re-install doesn't add the hook twice" "$other;$dll" (Read-Text $hooksFile)
    Check "re-install without -Port succeeds" 0 (Invoke-Script 'install.ps1')
    Check "re-install without -Port keeps it" yes (YesNo ((Read-Text $config) -match "`"port`": $testPort"))
    Check "re-install leaves no build folders behind" 'bin config.json headers.cmd token' (Names $support)

    # Service Studio (or any .NET app) has the hook loaded while you update or uninstall.
    $dotnet = Get-Command dotnet -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1 | ForEach-Object { $_.Path }
    if (-not $dotnet) { $dotnet = Join-Path $env:LOCALAPPDATA 'Microsoft\dotnet\dotnet.exe' }
    $build = & $dotnet build (Join-Path $repo 'tests\fake-host\FakeHost.csproj') -c Release -f net10.0 -nologo -v q -o (Join-Path $work 'host')
    if ($LASTEXITCODE -ne 0) { $build; throw "Building the stand-in Service Studio failed." }
    $hostProcess = Start-FakeStudio
    Check "stand-in Service Studio runs the installed bridge" yes (YesNo (Test-Port $testPort))
    Check "update succeeds while a program has the hook and the bridge loaded" 0 (Invoke-Script 'install.ps1')
    Check "the new hook is in place" yes (YesNo (Test-Path -LiteralPath $dll))
    Check "the new version is in place" $version (Read-Text (Join-Path $bin 'VERSION')).Trim()
    Check "the program keeps running" yes (YesNo (-not $hostProcess.HasExited))
    $held = Join-Path $support 'stale'
    if (Test-Path -LiteralPath $held) { Write-Output "info the files still loaded wait in stale\: $(@(Get-ChildItem -LiteralPath $held -Recurse -File).Count) file(s)" }
    Stop-FakeStudio
    Check "the next install succeeds" 0 (Invoke-Script 'install.ps1')
    Check "and deletes the old files once nothing holds them" no (YesNo (Test-Path -LiteralPath $held))

    $hostProcess = Start-FakeStudio
    New-Item -ItemType Directory -Path $downloads -Force | Out-Null
    [IO.File]::WriteAllText((Join-Path $downloads 'Sample.oml'), 'x')
    Check "uninstall succeeds while a program has the hook loaded" 0 (Invoke-Script 'uninstall.ps1' @('-DeleteDownloads'))
    $moved = [regex]::Match($lastOutput, 'moved to (.+?); delete it').Groups[1].Value
    if ($moved) { $leftovers += $moved }
    Check "variable keeps only the other hook" $other (Read-Text $hooksFile)
    Check "install folder removed, downloads included" no (YesNo (Test-Path -LiteralPath $support))
    Stop-FakeStudio

    Check "install again" 0 (Invoke-Script 'install.ps1')
    New-Item -ItemType Directory -Path $downloads -Force | Out-Null
    [IO.File]::WriteAllText((Join-Path $downloads 'Sample.oml'), 'x')
    Check "uninstall that can't ask succeeds" 0 (Invoke-Script 'uninstall.ps1')
    Check "and keeps the downloads, removing the rest" 'downloads' (Names $support)
    Check "uninstall -DeleteDownloads removes them" 0 (Invoke-Script 'uninstall.ps1' @('-DeleteDownloads'))
    Check "install folder gone" no (YesNo (Test-Path -LiteralPath $support))
    Check "uninstall refuses -KeepDownloads with -DeleteDownloads" 2 (Invoke-Script 'uninstall.ps1' @('-KeepDownloads', '-DeleteDownloads'))

    [IO.File]::WriteAllText($hooksFile, $dll)
    New-Item -ItemType Directory -Path $support -Force | Out-Null
    Check "uninstall with ours as the only hook" 0 (Invoke-Script 'uninstall.ps1')
    Check "deletes the variable" no (YesNo (Test-Path -LiteralPath $hooksFile))

    # A user variable hides the machine one: the first install carries the machine's hooks over.
    [IO.File]::WriteAllText("$hooksFile.machine", 'C:\Machine\Hook.dll')
    Check "install with a machine-wide hook" 0 (Invoke-Script 'install.ps1')
    Check "the new user variable keeps the machine's hook" "C:\Machine\Hook.dll;$dll" (Read-Text $hooksFile)
    Check "uninstall" 0 (Invoke-Script 'uninstall.ps1' @('-DeleteDownloads'))
    Check "deletes the variable when only the machine's hooks are left" no (YesNo (Test-Path -LiteralPath $hooksFile))
}
finally {
    Stop-FakeStudio
    $env:SSBRIDGE_HOME = $savedHome
    $env:SSBRIDGE_TEST_HOOKS_FILE = $savedHooksFile
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
    foreach ($folder in $leftovers) { Remove-Item -LiteralPath $folder -Recurse -Force -ErrorAction SilentlyContinue }
}

Check "your user DOTNET_STARTUP_HOOKS untouched" "$realHooks" ([Environment]::GetEnvironmentVariable('DOTNET_STARTUP_HOOKS', 'User'))
Check "your installed bridge untouched" $realInstall (Fingerprint-RealInstall)

Write-Output ''
if ($failures -eq 0) {
    Write-Output 'All checks passed.'
    exit 0
}
Write-Output "$failures check(s) failed. What the scripts printed:"
Write-Output $log
exit 1
