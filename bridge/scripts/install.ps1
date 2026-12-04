<#
.SYNOPSIS
    Installs Service Studio MCP Bridge for the current Windows user: no package, no admin rights.

.DESCRIPTION
    Usage: powershell -NoProfile -ExecutionPolicy Bypass -File bridge\scripts\install.ps1 [-Port <port>] [-Register]

    The bridge works with whichever environment Service Studio is signed in to: nothing here names
    one. Everything lands in %LOCALAPPDATA%\ServiceStudioBridge\ (SSBRIDGE_HOME overrides it, as it
    does for the bridge): the hook and the bridge (bin\, with its VERSION), config.json, token,
    headers.cmd and the log. The hook goes in your user DOTNET_STARTUP_HOOKS variable, next to any
    hook already there, and only once it's in place: a .NET app whose startup hook is missing
    doesn't start. Windows keeps user variables, so nothing runs at login.

    Run from inside an app package (a shell the Claude desktop app started, say), it builds there
    and installs from a process it starts outside the package, through WMI: Windows would keep the
    files a packaged process writes under %LOCALAPPDATA% where only that package sees them.

    Re-running it rebuilds the hook and keeps the token (and the port, unless you pass a new one):
    that's how an installed bridge is updated. Every .NET app you start loads the hook, and Windows
    won't overwrite a file a running program has loaded, so an update moves the old files aside
    (into stale\, renaming works on a loaded file) and puts the new ones in their place. Programs
    already running keep the old files; the next install deletes them once nothing holds them.

.PARAMETER Port
    The port the bridge listens on (48720 by default). Kept on later installs unless given again.

.PARAMETER Register
    Also register the bridge with Claude Code, at user scope (replacing an earlier registration),
    using the claude command on PATH or the one the Claude desktop app keeps.

.PARAMETER Staged
    For the installer's own use: the folder a packaged run built in, for the process outside it.

