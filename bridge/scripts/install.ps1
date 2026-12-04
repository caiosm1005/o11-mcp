<#
.SYNOPSIS
    Installs Service Studio MCP Bridge for the current Windows user: no package, no admin rights.

.DESCRIPTION
    Usage: powershell -NoProfile -ExecutionPolicy Bypass -File bridge\scripts\install.ps1 [-Port <port>]

    The bridge works with whichever environment Service Studio is signed in to: nothing here names
    one. Everything lands in %LOCALAPPDATA%\ServiceStudioBridge\ (SSBRIDGE_HOME overrides it, as it
    does for the bridge): the hook and the bridge (bin\, with its VERSION), config.json, token,
    headers.cmd and the log. The hook goes in your user DOTNET_STARTUP_HOOKS variable, next to any
    hook already there; Windows keeps user variables, so nothing runs at login.

    Re-running it rebuilds the hook and keeps the token (and the port, unless you pass a new one):
    that's how an installed bridge is updated. Every .NET app you start loads the hook, and Windows
    won't overwrite a file a running program has loaded, so an update moves the old files aside
    (into stale\, renaming works on a loaded file) and puts the new ones in their place. Programs
    already running keep the old files; the next install deletes them once nothing holds them.

.PARAMETER Port
    The port the bridge listens on (48720 by default). Kept on later installs unless given again.

.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File bridge\scripts\install.ps1
#>
[CmdletBinding()]
param(
    [int]$Port
)

$ErrorActionPreference = 'Stop'

$repo = Split-Path -Parent $PSScriptRoot
$support = if ($env:SSBRIDGE_HOME) { $env:SSBRIDGE_HOME } else { Join-Path $env:LOCALAPPDATA 'ServiceStudioBridge' }
$support = [IO.Path]::GetFullPath($support)
$bin = Join-Path $support 'bin'
# The assembly DOTNET_STARTUP_HOOKS names: a .NET Standard loader that every .NET app can load
# and that loads the bridge (ServiceStudioBridge.dll, next to it) inside Service Studio only.
$dll = Join-Path $bin 'ServiceStudioBridge.Hook.dll'
$defaultPort = 48720

function Fail([int]$Code, [string]$Message) {
    [Console]::Error.WriteLine($Message)
    exit $Code
}

# The user-scope DOTNET_STARTUP_HOOKS. tests\install-roundtrip.ps1 sets SSBRIDGE_TEST_HOOKS_FILE so
# that a file stands in for it (and <file>.machine for the machine-scope one): the test never
# changes your real variables.
function Get-Hooks([string]$Scope) {
    if ($env:SSBRIDGE_TEST_HOOKS_FILE) {
        $file = if ($Scope -eq 'Machine') { "$env:SSBRIDGE_TEST_HOOKS_FILE.machine" } else { $env:SSBRIDGE_TEST_HOOKS_FILE }
        if (Test-Path -LiteralPath $file) { return [IO.File]::ReadAllText($file) }
        return $null
    }
    return [Environment]::GetEnvironmentVariable('DOTNET_STARTUP_HOOKS', $Scope)
}

function Set-UserHooks([string]$Value) {
    if ($env:SSBRIDGE_TEST_HOOKS_FILE) {
        [IO.File]::WriteAllText($env:SSBRIDGE_TEST_HOOKS_FILE, $Value)
        return
    }
    # Writes the registry and tells running programs (Explorer, so the Start menu) it changed.
    [Environment]::SetEnvironmentVariable('DOTNET_STARTUP_HOOKS', $Value, 'User')
}

function Split-Hooks([string]$Value) {
    if ([string]::IsNullOrEmpty($Value)) { return @() }
    return @($Value.Split(';') | Where-Object { $_.Trim() -ne '' })
}

