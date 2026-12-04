<#
.SYNOPSIS
    Removes Service Studio MCP Bridge for the current Windows user.

.DESCRIPTION
    Usage: powershell -NoProfile -ExecutionPolicy Bypass -File bridge\scripts\uninstall.ps1 [-KeepDownloads | -DeleteDownloads]

    Removes the hook's entry from your user DOTNET_STARTUP_HOOKS variable (other hooks stay; the
    variable goes when nothing else is left) and %LOCALAPPDATA%\ServiceStudioBridge (SSBRIDGE_HOME
    overrides it). It asks before deleting the modules downloadModule saved in its downloads folder.
    Files a running program still has loaded are moved to your temporary folder, since Windows
    won't delete them.

.PARAMETER KeepDownloads
    Keep the downloads folder without asking.

.PARAMETER DeleteDownloads
    Delete the downloads folder without asking.
#>
[CmdletBinding()]
param(
    [switch]$KeepDownloads,
    [switch]$DeleteDownloads
)

$ErrorActionPreference = 'Stop'

$support = if ($env:SSBRIDGE_HOME) { $env:SSBRIDGE_HOME } else { Join-Path $env:LOCALAPPDATA 'ServiceStudioBridge' }
$support = [IO.Path]::GetFullPath($support)
$dll = Join-Path (Join-Path $support 'bin') 'ServiceStudioBridge.Hook.dll'
$downloads = Join-Path $support 'downloads'

if ($KeepDownloads -and $DeleteDownloads) {
    [Console]::Error.WriteLine("Pass -KeepDownloads or -DeleteDownloads, not both.")
    exit 2
}

# The user-scope DOTNET_STARTUP_HOOKS; see install.ps1 for SSBRIDGE_TEST_HOOKS_FILE.
function Get-Hooks([string]$Scope) {
    if ($env:SSBRIDGE_TEST_HOOKS_FILE) {
        $file = if ($Scope -eq 'Machine') { "$env:SSBRIDGE_TEST_HOOKS_FILE.machine" } else { $env:SSBRIDGE_TEST_HOOKS_FILE }
        if (Test-Path -LiteralPath $file) { return [IO.File]::ReadAllText($file) }
        return $null
    }
    return [Environment]::GetEnvironmentVariable('DOTNET_STARTUP_HOOKS', $Scope)
}

# An empty value deletes the variable.
function Set-UserHooks([string]$Value) {
    if ($env:SSBRIDGE_TEST_HOOKS_FILE) {
        if ([string]::IsNullOrEmpty($Value)) { Remove-Item -LiteralPath $env:SSBRIDGE_TEST_HOOKS_FILE -Force -ErrorAction SilentlyContinue }
        else { [IO.File]::WriteAllText($env:SSBRIDGE_TEST_HOOKS_FILE, $Value) }
        return
    }
    if ([string]::IsNullOrEmpty($Value)) { $Value = $null }
    [Environment]::SetEnvironmentVariable('DOTNET_STARTUP_HOOKS', $Value, 'User')
}

function Split-Hooks([string]$Value) {
    if ([string]::IsNullOrEmpty($Value)) { return @() }
    return @($Value.Split(';') | Where-Object { $_.Trim() -ne '' })
}