.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File bridge\scripts\install.ps1
#>
[CmdletBinding()]
param(
    [int]$Port,
    [switch]$Register,
    [string]$Staged
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
. (Join-Path $PSScriptRoot 'common.ps1')

$repo = Split-Path -Parent $PSScriptRoot
$support = Get-BridgeHome
$bin = Join-Path $support 'bin'
# The assembly DOTNET_STARTUP_HOOKS names: a .NET Standard loader that every .NET app can load
# and that loads the bridge (ServiceStudioBridge.dll, next to it) inside Service Studio only.
$dll = Join-Path $bin 'ServiceStudioBridge.Hook.dll'
$required = @('ServiceStudioBridge.Hook.dll', 'ServiceStudioBridge.dll', 'VERSION')
$defaultPort = 48720
$portGiven = $PSBoundParameters.ContainsKey('Port')

# Windows reserves port ranges for Hyper-V, WSL and others (they can change at each boot), and
# nothing can listen on a port in one. Returns the range that holds $Number, or $null. http.sys
# (which the bridge listens through) lists each port it listens on as a range of its own while it
# does: that one, the running bridge's on an update, doesn't count.
function Get-ExcludedRange([int]$Number) {
    foreach ($family in 'ipv4', 'ipv6') {
        try { $lines = & netsh interface $family show excludedportrange protocol=tcp 2>$null } catch { continue }
        foreach ($line in $lines) {
            if ($line -match '^\s*(\d+)\s+(\d+)') {
                $start = [int]$Matches[1]
                $end = [int]$Matches[2]
                if ($Number -lt $start -or $Number -gt $end) { continue }
                if ($start -eq $end -and (Test-HttpSysListening $Number)) { continue }
                return "$start-$end"
            }
        }
    }
    return $null
}

function Test-HttpSysListening([int]$Number) {
    try { return @(Get-NetTCPConnection -LocalPort $Number -State Listen -ErrorAction Stop | Where-Object { $_.OwningProcess -eq 4 }).Count -gt 0 }
    catch { return $false }
}

# The port: -Port, else the installed config.json's, else the default. One Windows reserves stops
# the install when config.json is to be written.
function Resolve-Port {
    $config = Join-Path $support 'config.json'
    $write = $portGiven -or -not (Test-Path -LiteralPath $config)
    # (PowerShell names ignore case: $value, not $port, or it would overwrite -Port.)
    $value = $defaultPort
    if ($portGiven) { $value = $Port }
    elseif (-not $write) {
        $match = [regex]::Match([IO.File]::ReadAllText($config), '"port"\s*:\s*(\d+)')
        if ($match.Success) { $value = [int]$match.Groups[1].Value }
    }
    $excluded = Get-ExcludedRange $value
    if ($excluded -and $write) {
        Fail 2 "Port $value is in a range Windows reserves ($excluded; see: netsh interface ipv4 show excludedportrange protocol=tcp): pass -Port with another one."
    }
    return [pscustomobject]@{ Port = $value; Write = $write; Excluded = $excluded; Config = $config }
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

# Builds the hook and the bridge into $Output, with a VERSION file.
function Build-Bridge([string]$Dotnet, [string]$Output) {
    # The build's own processes (MSBuild nodes outlive it) mustn't load the installed hook, or they'd hold it.
    $savedHooks = $env:DOTNET_STARTUP_HOOKS
    $env:DOTNET_STARTUP_HOOKS = $null
    try {
        foreach ($project in @((Join-Path $repo 'src\ServiceStudioBridge.csproj'), (Join-Path $repo 'src\Hook\ServiceStudioBridge.Hook.csproj'))) {
            $build = Invoke-Program $Dotnet @('build', $project, '-c', 'Release', '-nologo', '-v', 'q', '-o', $Output)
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
    [IO.File]::WriteAllText((Join-Path $Output 'VERSION'), "$version`n")
}

# Every file under $Folder, with its size and hash, for the process outside to check what it sees.
function Write-Manifest([string]$Folder, [string]$File) {
    $root = $Folder.TrimEnd('\') + '\'
    $lines = @(Get-ChildItem -LiteralPath $Folder -Recurse -Force -File | Sort-Object FullName | ForEach-Object {
        $_.FullName.Substring($root.Length) + '|' + $_.Length + '|' + (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash
    })
    [IO.File]::WriteAllLines($File, [string[]]$lines)
}

# The files the manifest lists that aren't in $Folder as it says.
function Test-Manifest([string]$Folder, [string]$File) {
    if (-not (Test-Path -LiteralPath $File -PathType Leaf)) { return @('(the list of files built)') }
    $wrong = @()
    foreach ($line in [IO.File]::ReadAllLines($File)) {
        $parts = $line.Split('|')
        if ($parts.Count -ne 3) { continue }
        $path = Join-Path $Folder $parts[0]
        if (-not (Test-Path -LiteralPath $path -PathType Leaf) -or (Get-Item -LiteralPath $path).Length -ne [long]$parts[1] -or
            (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash -ne $parts[2]) { $wrong += $parts[0] }
    }
    return $wrong
}

# Readable and writable by the current user only: no inherited entries, one rule. Only the access
# rules are written: Set-Acl would write the audit rules too, which needs a privilege (SeSecurity)
# users don't hold, and fails once the file exists.
function Protect-File([string]$Path) {
    $sid = [Security.Principal.WindowsIdentity]::GetCurrent().User
    $acl = New-Object System.Security.AccessControl.FileSecurity
    $acl.SetAccessRuleProtection($true, $false)
    $rule = New-Object System.Security.AccessControl.FileSystemAccessRule($sid, [System.Security.AccessControl.FileSystemRights]::FullControl, [System.Security.AccessControl.AccessControlType]::Allow)
    $acl.AddAccessRule($rule)
    $file = New-Object System.IO.FileInfo $Path
    if ($file.PSObject.Methods['SetAccessControl']) { $file.SetAccessControl($acl) }   # Windows PowerShell (.NET Framework)
    else { [System.IO.FileSystemAclExtensions]::SetAccessControl($file, $acl) }        # PowerShell 7 (.NET)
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

# Everything after the build. It runs where every program sees what it writes: in the installer's
# own process, or, when that's inside an app package, in one started outside it. $Build holds the
# build; $Manifest, when given, lists its files as the build saw them. Sets $script:installedPort.
function Install-Files([string]$Build, [string]$Manifest) {
    # a. Nothing changes until the port and the build check out.
    $listen = Resolve-Port
    if ($Manifest) {
        $wrong = @(Test-Manifest $Build $Manifest)
        if ($wrong.Count -gt 0) {
            Fail 1 "The build made inside the app package isn't all visible outside it ($($wrong.Count) file(s) missing or different, $($wrong[0]) first), so Windows kept it in the package's private copy. Nothing was changed."
        }
    }
    foreach ($name in $required) {
        if (-not (Test-Path -LiteralPath (Join-Path $Build $name) -PathType Leaf)) { Fail 1 "The build has no $name. Nothing was changed." }
    }
    $version = [IO.File]::ReadAllText((Join-Path $Build 'VERSION')).Trim()

    # b. The build into bin\: a copy next to it (bin.new), then the swap.
    New-Item -ItemType Directory -Path $support -Force | Out-Null
    $staging = Join-Path $support 'bin.new'
    $stale = Join-Path $support 'stale'
    if (-not [string]::Equals($Build.TrimEnd('\'), $staging, [StringComparison]::OrdinalIgnoreCase)) {
        if (Test-Path -LiteralPath $staging) { Remove-Item -LiteralPath $staging -Recurse -Force }
        Copy-Item -LiteralPath $Build -Destination $staging -Recurse
    }
    # Old files that a program held at an earlier install: deleted now, unless one still holds them.
    if (Test-Path -LiteralPath $stale) {
        Get-ChildItem -LiteralPath $stale -Force | ForEach-Object { Remove-Item -LiteralPath $_.FullName -Recurse -Force -ErrorAction SilentlyContinue }
    }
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

    # c. The port: written on first install or when given.
    if ($listen.Write) { [IO.File]::WriteAllText($listen.Config, "{`n  `"port`": $($listen.Port)`n}`n") }

    # d. The token clients send, readable by you only, and the helper Claude Code runs to send it.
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
    $helperText = @'
@echo off
rem Prints the bridge's Authorization header, for Claude Code's headersHelper.
rem Installed by bridge\scripts\install.ps1.
setlocal
if not exist "%~dp0token" exit /b 1
set /p token=<"%~dp0token"
echo {"Authorization":"Bearer %token%"}
'@
    [IO.File]::WriteAllText((Join-Path $support 'headers.cmd'), ($helperText -replace "`r?`n", "`r`n") + "`r`n")

    # e. Copies of the folder a packaged app made (an install run inside one before this installer
    #    knew better): they'd show that app's processes old files, an old token among them.
    $removed = @()
    foreach ($copy in @(Get-VirtualCopies $support)) {
        $gone = Remove-Tree $copy $null
        $removed += $copy
        if ($gone.Remaining.Count -gt 0) { Write-Output "Warning: couldn't delete all of $copy, an app package's private copy of the bridge's folder: a program in that package has its files open." }
    }

    # f. Last, the hook in DOTNET_STARTUP_HOOKS, once it's there for every program: checked from a
    #    process started outside any app package too, unless this is one.
    Add-HookEntry $dll -CheckOutside:(-not $Staged)

    Write-Output "Installed Service Studio MCP Bridge $version."
    Write-Output "  Hook:   $dll"
    Write-Output "  Config: $($listen.Config)"
    Write-Output "  Port:   $($listen.Port)"
    foreach ($copy in $removed) { Write-Output "  Deleted an app package's private copy of the bridge's folder: $copy" }
    if ($listen.Excluded) {
        Write-Output ""
        Write-Output "Warning: port $($listen.Port) is now in a range Windows reserves ($($listen.Excluded)), so the bridge can't listen on it. Run this again with -Port and another port, then register the bridge again with the new address."
    }
    $script:installedPort = $listen.Port
}

function Write-NextSteps([int]$ListenPort) {
    $url = "http://127.0.0.1:$ListenPort/mcp"
    $helperJson = ('"' + (Join-Path $support 'headers.cmd') + '"').Replace('\', '\\').Replace('"', '\"')
    $json = '{"type":"http","url":"' + $url + '","headersHelper":"' + $helperJson + '"}'
    $claude = Find-Claude
    $claudeConfig = if ($env:CLAUDE_CONFIG_DIR) { Join-Path $env:CLAUDE_CONFIG_DIR '.claude.json' } else { Join-Path $env:USERPROFILE '.claude.json' }
    $registered = $null
    if ($Register -and $claude) {
        # An earlier registration may have another address: replaced, not kept.
        Invoke-Native $claude 'mcp remove --scope user servicestudio-bridge' | Out-Null
        $registered = Invoke-Native $claude ('mcp add-json --scope user servicestudio-bridge ' + (ConvertTo-Argument $json))
    }

    Write-Output ""
    Write-Output "Next:"
    Write-Output "  1. Quit Service Studio and open it again from the Start menu, so it loads the hook."
    Write-Output "     (Programs started before this install, terminals included, don't have the hook yet.)"
    if ($registered -and $registered.Code -eq 0) {
        Write-Output "  2. Registered with Claude Code, at user scope ($claude). Start a new session to get its tools."
    }
    elseif ($claude) {
        if ($registered) { [Console]::Error.WriteLine("Registering with Claude Code failed ($claude, exit $($registered.Code)): $($registered.Output)") }
        Write-Output "  2. Register the bridge with Claude Code, once, in PowerShell (or run this again with -Register):"
        Write-Output "       $(Format-ClaudeCommand $claude) mcp add-json --scope user servicestudio-bridge --% $(ConvertTo-Argument $json)"
        Write-Output "     If it's registered already with another address, remove that first:"
        Write-Output "       $(Format-ClaudeCommand $claude) mcp remove --scope user servicestudio-bridge"
    }
    else {
        if ($Register) { [Console]::Error.WriteLine("Found no claude command to register with: not on PATH, and no Claude desktop app's.") }
        Write-Output "  2. Register the bridge with Claude Code, once. Found no claude command (not on PATH, and no"
        Write-Output "     Claude desktop app's): with Claude Code and the Claude app closed, add this entry to the"
        Write-Output "     top-level `"mcpServers`" object in $claudeConfig (add `"mcpServers`": {} if it has none):"
        Write-Output "       `"servicestudio-bridge`": $json"
    }
    if ($Register -and -not ($registered -and $registered.Code -eq 0)) { exit 1 }
}

# 0. Arguments.
if ($portGiven) {
    if ($Port -lt 1 -or $Port -gt 65535) { Fail 2 "-Port must be between 1 and 65535." }
    if ($Port -ge 41800 -and $Port -le 41860) { Fail 2 "Port $Port is in the range Service Studio's own MCP server may use (41820 and up): pick another." }
}

# The second half of a packaged run, in the process started outside the package.
if ($Staged) {
    if (Get-AppPackage -NoOutsideCheck) { Fail 1 "-Staged is for the installer's own use, outside any app package." }
    Install-Files (Join-Path $Staged 'bin') (Join-Path $Staged 'manifest.txt')
    [IO.File]::WriteAllText((Join-Path $Staged 'installed'), "$installedPort")
    exit 0
}

# Package identity doesn't settle it: a shell the Claude desktop app starts may have none, and
# Windows redirects its writes all the same. Get-AppPackage looks where a file it writes lands.
try { $package = Get-AppPackage }
catch { Fail 1 "Couldn't tell whether Windows keeps what this shell writes under %LOCALAPPDATA% from other programs ($($_.Exception.Message)). Nothing was changed." }
if (-not $package) { Resolve-Port | Out-Null }
$dotnet = Find-Dotnet
if (-not $dotnet) { Fail 1 "Building the hook needs the .NET SDK 10 (https://dot.net)." }

if ($package) {
    # 1. Inside an app package: build in a folder a process outside the package sees too, and
    #    install from one.
    Write-Output "Windows keeps what this shell writes under %LOCALAPPDATA% in an app package's private copy ($package), out of Service Studio's sight: building here, installing from a process outside the package."
    try { $shared = New-SharedFolder }
    catch { Fail 1 "Couldn't start a process outside the app package ($($_.Exception.Message)). Run this from a terminal outside the app instead (it needs the .NET SDK 10 there)." }
    if (-not $shared) { Fail 1 "Found no folder that both this app package's processes and the ones outside it see (tried %TEMP% and your user folder). Nothing was changed. Run this from a terminal outside the app instead (it needs the .NET SDK 10 there)." }
    try {
        Build-Bridge $dotnet (Join-Path $shared 'bin')
        Write-Manifest (Join-Path $shared 'bin') (Join-Path $shared 'manifest.txt')
        $scripts = Join-Path $shared 'scripts'
        New-Item -ItemType Directory -Path $scripts -Force | Out-Null
        Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'install.ps1'), (Join-Path $PSScriptRoot 'common.ps1') -Destination $scripts
        Hide-FromOutside $shared
        $arguments = @('-Staged', $shared)
        if ($portGiven) { $arguments += @('-Port', "$Port") }
        $run = Invoke-Outside $shared (Join-Path $scripts 'install.ps1') $arguments (Get-OutsideEnvironment)
        Write-Relayed $run
        if ($run.Code -ne 0) { exit $run.Code }
        $installedPort = [int]([IO.File]::ReadAllText((Join-Path $shared 'installed')).Trim())
    }
    finally {
        Remove-Item -LiteralPath $shared -Recurse -Force -ErrorAction SilentlyContinue
    }
}
else {
    # 1. Build into bin.new, then everything else here.
    New-Item -ItemType Directory -Path $support -Force | Out-Null
    $staging = Join-Path $support 'bin.new'
    if (Test-Path -LiteralPath $staging) { Remove-Item -LiteralPath $staging -Recurse -Force }
    Build-Bridge $dotnet $staging
    Install-Files $staging $null
}

Write-NextSteps $installedPort
