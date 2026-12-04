<#
.SYNOPSIS
    Windows counterpart of install-roundtrip.sh: runs bridge\scripts\install.ps1 and uninstall.ps1
    against a temporary home folder (SSBRIDGE_HOME), with a file standing in for your user
    DOTNET_STARTUP_HOOKS (SSBRIDGE_TEST_HOOKS_FILE). Your environment variables, your Claude Code
    configuration and %LOCALAPPDATA%\ServiceStudioBridge are never touched.

.DESCRIPTION
    Usage: powershell -NoProfile -ExecutionPolicy Bypass -File bridge\tests\install-roundtrip.ps1

    It also starts a stand-in ServiceStudio.exe (tests\fake-host) that loads the installed hook
    and bridge, as Service Studio does, to check that an update and an uninstall work while a
    program holds them; and a stand-in claude.exe, where the Claude desktop app keeps its own, to
    check the registration commands the installer prints and runs.

    Then it runs them as if from inside an app package (SSBRIDGE_TEST_PACKAGE and the other seams
    common.ps1 lists): the scripts hand everything but the build to a process they start outside
    the package, and some of what they write inside stays hidden from it, as Windows would keep it
    in the package's private copy. And as if from a shell with no package identity whose writes
    Windows redirects all the same (SSBRIDGE_TEST_REDIRECTED), as a shell Claude Code starts in the
    Claude desktop app can be.

    Windows PowerShell 5.1 or PowerShell 7 runs the scripts with itself. Needs the .NET SDK 10. It
    can run from a terminal or from inside an app package (an agent in the Claude desktop app).
#>
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

$repo = Split-Path -Parent $PSScriptRoot
$scripts = Join-Path $repo 'scripts'
$shell = (Get-Process -Id $PID).Path
. (Join-Path $scripts 'common.ps1')

$savedVariables = @{}
foreach ($name in 'SSBRIDGE_HOME', 'SSBRIDGE_TEST_HOOKS_FILE', 'SSBRIDGE_TEST_PACKAGE', 'SSBRIDGE_TEST_REDIRECTED', 'SSBRIDGE_TEST_LOCALAPPDATA',
    'SSBRIDGE_TEST_STAGING', 'SSBRIDGE_TEST_VIRTUALIZED', 'SSBRIDGE_TEST_CLAUDE_LOG', 'PATH') {
    $savedVariables[$name] = [Environment]::GetEnvironmentVariable($name)
    if ($name -ne 'PATH') { [Environment]::SetEnvironmentVariable($name, $null) }
}