function Test-SameFile([string]$A, [string]$B) {
    return [string]::Equals($A.Trim().Replace('/', '\'), $B.Replace('/', '\'), [StringComparison]::OrdinalIgnoreCase)
}

# 1. The hook's entry in DOTNET_STARTUP_HOOKS. install.ps1 copies the machine's hooks into a new
#    user variable (it would hide them otherwise): when only those are left, the variable goes too.
$userValue = Get-Hooks 'User'
if ($null -ne $userValue) {
    $rest = @(Split-Hooks $userValue | Where-Object { -not (Test-SameFile $_ $dll) })
    $machine = @(Split-Hooks (Get-Hooks 'Machine'))
    $newValue = $rest -join ';'
    if ($newValue -eq ($machine -join ';')) { $newValue = '' }
    if ($newValue -ne $userValue) { Set-UserHooks $newValue }
}

# 2. The downloads folder, after asking.
$keep = $false
if ((Test-Path -LiteralPath $downloads) -and (Get-ChildItem -LiteralPath $downloads -Force | Select-Object -First 1)) {
    if ($KeepDownloads) { $keep = $true }
    elseif (-not $DeleteDownloads) {
        $answer = ''
        try { $answer = Read-Host "Delete the modules downloaded to $downloads too? [y/N]" } catch { $answer = '' }
        $keep = $answer -notmatch '^\s*y'
    }
}

# 3. Everything else. Windows won't delete a file a running program has loaded (every .NET app
#    started since the install loads the hook), but it will move it: those go to the temporary folder.
$leftover = $null
if (Test-Path -LiteralPath $support) {
    foreach ($item in Get-ChildItem -LiteralPath $support -Force) {
        if ($keep -and $item.Name -eq 'downloads') { continue }
        Remove-Item -LiteralPath $item.FullName -Recurse -Force -ErrorAction SilentlyContinue
    }
    $held = @(Get-ChildItem -LiteralPath $support -Recurse -Force -File | Where-Object { -not ($keep -and $_.FullName.StartsWith($downloads + '\', [StringComparison]::OrdinalIgnoreCase)) })
    if ($held.Count -gt 0) {
        $leftover = Join-Path ([IO.Path]::GetTempPath()) ('ServiceStudioBridge-removed-' + (Get-Date).ToString('yyyyMMddHHmmss'))
        New-Item -ItemType Directory -Path $leftover -Force | Out-Null
        $i = 0
        foreach ($file in $held) {
            $i++
            try { Move-Item -LiteralPath $file.FullName -Destination (Join-Path $leftover "$i-$($file.Name)") } catch { }
        }
    }
    foreach ($item in Get-ChildItem -LiteralPath $support -Force) {
        if ($keep -and $item.Name -eq 'downloads') { continue }
        Remove-Item -LiteralPath $item.FullName -Recurse -Force -ErrorAction SilentlyContinue
    }
    if (-not $keep) { Remove-Item -LiteralPath $support -Recurse -Force -ErrorAction SilentlyContinue }
}

$claude = Get-Command claude -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
$claudeConfig = if ($env:CLAUDE_CONFIG_DIR) { Join-Path $env:CLAUDE_CONFIG_DIR '.claude.json' } else { Join-Path $env:USERPROFILE '.claude.json' }

Write-Output "Removed Service Studio MCP Bridge."
if ($keep) { Write-Output "Kept your downloaded modules in $downloads." }
$remaining = @()
if (Test-Path -LiteralPath $support) {
    $remaining = @(Get-ChildItem -LiteralPath $support -Recurse -Force -File | Where-Object { -not ($keep -and $_.FullName.StartsWith($downloads + '\', [StringComparison]::OrdinalIgnoreCase)) })
}
if ($remaining.Count -gt 0) {
    Write-Output "Couldn't remove these files, which a running program has open: close it (signing out and back in closes them all) and delete them."
    $remaining | ForEach-Object { Write-Output "  $($_.FullName)" }
}
elseif ($leftover) {
    Write-Output "Files a running program still had loaded were moved to $leftover; delete it once you've signed out and back in."
}
Write-Output "Quit and reopen Service Studio to unload it, and open new terminals: ones already open still name the hook, and .NET apps started from them fail to start until you do."
if ($claude) {
    Write-Output "Remove it from Claude Code:"
    Write-Output "  claude mcp remove --scope user servicestudio-bridge"
}
else {
    Write-Output "Remove it from Claude Code: with Claude Code and the Claude app closed, delete the `"servicestudio-bridge`" entry from `"mcpServers`" in $claudeConfig."
}