function Test-SameFile([string]$A, [string]$B) {
    return [string]::Equals($A.Trim().Replace('/', '\'), $B.Replace('/', '\'), [StringComparison]::OrdinalIgnoreCase)
}

# Windows reserves port ranges for Hyper-V, WSL and others (they can change at each boot), and
# nothing can listen on a port in one. Returns the range that holds $Number, or $null.
function Get-ExcludedRange([int]$Number) {
    foreach ($family in 'ipv4', 'ipv6') {
        try { $lines = & netsh interface $family show excludedportrange protocol=tcp 2>$null } catch { continue }
        foreach ($line in $lines) {
            if ($line -match '^\s*(\d+)\s+(\d+)') {
                if ($Number -ge [int]$Matches[1] -and $Number -le [int]$Matches[2]) { return "$($Matches[1])-$($Matches[2])" }
            }
        }
    }
    return $null
}

# Runs a program, returning its exit code and everything it printed. Windows PowerShell stops on a
# program's error output when $ErrorActionPreference is Stop, hence Continue around the call.
function Invoke-Program([string]$File, [string[]]$Arguments) {
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try { $output = & $File @Arguments 2>&1 | ForEach-Object { "$_" } } finally { $ErrorActionPreference = $previous }
    return [pscustomobject]@{ Code = $LASTEXITCODE; Output = ($output -join [Environment]::NewLine) }
}

function Find-Dotnet {
    $command = Get-Command dotnet -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($command) { return $command.Path }
    foreach ($folder in @($env:DOTNET_ROOT, (Join-Path $env:LOCALAPPDATA 'Microsoft\dotnet'), (Join-Path $env:ProgramFiles 'dotnet'))) {
        if ($folder -and (Test-Path -LiteralPath (Join-Path $folder 'dotnet.exe'))) { return (Join-Path $folder 'dotnet.exe') }
    }
    return $null
}

# Readable and writable by the current user only: no inherited entries, one rule.
function Protect-File([string]$Path) {
    $sid = [Security.Principal.WindowsIdentity]::GetCurrent().User
    $acl = New-Object System.Security.AccessControl.FileSecurity
    $acl.SetAccessRuleProtection($true, $false)
    $rule = New-Object System.Security.AccessControl.FileSystemAccessRule($sid, [System.Security.AccessControl.FileSystemRights]::FullControl, [System.Security.AccessControl.AccessControlType]::Allow)
    $acl.AddAccessRule($rule)
    Set-Acl -LiteralPath $Path -AclObject $acl
}

# Puts the new build in bin\ one file at a time: the old file goes into $Aside (a rename, which
# Windows allows on a file a running program has loaded), the new one takes its place right away,
# so the hook's path is missing only for that instant. If a file can't be moved, everything done
# so far is undone and the install stops.
function Update-Bin([string]$Staging, [string]$Bin, [string]$Aside) {
    $names = @(@(Get-ChildItem -LiteralPath $Bin -Force) + @(Get-ChildItem -LiteralPath $Staging -Force) | ForEach-Object { $_.Name } | Sort-Object -Unique)
    $done = New-Object System.Collections.Generic.List[string]
    $name = $null
    try {
        foreach ($name in $names) {
            $current = Join-Path $Bin $name
            $new = Join-Path $Staging $name
            if (Test-Path -LiteralPath $current) { Move-Item -LiteralPath $current -Destination (Join-Path $Aside $name) }
            if (Test-Path -LiteralPath $new) { Move-Item -LiteralPath $new -Destination $current }
            $done.Add($name)
        }
    }
    catch {
        $reason = $_.Exception.Message
        $failed = $name
        # The file that failed: back in place if it had been moved aside.
        if ($failed -and -not (Test-Path -LiteralPath (Join-Path $Bin $failed)) -and (Test-Path -LiteralPath (Join-Path $Aside $failed))) {
            Move-Item -LiteralPath (Join-Path $Aside $failed) -Destination (Join-Path $Bin $failed)
        }
        # The files done before it, last first: the new one back to the staging folder, the old one back in place.
        $done.Reverse()
        foreach ($undo in $done) {
            $current = Join-Path $Bin $undo
            if ((Test-Path -LiteralPath $current) -and -not (Test-Path -LiteralPath (Join-Path $Staging $undo))) {
                Move-Item -LiteralPath $current -Destination (Join-Path $Staging $undo)
            }
            if (Test-Path -LiteralPath (Join-Path $Aside $undo)) { Move-Item -LiteralPath (Join-Path $Aside $undo) -Destination $current }
        }
        Fail 1 "Couldn't replace $(Join-Path $Bin $failed): $reason`nA program has it open and won't let it be moved. Close that program (signing out and back in closes them all), then run this again. Nothing was changed."
    }
}

# 0. Arguments and prerequisites.
$portGiven = $PSBoundParameters.ContainsKey('Port')
if ($portGiven) {
    if ($Port -lt 1 -or $Port -gt 65535) { Fail 2 "-Port must be between 1 and 65535." }
    if ($Port -ge 41800 -and $Port -le 41860) { Fail 2 "Port $Port is in the range Service Studio's own MCP server may use (41820 and up): pick another." }
}
$config = Join-Path $support 'config.json'
$writeConfig = $portGiven -or -not (Test-Path -LiteralPath $config)
# (PowerShell names ignore case: $listenPort, not $port, or it would overwrite -Port.)
$listenPort = $defaultPort
if ($portGiven) { $listenPort = $Port }
elseif (-not $writeConfig) {
    $match = [regex]::Match([IO.File]::ReadAllText($config), '"port"\s*:\s*(\d+)')
    if ($match.Success) { $listenPort = [int]$match.Groups[1].Value }
}
$excluded = Get-ExcludedRange $listenPort
if ($excluded -and $writeConfig) {
    Fail 2 "Port $listenPort is in a range Windows reserves ($excluded; see: netsh interface ipv4 show excludedportrange protocol=tcp): pass -Port with another one."
}
$dotnet = Find-Dotnet
if (-not $dotnet) { Fail 1 "Building the hook needs the .NET SDK 10 (https://dot.net)." }

# 1. Build into bin.new, then swap the files into bin\.
New-Item -ItemType Directory -Path $support -Force | Out-Null
$staging = Join-Path $support 'bin.new'
$stale = Join-Path $support 'stale'
if (Test-Path -LiteralPath $staging) { Remove-Item -LiteralPath $staging -Recurse -Force }
# Old files that a program held at an earlier install: deleted now, unless one still holds them.
if (Test-Path -LiteralPath $stale) {
    Get-ChildItem -LiteralPath $stale -Force | ForEach-Object { Remove-Item -LiteralPath $_.FullName -Recurse -Force -ErrorAction SilentlyContinue }
}
# The build's own processes (MSBuild nodes outlive it) mustn't load the installed hook, or they'd hold it.
$savedHooks = $env:DOTNET_STARTUP_HOOKS
$env:DOTNET_STARTUP_HOOKS = $null
try {
    foreach ($project in @((Join-Path $repo 'src\ServiceStudioBridge.csproj'), (Join-Path $repo 'src\Hook\ServiceStudioBridge.Hook.csproj'))) {
        $build = Invoke-Program $dotnet @('build', $project, '-c', 'Release', '-nologo', '-v', 'q', '-o', $staging)
        if ($build.Code -ne 0) {
            Write-Output $build.Output
            Fail 1 "Building $project failed (see above)."
        }
    }
}
finally {
    $env:DOTNET_STARTUP_HOOKS = $savedHooks
}
# The version agents compare with BRIDGE.md's to offer an update, readable without Service Studio.
$props = [IO.File]::ReadAllText((Join-Path $repo 'src\Directory.Build.props'))
$version = [regex]::Match($props, '<Version>([^<]+)</Version>').Groups[1].Value
[IO.File]::WriteAllText((Join-Path $staging 'VERSION'), "$version`n")
if (Test-Path -LiteralPath $bin) {
    $aside = Join-Path $stale (Get-Date).ToString('yyyyMMddHHmmssfff')
    New-Item -ItemType Directory -Path $aside -Force | Out-Null
    Update-Bin $staging $bin $aside
    Remove-Item -LiteralPath $staging -Recurse -Force
    Remove-Item -LiteralPath $aside -Recurse -Force -ErrorAction SilentlyContinue
}
else {
    Move-Item -LiteralPath $staging -Destination $bin
}
if ((Test-Path -LiteralPath $stale) -and -not (Get-ChildItem -LiteralPath $stale -Force)) { Remove-Item -LiteralPath $stale -Force }

# 2. The port: written on first install or when given.
if ($writeConfig) {
    [IO.File]::WriteAllText($config, "{`n  `"port`": $listenPort`n}`n")
}

# 3. The token clients send, readable by you only, and the helper Claude Code runs to send it.
#    Claude Code runs a headersHelper with cmd.exe on Windows, so the helper is a batch file.
$tokenFile = Join-Path $support 'token'
$existing = ''
if (Test-Path -LiteralPath $tokenFile) { $existing = [IO.File]::ReadAllText($tokenFile).Trim() }
if ($existing.Length -lt 32) {
    $bytes = New-Object byte[] 32
    $random = [Security.Cryptography.RandomNumberGenerator]::Create()
    try { $random.GetBytes($bytes) } finally { $random.Dispose() }
    [IO.File]::WriteAllText($tokenFile, (-join ($bytes | ForEach-Object { $_.ToString('x2') })))
}
Protect-File $tokenFile
$helper = Join-Path $support 'headers.cmd'
$helperText = @'
@echo off
rem Prints the bridge's Authorization header, for Claude Code's headersHelper.
rem Installed by bridge\scripts\install.ps1.
setlocal
if not exist "%~dp0token" exit /b 1
set /p token=<"%~dp0token"
echo {"Authorization":"Bearer %token%"}
'@
[IO.File]::WriteAllText($helper, ($helperText -replace "`r?`n", "`r`n") + "`r`n")

# 4. The hook in the user DOTNET_STARTUP_HOOKS, after any hook already there. A user variable
#    hides the machine one of the same name, so the first one also carries the machine's hooks.
$userValue = Get-Hooks 'User'
$entries = @(Split-Hooks $userValue)
if ($entries.Count -eq 0) { $entries = @(Split-Hooks (Get-Hooks 'Machine')) }
$kept = New-Object System.Collections.Generic.List[string]
$ours = $false
foreach ($entry in $entries) {
    if (Test-SameFile $entry $dll) {
        if ($ours) { continue }
        $ours = $true
    }
    $kept.Add($entry)
}
if (-not $ours) { $kept.Add($dll) }
$newValue = $kept -join ';'
if ($newValue -ne $userValue) { Set-UserHooks $newValue }

# 5. Next steps.
$url = "http://127.0.0.1:$listenPort/mcp"
$helperJson = ('"' + $helper + '"').Replace('\', '\\').Replace('"', '\"')
$json = '{"type":"http","url":"' + $url + '","headersHelper":"' + $helperJson + '"}'
# The JSON as one Windows command-line argument (the rules CommandLineToArgvW reads it with).
$escaped = [regex]::Replace($json, '(\\*)"', [System.Text.RegularExpressions.MatchEvaluator] { param($m) $m.Groups[1].Value + $m.Groups[1].Value + '\"' })
# Named with its extension in the PowerShell command (claude.exe): an npm install also has a
# claude.ps1, which PowerShell would run instead, and --% (pass the rest as is) only works for programs.
$claude = Get-Command claude -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
$claudeConfig = if ($env:CLAUDE_CONFIG_DIR) { Join-Path $env:CLAUDE_CONFIG_DIR '.claude.json' } else { Join-Path $env:USERPROFILE '.claude.json' }

Write-Output "Installed Service Studio MCP Bridge $version."
Write-Output "  Hook:   $dll"
Write-Output "  Config: $config"
Write-Output "  Port:   $listenPort"
if ($excluded) {
    Write-Output ""
    Write-Output "Warning: port $listenPort is now in a range Windows reserves ($excluded), so the bridge can't listen on it. Run this again with -Port and another port, then register the bridge again with the new address."
}
Write-Output ""
Write-Output "Next:"
Write-Output "  1. Quit Service Studio and open it again from the Start menu, so it loads the hook."
Write-Output "     (Programs started before this install, terminals included, don't have the hook yet.)"
if ($claude) {
    Write-Output "  2. Register the bridge with Claude Code (once). In PowerShell:"
    Write-Output "       $($claude.Name) mcp add-json --scope user servicestudio-bridge --% `"$escaped`""
    Write-Output "     or in Git Bash:"
    Write-Output "       claude mcp add-json --scope user servicestudio-bridge '$json'"
}
else {
    Write-Output "  2. Register the bridge with Claude Code (once). The claude command isn't on PATH: with Claude Code"
    Write-Output "     and the Claude app closed, add this entry to the top-level `"mcpServers`" object in"
    Write-Output "     $claudeConfig (add `"mcpServers`": {} if it has none):"
    Write-Output "       `"servicestudio-bridge`": $json"
}