# Run from inside an app package (or a shell whose writes Windows redirects to one's private copy,
# package identity or not), this test's own files must be where processes outside it see them.
$realPackage = Get-AppPackage
$work = $null
if ($realPackage) {
    $work = New-SharedFolder
    if (-not $work) { throw "Running inside the app package $realPackage, and found no folder that processes outside it see too." }
}
else {
    $work = Join-Path ([IO.Path]::GetTempPath()) ('ssbridge-roundtrip-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    New-Item -ItemType Directory -Path $work | Out-Null
}
$local = Join-Path $work 'local'                 # stands in for %LOCALAPPDATA%
$support = Join-Path $local 'ServiceStudioBridge'
$hooksFile = Join-Path $work 'hooks'
$bin = Join-Path $support 'bin'
$dll = Join-Path $bin 'ServiceStudioBridge.Hook.dll'
$config = Join-Path $support 'config.json'
$tokenFile = Join-Path $support 'token'
$downloads = Join-Path $support 'downloads'
$package = 'Fake.Package_test123'
$virtual = Join-Path $local "Packages\$package\LocalCache\Local\ServiceStudioBridge"
$stage1 = Join-Path $work 'stage1'
$stage2 = Join-Path $work 'stage2'
$claudeLog = Join-Path $work 'claude.log'
$newestClaude = Join-Path $local 'Claude-Data\claude_test\claude-code\2.1.10\bbb\claude.exe'
$other = 'C:\Somewhere\Other Hook.dll'
$testPort = 48731
$failures = 0
$lastOutput = ''
$log = ''
$hostProcess = $null
$leftovers = @()

function Check([string]$Name, $Expected, $Actual) {
    if ("$Expected" -ceq "$Actual") { Write-Output "ok   $Name" }
    else {
        Write-Output "FAIL ${Name}: expected [$Expected], got [$Actual]"
        $script:failures++
    }
}

function YesNo([bool]$Value) { if ($Value) { 'yes' } else { 'no' } }

function Read-Text([string]$Path) { if (Test-Path -LiteralPath $Path) { [IO.File]::ReadAllText($Path) } else { '(absent)' } }

function Names([string]$Folder) {
    if (-not (Test-Path -LiteralPath $Folder)) { return '(absent)' }
    (Get-ChildItem -LiteralPath $Folder -Force | ForEach-Object { $_.Name } | Sort-Object) -join ' '
}

# Names, times and sizes of everything in a folder: equal before and after means nothing changed.
function Fingerprint([string]$Folder) {
    if (-not (Test-Path -LiteralPath $Folder)) { return 'absent' }
    $lines = @(@(Get-Item -LiteralPath $Folder -Force) + @(Get-ChildItem -LiteralPath $Folder -Recurse -Force) |
        ForEach-Object { "$($_.FullName)|$($_.LastWriteTimeUtc.Ticks)|$(if ($_.PSIsContainer) { '' } else { $_.Length })" })
    return ($lines -join "`n")
}

# Runs a PowerShell script in a child PowerShell like this one; returns its exit code and keeps
# what it printed in $lastOutput.
function Invoke-File([string]$Path, [string[]]$Arguments = @()) {
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try { $output = & $shell -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $Path @Arguments 2>&1 | ForEach-Object { "$_" } }
    finally { $ErrorActionPreference = $previous }
    $code = $LASTEXITCODE
    $script:lastOutput = $output -join [Environment]::NewLine
    $script:log += "`n--- $(Split-Path -Leaf $Path) $Arguments (exit $code)`n$($script:lastOutput)"
    return $code
}

function Invoke-Script([string]$Name, [string[]]$Arguments = @()) { Invoke-File (Join-Path $scripts $Name) $Arguments }

# Runs PowerShell code in a child, with common.ps1 loaded, or as a user pastes it into PowerShell.
function Invoke-Code([string]$Code, [switch]$Plain) {
    $file = Join-Path $work 'code.ps1'
    $text = if ($Plain) { $Code } else { ". $(Quote-Literal (Join-Path $scripts 'common.ps1'))`n$Code" }
    [IO.File]::WriteAllText($file, $text, (New-Object Text.UTF8Encoding $true))
    Invoke-File $file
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

# The stand-in claude.exe, a .NET Framework program (as the real one, it isn't .NET Core): logs
# the arguments it gets, as the program reads them, to SSBRIDGE_TEST_CLAUDE_LOG.
function New-FakeClaude {
    $csc = @('Framework64', 'Framework') | ForEach-Object { Join-Path $env:SystemRoot "Microsoft.NET\$_\v4.0.30319\csc.exe" } | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
    if (-not $csc) { throw "No .NET Framework C# compiler (csc.exe) to build the stand-in claude.exe." }
    $source = Join-Path $work 'FakeClaude.cs'
    [IO.File]::WriteAllText($source, @'
using System;
using System.IO;
static class FakeClaude {
    static int Main(string[] args) {
        File.AppendAllText(Environment.GetEnvironmentVariable("SSBRIDGE_TEST_CLAUDE_LOG"), string.Join("\n", args) + "\n--\n");
        Console.WriteLine("stand-in claude: " + string.Join(" ", args));
        return 0;
    }
}
'@)
    $exe = Join-Path $work 'claude.exe'
    $built = & $csc /nologo /out:$exe $source 2>&1
    if ($LASTEXITCODE -ne 0) { $built; throw "Building the stand-in claude.exe failed." }
    # The Claude desktop app's layout: claude_<id>\claude-code\<version>\<build>\claude.exe. The
    # newest version wins (2.1.10, not 2.1.9), wherever it is: its folder, or a package's copy of it.
    foreach ($path in @($newestClaude, (Join-Path $local 'Claude-Data\claude_test\claude-code\2.1.9\aaa\claude.exe'),
            (Join-Path $local 'Packages\Claude_test\LocalCache\Local\Claude-Data\claude_test\claude-code\2.1.2\ccc\claude.exe'))) {
        New-Item -ItemType Directory -Path (Split-Path -Parent $path) -Force | Out-Null
        Copy-Item -LiteralPath $exe -Destination $path
    }
}

# What the stand-in claude.exe was called with, one array of arguments per call.
function Get-ClaudeCalls {
    if (-not (Test-Path -LiteralPath $claudeLog)) { return @() }
    $calls = [IO.File]::ReadAllText($claudeLog).Split(@("`n--`n"), [StringSplitOptions]::RemoveEmptyEntries)
    return @($calls | ForEach-Object { , @($_.Split("`n")) })
}

# The PowerShell line the installer prints to register the bridge.
function Get-PrintedCommand([string]$Output) {
    return ($Output -split "`r?`n" | Where-Object { $_ -match "^\s*& '.*' mcp add-json " } | Select-Object -First 1).Trim()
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

function Add-Leftover {
    $moved = [regex]::Match($script:lastOutput, 'moved to (.+?); delete it').Groups[1].Value
    if ($moved) { $script:leftovers += $moved }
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

try {
    # The scripts' own detection, here, as they'd run: package identity, then where a file lands.
    Check "package detection runs" 0 (Invoke-Code '$found = Get-AppPackage; if ($found) { "package: $found" } else { "package: none" }')
    if ($realPackage) {
        Write-Output "info this runs where Windows redirects writes to an app package's private copy: $realPackage"
        Check "package detection finds it" "package: $realPackage" $lastOutput.Trim()
    }
    else { Check "package detection says this shell's writes aren't redirected" 'package: none' $lastOutput.Trim() }

    $env:SSBRIDGE_HOME = $support
    $env:SSBRIDGE_TEST_HOOKS_FILE = $hooksFile
    $env:SSBRIDGE_TEST_LOCALAPPDATA = $local
    $env:SSBRIDGE_TEST_CLAUDE_LOG = $claudeLog
    # A claude on PATH would come first: the scripts must find the Claude app's stand-in.
    $env:PATH = (Split-List $env:PATH | Where-Object { -not (Test-Path -LiteralPath (Join-Path $_ 'claude.exe')) -and -not (Test-Path -LiteralPath (Join-Path $_ 'claude.cmd')) }) -join ';'
    New-FakeClaude
    [IO.File]::WriteAllText($hooksFile, $other)   # another hook already set, as on a real machine

    # From here on, no package identity; the files the scripts write land in this test's folder,
    # which processes outside see.
    $env:SSBRIDGE_TEST_PACKAGE = '-'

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
    $me = [Security.Principal.WindowsIdentity]::GetCurrent().User
    $userOnly = {
        $acl = Get-Acl -LiteralPath $tokenFile
        $rules = @($acl.Access)
        YesNo ($acl.AreAccessRulesProtected -and $rules.Count -eq 1 -and -not $rules[0].IsInherited -and
            $rules[0].IdentityReference.Translate([Security.Principal.SecurityIdentifier]).Equals($me))
    }
    Check "token readable by the user only" yes (& $userOnly)
    Check "variable keeps the other hook and adds ours" "$other;$dll" (Read-Text $hooksFile)

    # The registration it prints: a PowerShell command for the Claude app's newest claude.exe, run
    # here as a user would paste it; then its headersHelper, run as Claude Code runs it.
    $printed = Get-PrintedCommand $installOutput
    Check "install prints a PowerShell command for the Claude app's newest claude.exe" yes (YesNo ($printed -and $printed.StartsWith("& '$newestClaude' mcp add-json --scope user servicestudio-bridge --% ")))
    Check "and no Git Bash one" no (YesNo ($installOutput -match 'Git Bash'))
    Check "and no .claude.json to edit by hand" no (YesNo ($installOutput -match '\.claude\.json'))
    Check "the printed command runs in PowerShell" 0 (Invoke-Code $printed -Plain)
    $call = @(Get-ClaudeCalls)[-1]
    Check "claude gets mcp add-json --scope user servicestudio-bridge and the JSON" 'mcp add-json --scope user servicestudio-bridge' (($call | Select-Object -First 5) -join ' ')
    $entry = $null
    try { $entry = $call[5] | ConvertFrom-Json } catch { }
    Check "the JSON arrives whole" yes (YesNo ($call.Count -eq 6 -and $null -ne $entry))
    if ($entry) {
        Check "registration is HTTP" 'http' $entry.type
        Check "registration has the bridge's address" 'http://127.0.0.1:48720/mcp' $entry.url
        Check "registration runs headers.cmd" ('"' + (Join-Path $support 'headers.cmd') + '"') $entry.headersHelper
        Check "headersHelper prints the header, run as Claude Code runs it" "0 {`"Authorization`":`"Bearer $token`"}" (Invoke-Helper $entry.headersHelper)
    }

    Check "re-install with -Port succeeds" 0 (Invoke-Script 'install.ps1' @('-Port', "$testPort"))
    Check "re-install keeps the token" $token (Read-Text $tokenFile)
    Check "re-install keeps the token readable by the user only" yes (& $userOnly)
    Check "re-install with -Port changes the port" yes (YesNo ((Read-Text $config) -match "`"port`": $testPort"))
    Check "re-install doesn't add the hook twice" "$other;$dll" (Read-Text $hooksFile)
    Check "re-install without -Port succeeds" 0 (Invoke-Script 'install.ps1')
    Check "re-install without -Port keeps it" yes (YesNo ((Read-Text $config) -match "`"port`": $testPort"))
    Check "re-install leaves no build folders behind" 'bin config.json headers.cmd token' (Names $support)

    # -Register: replaces any earlier registration with this one.
    Remove-Item -LiteralPath $claudeLog -Force
    Check "install -Register succeeds" 0 (Invoke-Script 'install.ps1' @('-Register'))
    Check "and says so" yes (YesNo ($lastOutput -match 'Registered with Claude Code'))
    $calls = @(Get-ClaudeCalls)
    Check "-Register removes an earlier registration first" 'mcp remove --scope user servicestudio-bridge' ($calls[0] -join ' ')
    Check "then adds the bridge" 'mcp add-json --scope user servicestudio-bridge' (($calls[1] | Select-Object -First 5) -join ' ')
    $entry = $null
    try { $entry = $calls[1][5] | ConvertFrom-Json } catch { }
    Check "with its address" "http://127.0.0.1:$testPort/mcp" $(if ($entry) { $entry.url })

    # Service Studio (or any .NET app) has the hook loaded while you update or uninstall.
    $dotnet = Get-Command dotnet -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1 | ForEach-Object { $_.Path }
    if (-not $dotnet) { $dotnet = Join-Path $env:LOCALAPPDATA 'Microsoft\dotnet\dotnet.exe' }
    $savedHooks = $env:DOTNET_STARTUP_HOOKS
    $env:DOTNET_STARTUP_HOOKS = $null
    $build = & $dotnet build (Join-Path $repo 'tests\fake-host\FakeHost.csproj') -c Release -f net10.0 -nologo -v q -o (Join-Path $work 'host')
    $env:DOTNET_STARTUP_HOOKS = $savedHooks
    if ($LASTEXITCODE -ne 0) { $build; throw "Building the stand-in Service Studio failed." }
    $hostProcess = Start-FakeStudio
    Check "stand-in Service Studio runs the installed bridge" yes (YesNo (Test-Port $testPort))
    Check "update succeeds while a program has the hook and the bridge loaded" 0 (Invoke-Script 'install.ps1')
    Check "and doesn't take the port the bridge listens on for one Windows reserves" no (YesNo ($lastOutput -match 'Windows reserves'))
    Check "re-install with -Port and the port the bridge listens on succeeds" 0 (Invoke-Script 'install.ps1' @('-Port', "$testPort"))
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
    Add-Leftover
    Check "variable keeps only the other hook" $other (Read-Text $hooksFile)
    Check "install folder removed, downloads included" no (YesNo (Test-Path -LiteralPath $support))
    Check "uninstall prints how to unregister with the Claude app's claude.exe" yes (YesNo ($lastOutput.Contains("& '$newestClaude' mcp remove --scope user servicestudio-bridge")))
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
    Remove-Item -LiteralPath "$hooksFile.machine" -Force

    # The variable never names a hook that isn't there, whatever runs it.
    $missing = Join-Path $work 'nowhere\ServiceStudioBridge.Hook.dll'
    [IO.File]::WriteAllText($hooksFile, $other)
    Check "won't add a hook that isn't there to the variable" 1 (Invoke-Code "Add-HookEntry $(Quote-Literal $missing)")
    Check "and leaves the variable as it was" $other (Read-Text $hooksFile)
    [IO.File]::WriteAllText($hooksFile, "$other;$missing")
    Check "nor keep one" 1 (Invoke-Code "Add-HookEntry $(Quote-Literal $missing)")
    Check "and says .NET apps won't start while the variable names it" yes (YesNo ($lastOutput -match "won't start while it does"))
    Check "leaving the variable as it was" "$other;$missing" (Read-Text $hooksFile)
    # One this shell sees and processes outside it don't (a PowerShell drive exists in this process
    # only, as a package's private copy shows to its own processes only).
    $view = Join-Path $work 'view'
    New-Item -ItemType Directory -Path $view -Force | Out-Null
    [IO.File]::WriteAllText((Join-Path $view 'ServiceStudioBridge.Hook.dll'), 'x')
    [IO.File]::WriteAllText($hooksFile, $other)
    Check "nor add one only this shell sees, checking from outside" 1 (Invoke-Code "New-PSDrive -Name ssbview -PSProvider FileSystem -Root $(Quote-Literal $view) | Out-Null; Add-HookEntry 'ssbview:\ServiceStudioBridge.Hook.dll' -CheckOutside")
    Check "and says programs outside don't see it" yes (YesNo ($lastOutput -match 'for programs outside this shell'))
    Check "leaving the variable as it was" $other (Read-Text $hooksFile)
    $seenFile = Join-Path $view 'ServiceStudioBridge.Hook.dll'
    Check "but adds one programs outside see too" 0 (Invoke-Code "Add-HookEntry $(Quote-Literal $seenFile) -CheckOutside")
    Check "to the variable" "$other;$seenFile" (Read-Text $hooksFile)
    [IO.File]::WriteAllText($hooksFile, $other)

    # --- From inside an app package (simulated) -----------------------------------------------
    # As an earlier install from inside the Claude app left it: the variable names the hook, which
    # exists only in the package's private copy of the bridge's folder.
    $env:SSBRIDGE_TEST_PACKAGE = $package
    $env:SSBRIDGE_TEST_STAGING = "$stage1;$stage2"
    $env:SSBRIDGE_TEST_VIRTUALIZED = "$stage1\*"   # Windows redirects the first folder for the package (as it might %TEMP%)
    New-Item -ItemType Directory -Path $stage1, $stage2, (Join-Path $virtual 'bin') -Force | Out-Null
    [IO.File]::WriteAllText((Join-Path $virtual 'bin\ServiceStudioBridge.Hook.dll'), 'old')
    [IO.File]::WriteAllText((Join-Path $virtual 'token'), 'old')
    [IO.File]::WriteAllText($hooksFile, "$other;$dll")

    Check "packaged: install succeeds" 0 (Invoke-Script 'install.ps1')
    $packagedOutput = $lastOutput
    Check "packaged: installs from a process outside the package" yes (YesNo ($packagedOutput -match 'installing from a process outside the package'))
    Check "packaged: relays what that process printed" yes (YesNo ($packagedOutput -match 'Installed Service Studio MCP Bridge'))
    Check "packaged: the hook is where the variable says" yes (YesNo (Test-Path -LiteralPath $dll -PathType Leaf))
    Check "packaged: the bridge is next to it" yes (YesNo (Test-Path -LiteralPath (Join-Path $bin 'ServiceStudioBridge.dll')))
    Check "packaged: install records the version" $version (Read-Text (Join-Path $bin 'VERSION')).Trim()
    Check "packaged: config has the default port" '{ "port": 48720 }' ((Read-Text $config) -replace '\s+', ' ').Trim()
    $token = Read-Text $tokenFile
    Check "packaged: token is 64 hex characters" yes (YesNo ($token -cmatch '^[0-9a-f]{64}$'))
    Check "packaged: token readable by the user only" yes (& $userOnly)
    Check "packaged: variable names the hook once" "$other;$dll" (Read-Text $hooksFile)
    Check "packaged: the package's old private copy is deleted" no (YesNo (Test-Path -LiteralPath $virtual))
    Check "packaged: says so" yes (YesNo ($packagedOutput.Contains("private copy of the bridge's folder: $virtual")))
    Check "packaged: builds where the outside sees it, and cleans up" '|' "$(Names $stage1)|$(Names $stage2)"
    $printed = Get-PrintedCommand $packagedOutput
    Check "packaged: prints the registration command" 0 (Invoke-Code $printed -Plain)
    $entry = $null
    try { $entry = @(Get-ClaudeCalls)[-1][5] | ConvertFrom-Json } catch { }
    Check "packaged: with the bridge's address" 'http://127.0.0.1:48720/mcp' $(if ($entry) { $entry.url })

    Check "packaged: re-install with -Port succeeds" 0 (Invoke-Script 'install.ps1' @('-Port', "$testPort"))
    Check "packaged: re-install keeps the token" $token (Read-Text $tokenFile)
    Check "packaged: re-install keeps the token readable by the user only" yes (& $userOnly)
    Check "packaged: re-install with -Port changes the port" yes (YesNo ((Read-Text $config) -match "`"port`": $testPort"))
    $hostProcess = Start-FakeStudio
    Check "packaged: stand-in Service Studio runs the installed bridge" yes (YesNo (Test-Port $testPort))
    Check "packaged: update succeeds while it has the hook loaded" 0 (Invoke-Script 'install.ps1')
    Check "packaged: the program keeps running" yes (YesNo (-not $hostProcess.HasExited))
    Stop-FakeStudio
    Check "packaged: the next install succeeds" 0 (Invoke-Script 'install.ps1')
    Check "packaged: and leaves no build folders behind" no (YesNo ((Test-Path -LiteralPath (Join-Path $support 'bin.new')) -or (Test-Path -LiteralPath (Join-Path $support 'stale'))))

    # Nothing changes when the outside doesn't see what the inside wrote.
    $before = Fingerprint $support
    $hooksBefore = Read-Text $hooksFile
    $env:SSBRIDGE_TEST_VIRTUALIZED = "$stage1\*;$stage2\*"
    Check "packaged: with no folder both sides see, install fails" 1 (Invoke-Script 'install.ps1')
    Check "packaged: and says why" yes (YesNo ($lastOutput -match 'Found no folder that both'))
    Check "packaged: changing no file" $before (Fingerprint $support)
    Check "packaged: and not the variable" $hooksBefore (Read-Text $hooksFile)
    $env:SSBRIDGE_TEST_VIRTUALIZED = "$stage1\*;*\bin\ServiceStudioBridge.Hook.dll"
    Check "packaged: with a built hook the outside doesn't see, install fails" 1 (Invoke-Script 'install.ps1')
    Check "packaged: and says why" yes (YesNo ($lastOutput -match "isn't all visible outside it"))
    Check "packaged: changing no file" $before (Fingerprint $support)
    Check "packaged: and not the variable" $hooksBefore (Read-Text $hooksFile)
    Check "packaged: and cleans up" '|' "$(Names $stage1)|$(Names $stage2)"
    $env:SSBRIDGE_TEST_VIRTUALIZED = "$stage1\*"

    # Uninstall takes the hook out of the variable before deleting any file: if it can't, it stops.
    Set-ItemProperty -LiteralPath $hooksFile -Name IsReadOnly -Value $true
    $code = Invoke-Script 'uninstall.ps1' @('-DeleteDownloads')
    Set-ItemProperty -LiteralPath $hooksFile -Name IsReadOnly -Value $false
    Check "packaged: uninstall fails when the variable can't change" 1 $code
    Check "packaged: and says nothing was removed" yes (YesNo ($lastOutput -match 'Nothing was removed'))
    Check "packaged: deleting no file" $before (Fingerprint $support)
    Check "packaged: the variable as it was" $hooksBefore (Read-Text $hooksFile)

    # Uninstall from the package: done outside it, the package's private copy included.
    New-Item -ItemType Directory -Path (Join-Path $virtual 'bin') -Force | Out-Null
    [IO.File]::WriteAllText((Join-Path $virtual 'bin\ServiceStudioBridge.Hook.dll'), 'old')
    New-Item -ItemType Directory -Path $downloads -Force | Out-Null
    [IO.File]::WriteAllText((Join-Path $downloads 'Sample.oml'), 'x')
    Check "packaged: uninstall that can't ask succeeds" 0 (Invoke-Script 'uninstall.ps1')
    Add-Leftover
    Check "packaged: uninstalls from a process outside the package" yes (YesNo ($lastOutput -match 'uninstalling from a process outside the package'))
    Check "packaged: variable keeps only the other hook" $other (Read-Text $hooksFile)
    Check "packaged: keeps the downloads, removing the rest" 'downloads' (Names $support)
    Check "packaged: deletes the package's private copy" no (YesNo (Test-Path -LiteralPath $virtual))
    Check "packaged: prints how to unregister" yes (YesNo ($lastOutput.Contains("& '$newestClaude' mcp remove --scope user servicestudio-bridge")))
    Check "packaged: uninstall -DeleteDownloads succeeds" 0 (Invoke-Script 'uninstall.ps1' @('-DeleteDownloads'))
    Check "packaged: install folder gone" no (YesNo (Test-Path -LiteralPath $support))
    Check "packaged: and leaves no folder behind" '|' "$(Names $stage1)|$(Names $stage2)"

    # --- No package identity, writes redirected all the same (simulated) ------------------------
    # A shell Claude Code starts in the Claude desktop app: GetCurrentPackageFamilyName finds no
    # package, and what it writes under %LOCALAPPDATA% still lands in the app's private copy.
    $env:SSBRIDGE_TEST_PACKAGE = '-'
    $env:SSBRIDGE_TEST_REDIRECTED = $package
    Check "no identity: detection finds the package its writes land in" 0 (Invoke-Code '$found = Get-AppPackage; if ($found) { "package: $found" } else { "package: none" }')
    Check "no identity: and names it" "package: $package" $lastOutput.Trim()
    $env:SSBRIDGE_TEST_REDIRECTED = '*'
    Check "no identity, writes landing where the outside doesn't see them: detection runs" 0 (Invoke-Code '$found = Get-AppPackage; if ($found) { "package: $found" } else { "package: none" }')
    Check "no identity: and says so" 'package: an unidentified app package' $lastOutput.Trim()
    $probes = @(Get-ChildItem -LiteralPath $local -Recurse -Force -File -Filter 'ssbridge-probe-*')
    Check "no identity: detection leaves no file behind" 0 $probes.Count
    $env:SSBRIDGE_TEST_REDIRECTED = $package

    # From the state an install from such a shell left before: the variable names a hook that
    # exists only in the package's private copy.
    New-Item -ItemType Directory -Path (Join-Path $virtual 'bin') -Force | Out-Null
    [IO.File]::WriteAllText((Join-Path $virtual 'bin\ServiceStudioBridge.Hook.dll'), 'old')
    [IO.File]::WriteAllText($hooksFile, "$other;$dll")
    Check "no identity: install succeeds" 0 (Invoke-Script 'install.ps1')
    Check "no identity: installs from a process outside the package" yes (YesNo ($lastOutput -match 'installing from a process outside the package'))
    Check "no identity: the hook is where the variable says" yes (YesNo (Test-Path -LiteralPath $dll -PathType Leaf))
    Check "no identity: token readable by the user only" yes (& $userOnly)
    Check "no identity: variable names the hook once" "$other;$dll" (Read-Text $hooksFile)
    Check "no identity: the package's old private copy is deleted" no (YesNo (Test-Path -LiteralPath $virtual))
    Check "no identity: uninstall succeeds" 0 (Invoke-Script 'uninstall.ps1' @('-DeleteDownloads'))
    Check "no identity: uninstalls from a process outside the package" yes (YesNo ($lastOutput -match 'uninstalling from a process outside the package'))
    Check "no identity: variable keeps only the other hook" $other (Read-Text $hooksFile)
    Check "no identity: install folder gone" no (YesNo (Test-Path -LiteralPath $support))
    Check "no identity: and leaves no folder behind" '|' "$(Names $stage1)|$(Names $stage2)"
}
finally {
    Stop-FakeStudio
    foreach ($name in $savedVariables.Keys) { [Environment]::SetEnvironmentVariable($name, $savedVariables[$name]) }
    if (Test-Path -LiteralPath $hooksFile) { Set-ItemProperty -LiteralPath $hooksFile -Name IsReadOnly -Value $false -ErrorAction SilentlyContinue }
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
