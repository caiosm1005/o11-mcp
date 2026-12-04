<#
.SYNOPSIS
    Removes Service Studio MCP Bridge for the current Windows user.

.DESCRIPTION
    Usage: powershell -NoProfile -ExecutionPolicy Bypass -File bridge\scripts\uninstall.ps1 [-KeepDownloads | -DeleteDownloads]

    First takes the hook's entry out of your user DOTNET_STARTUP_HOOKS variable (other hooks stay;
    the variable goes when nothing else is left), so that it never names a file that's gone; then
    deletes %LOCALAPPDATA%\ServiceStudioBridge (SSBRIDGE_HOME overrides it) and any copy of it an
    app package kept. It asks before deleting the modules downloadModule saved in its downloads
    folder. Files a running program still has loaded are moved to your temporary folder, since
    Windows won't delete them.

    Run from inside an app package (a shell the Claude desktop app started, say), it does all that
    from a process it starts outside the package: inside, Windows would delete only the package's
    view of the files.

.PARAMETER KeepDownloads
    Keep the downloads folder without asking.

.PARAMETER DeleteDownloads
    Delete the downloads folder without asking.

.PARAMETER Outside
    For the uninstaller's own use: the process a packaged run starts outside the package.
#>
[CmdletBinding()]
param(
    [switch]$KeepDownloads,
    [switch]$DeleteDownloads,
    [switch]$Outside
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
. (Join-Path $PSScriptRoot 'common.ps1')

$support = Get-BridgeHome
$dll = Join-Path (Join-Path $support 'bin') 'ServiceStudioBridge.Hook.dll'
$downloads = Join-Path $support 'downloads'

if ($KeepDownloads -and $DeleteDownloads) { Fail 2 "Pass -KeepDownloads or -DeleteDownloads, not both." }

function Write-Notes {
    Write-Output "Quit and reopen Service Studio to unload it, and open new terminals: ones already open still name the hook, and .NET apps started from them fail to start until you do."
    $claude = Find-Claude
    if ($claude) {
        Write-Output "Remove it from Claude Code, in PowerShell:"
        Write-Output "  $(Format-ClaudeCommand $claude) mcp remove --scope user servicestudio-bridge"
    }
    else {
        $claudeConfig = if ($env:CLAUDE_CONFIG_DIR) { Join-Path $env:CLAUDE_CONFIG_DIR '.claude.json' } else { Join-Path $env:USERPROFILE '.claude.json' }
        Write-Output "Remove it from Claude Code: with Claude Code and the Claude app closed, delete the `"servicestudio-bridge`" entry from `"mcpServers`" in $claudeConfig."
    }
}

# The downloads folder: kept or deleted as asked, else after asking (kept when nobody can answer).
$keep = $false
if ($KeepDownloads) { $keep = $true }
elseif (-not $DeleteDownloads -and (Test-Path -LiteralPath $downloads) -and (Get-ChildItem -LiteralPath $downloads -Force | Select-Object -First 1)) {
    $answer = ''
    try { $answer = Read-Host "Delete the modules downloaded to $downloads too? [y/N]" } catch { $answer = '' }
    $keep = $answer -notmatch '^\s*y'
}

if ($Outside) {
    if (Get-AppPackage -NoOutsideCheck) { Fail 1 "-Outside is for the uninstaller's own use, outside any app package." }
}
else {
    # Package identity doesn't settle it: see install.ps1.
    try { $package = Get-AppPackage }
    catch { Fail 1 "Couldn't tell whether Windows keeps what this shell writes under %LOCALAPPDATA% from other programs ($($_.Exception.Message)). Nothing was changed." }
    if ($package) {
        Write-Output "Windows keeps what this shell writes under %LOCALAPPDATA% in an app package's private copy ($package), and would delete only that copy's files: uninstalling from a process outside the package."
        try { $shared = New-SharedFolder }
        catch { Fail 1 "Couldn't start a process outside the app package ($($_.Exception.Message)). Nothing was changed. Run this from a terminal outside the app instead." }
        if (-not $shared) { Fail 1 "Found no folder that both this app package's processes and the ones outside it see (tried %TEMP% and your user folder). Nothing was changed. Run this from a terminal outside the app instead." }
        try {
            $scripts = Join-Path $shared 'scripts'
            New-Item -ItemType Directory -Path $scripts -Force | Out-Null
            Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'uninstall.ps1'), (Join-Path $PSScriptRoot 'common.ps1') -Destination $scripts
            Hide-FromOutside $shared
            $choice = if ($keep) { '-KeepDownloads' } else { '-DeleteDownloads' }
            $run = Invoke-Outside $shared (Join-Path $scripts 'uninstall.ps1') @('-Outside', $choice) (Get-OutsideEnvironment)
            Write-Relayed $run
            if ($run.Code -ne 0) { exit $run.Code }
        }
        finally {
            Remove-Item -LiteralPath $shared -Recurse -Force -ErrorAction SilentlyContinue
        }
        Write-Notes
        exit 0
    }
}

# 1. The hook's entry in DOTNET_STARTUP_HOOKS, before any file goes: the variable must never name a
#    hook that isn't there, or .NET apps (Service Studio among them) stop starting.
try { Remove-HookEntry $dll }
catch { Fail 1 "Couldn't take the hook out of DOTNET_STARTUP_HOOKS ($($_.Exception.Message)). Nothing was removed." }

# 2. The bridge's folder, and the copies of it app packages kept.
$removed = Remove-Tree $support $(if ($keep) { 'downloads' } else { $null })
$remaining = @($removed.Remaining)
$movedTo = @($removed.MovedTo | Where-Object { $_ })
$copies = @(Get-VirtualCopies $support)
foreach ($copy in $copies) {
    $gone = Remove-Tree $copy $null
    $remaining += @($gone.Remaining)
    $movedTo += @($gone.MovedTo | Where-Object { $_ })
}

Write-Output "Removed Service Studio MCP Bridge."
foreach ($copy in $copies) { Write-Output "Deleted an app package's private copy of the bridge's folder: $copy" }
if ($keep -and (Test-Path -LiteralPath $downloads)) { Write-Output "Kept your downloaded modules in $downloads." }
if ($remaining.Count -gt 0) {
    Write-Output "Couldn't remove these files, which a running program has open: close it (signing out and back in closes them all) and delete them."
    $remaining | ForEach-Object { Write-Output "  $($_.FullName)" }
}
foreach ($folder in $movedTo) {
    Write-Output "Files a running program still had loaded were moved to $folder; delete it once you've signed out and back in."
}
if (-not $Outside) { Write-Notes }
