<#
    Shared by install.ps1 and uninstall.ps1, which dot-source it: functions only.

    Apps from the Microsoft Store and other MSIX packages (the Claude desktop app is one) run in a
    package. Windows keeps the files such an app creates under %LOCALAPPDATA% in the package's
    private copy (%LOCALAPPDATA%\Packages\<family>\LocalCache\Local\...): the app sees them at the
    path it wrote, everything else sees nothing there. The shells and programs it starts get the
    same treatment, even ones with no package identity of their own (GetCurrentPackageFamilyName
    finds none in a shell Claude Code starts in the Claude desktop app, and its writes are
    redirected all the same): so the scripts judge by where a file they write lands, not by
    identity alone. Changes to the user's environment variables aren't redirected. So an install
    run from such a shell would set DOTNET_STARTUP_HOOKS for every program while the hook it names
    exists for the package only, and every .NET app started outside it, Service Studio included,
    would fail to start. Hence: the scripts build there (where the .NET SDK may be the only one
    there is), then do everything else from a process started outside the package.

    Test seams, which bridge\tests\install-roundtrip.ps1 sets (nothing else should):
      SSBRIDGE_TEST_HOOKS_FILE    a file standing in for the user DOTNET_STARTUP_HOOKS, and
                                  <file>.machine for the machine one: tests never change yours.
      SSBRIDGE_TEST_PACKAGE       a package family name: the scripts act as if they ran with that
                                  package identity (- for none, wherever they run).
      SSBRIDGE_TEST_REDIRECTED    with no package identity, the scripts act as if Windows still
                                  redirected their writes under %LOCALAPPDATA%: to that package
                                  family's private copy, or (*) somewhere processes outside don't
                                  see and that isn't a package's copy.
      SSBRIDGE_TEST_LOCALAPPDATA  stands in for %LOCALAPPDATA% where the scripts look for
                                  packages' private copies and for the Claude app's claude.exe.
      SSBRIDGE_TEST_STAGING       the folders (;-separated) a packaged install tries to build in.
      SSBRIDGE_TEST_VIRTUALIZED   -like patterns (;-separated): with SSBRIDGE_TEST_PACKAGE or
                                  SSBRIDGE_TEST_REDIRECTED, files the scripts write inside the
                                  package that match one move away, where processes outside don't
                                  see them, as Windows would keep them in the package's copy.
#>

function Fail([int]$Code, [string]$Message) {
    [Console]::Error.WriteLine($Message)
    exit $Code
}

function Split-List([string]$Value) {
    if ([string]::IsNullOrEmpty($Value)) { return @() }
    return @($Value.Split(';') | Where-Object { $_.Trim() -ne '' })
}

# The bridge's folder: SSBRIDGE_HOME, as for the bridge, or %LOCALAPPDATA%\ServiceStudioBridge.
function Get-BridgeHome {
    $folder = if ($env:SSBRIDGE_HOME) { $env:SSBRIDGE_HOME } else { Join-Path $env:LOCALAPPDATA 'ServiceStudioBridge' }
    return [IO.Path]::GetFullPath($folder).TrimEnd('\')
}

function Get-LocalAppData {
    $folder = if ($env:SSBRIDGE_TEST_LOCALAPPDATA) { $env:SSBRIDGE_TEST_LOCALAPPDATA } else { $env:LOCALAPPDATA }
    return [IO.Path]::GetFullPath($folder).TrimEnd('\')
}

# --- DOTNET_STARTUP_HOOKS ---------------------------------------------------------------------

function Get-Hooks([string]$Scope) {
    if ($env:SSBRIDGE_TEST_HOOKS_FILE) {
        $file = if ($Scope -eq 'Machine') { "$env:SSBRIDGE_TEST_HOOKS_FILE.machine" } else { $env:SSBRIDGE_TEST_HOOKS_FILE }
        if (Test-Path -LiteralPath $file) { return [IO.File]::ReadAllText($file) }
        return $null
    }
    return [Environment]::GetEnvironmentVariable('DOTNET_STARTUP_HOOKS', $Scope)
}

# The user variable; an empty value deletes it. Writes the registry and tells running programs
# (Explorer, so the Start menu) that it changed.
function Set-UserHooks([string]$Value) {
    if ($env:SSBRIDGE_TEST_HOOKS_FILE) {
        if ([string]::IsNullOrEmpty($Value)) {
            if (Test-Path -LiteralPath $env:SSBRIDGE_TEST_HOOKS_FILE) { Remove-Item -LiteralPath $env:SSBRIDGE_TEST_HOOKS_FILE }
        }
        else { [IO.File]::WriteAllText($env:SSBRIDGE_TEST_HOOKS_FILE, $Value) }
        return
    }
    if ([string]::IsNullOrEmpty($Value)) { $Value = $null }
    [Environment]::SetEnvironmentVariable('DOTNET_STARTUP_HOOKS', $Value, 'User')
}

function Split-Hooks([string]$Value) { return Split-List $Value }

function Test-SameFile([string]$A, [string]$B) {
    return [string]::Equals($A.Trim().Replace('/', '\'), $B.Replace('/', '\'), [StringComparison]::OrdinalIgnoreCase)
}

function Test-NamesHook([string]$Value, [string]$Dll) {
    return @(Split-Hooks $Value | Where-Object { Test-SameFile $_ $Dll }).Count -gt 0
}

# Puts $Dll in the user DOTNET_STARTUP_HOOKS, after any hook already there. A user variable hides
# the machine one of the same name, so a new one also carries the machine's hooks. A .NET app whose
# startup hook is missing doesn't start, so this never names a file that isn't there: it checks
# first, and otherwise leaves the variable as it was and stops. It checks in this process, and,
# with -CheckOutside, from a process started outside any app package too: this one's view may be
# a package's (a process started outside one needs no second check).
function Add-HookEntry([string]$Dll, [switch]$CheckOutside) {
    $userValue = Get-Hooks 'User'
    $missing = -not (Test-Path -LiteralPath $Dll -PathType Leaf)
    $where = ''
    if (-not $missing -and $CheckOutside) {
        try { $seen = Test-OutsideSees @($Dll) }
        catch { Fail 1 "Couldn't check from a process outside this one that the hook is at $Dll ($($_.Exception.Message)), so DOTNET_STARTUP_HOOKS was left as it was." }
        if ($null -eq $seen) { Fail 1 "Couldn't check from a process outside this one that the hook is at $Dll (no folder both see), so DOTNET_STARTUP_HOOKS was left as it was." }
        if (-not $seen[0]) {
            $missing = $true
            $where = ' for programs outside this shell (Windows keeps what it writes there in an app package''s private copy)'
        }
    }
    if ($missing) {
        $message = "The hook isn't at $Dll$where, so DOTNET_STARTUP_HOOKS was left as it was."
        if (Test-NamesHook $userValue $Dll) {
            $message += " It names that file already, and .NET apps (Service Studio among them) won't start while it does: run uninstall.ps1 to take it out, or delete the variable (see bridge\README.md, Troubleshooting on Windows)."
        }
        Fail 1 $message
    }
    $entries = @(Split-Hooks $userValue)
    if ($entries.Count -eq 0) { $entries = @(Split-Hooks (Get-Hooks 'Machine')) }
    $kept = New-Object System.Collections.Generic.List[string]
    $ours = $false
    foreach ($entry in $entries) {
        if (Test-SameFile $entry $Dll) {
            if ($ours) { continue }
            $ours = $true
        }
        $kept.Add($entry)
    }
    if (-not $ours) { $kept.Add($Dll) }
    $newValue = $kept -join ';'
    if ($newValue -ne $userValue) { Set-UserHooks $newValue }
    if (-not (Test-NamesHook (Get-Hooks 'User') $Dll)) { Fail 1 "Setting DOTNET_STARTUP_HOOKS didn't take: it doesn't name $Dll." }
}

# Takes $Dll out of the user DOTNET_STARTUP_HOOKS. A new user variable carried the machine's hooks
# (see Add-HookEntry): when only those are left, the variable goes. Throws if it can't.
function Remove-HookEntry([string]$Dll) {
    $userValue = Get-Hooks 'User'
    if ($null -eq $userValue) { return }
    $newValue = @(Split-Hooks $userValue | Where-Object { -not (Test-SameFile $_ $Dll) }) -join ';'
    if ($newValue -eq (@(Split-Hooks (Get-Hooks 'Machine')) -join ';')) { $newValue = '' }
    if ($newValue -ne $userValue) { Set-UserHooks $newValue }
    if (Test-NamesHook (Get-Hooks 'User') $Dll) { throw "DOTNET_STARTUP_HOOKS still names $Dll." }
}

# --- App packages ------------------------------------------------------------------------------

# The family name of the app package this process has the identity of (Claude_pzs8sxrjxfjjc, say),
# or $null. Not enough on its own: see Get-AppPackage.
function Get-PackageFamily {
    if ($env:SSBRIDGE_TEST_PACKAGE -eq '-') { return $null }
    if ($env:SSBRIDGE_TEST_PACKAGE) { return $env:SSBRIDGE_TEST_PACKAGE }
    if (-not ('SSBridge.AppModel' -as [type])) {
        Add-Type -Namespace SSBridge -Name AppModel -MemberDefinition '[DllImport("kernel32.dll", CharSet = CharSet.Unicode)] public static extern int GetCurrentPackageFamilyName(ref uint length, System.Text.StringBuilder name);'
    }
    $length = [uint32]0
    $code = [SSBridge.AppModel]::GetCurrentPackageFamilyName([ref]$length, $null)
    if ($code -eq 15700) { return $null }   # APPMODEL_ERROR_NO_PACKAGE
    $name = New-Object System.Text.StringBuilder ([int]$length)
    $code = [SSBridge.AppModel]::GetCurrentPackageFamilyName([ref]$length, $name)
    if ($code -ne 0) { throw "GetCurrentPackageFamilyName failed with error $code." }
    return $name.ToString()
}

# Whether Windows keeps what this process writes under %LOCALAPPDATA% from processes outside it:
# the package family whose private copy gets it ('an unidentified app package' when it lands
# elsewhere), or $null when it doesn't. By package identity first; without one, by writing a file
# there and looking where it lands: in a package's private copy, or not where a process started
# outside sees it. -NoOutsideCheck skips that last look (for a process started outside already).
# Throws when it can't tell.
function Get-AppPackage([switch]$NoOutsideCheck) {
    $family = Get-PackageFamily
    if ($family) { return $family }
    $local = Get-LocalAppData
    $name = 'ssbridge-probe-' + [guid]::NewGuid().ToString('N').Substring(0, 12)
    $probe = Join-Path $local $name
    $written = $probe
    if ($env:SSBRIDGE_TEST_REDIRECTED) {
        $written = if ($env:SSBRIDGE_TEST_REDIRECTED -eq '*') { Join-Path $local ".redirected\$name" } else { Join-Path $local "Packages\$env:SSBRIDGE_TEST_REDIRECTED\LocalCache\Local\$name" }
        New-Item -ItemType Directory -Path (Split-Path -Parent $written) -Force | Out-Null
    }
    $packages = Join-Path $local 'Packages'
    $copies = @()
    try {
        [IO.File]::WriteAllText($written, $name)
        if (Test-Path -LiteralPath $packages) {
            $copies = @(Get-ChildItem -LiteralPath $packages -Directory -Force -ErrorAction SilentlyContinue |
                Where-Object { Test-Path -LiteralPath (Join-Path $_.FullName "LocalCache\Local\$name") })
        }
        if ($copies.Count -gt 0) { return $copies[0].Name }
        if ($NoOutsideCheck) { return $null }
        $seen = Test-OutsideSees @($probe)
        if ($null -eq $seen) { throw "a process outside this one sees none of the folders it was given" }
        if (-not $seen[0]) { return 'an unidentified app package' }
        return $null
    }
    finally {
        Remove-Item -LiteralPath $written -Force -ErrorAction SilentlyContinue
        foreach ($copy in $copies) { Remove-Item -LiteralPath (Join-Path $copy.FullName "LocalCache\Local\$name") -Force -ErrorAction SilentlyContinue }
    }
}

# The private copies packaged apps have of $Path: the files they created there, which only they see.
function Get-VirtualCopies([string]$Path) {
    $local = Get-LocalAppData
    if (-not $Path.StartsWith($local + '\', [StringComparison]::OrdinalIgnoreCase)) { return @() }
    $relative = $Path.Substring($local.Length + 1)
    $packages = Join-Path $local 'Packages'
    if (-not (Test-Path -LiteralPath $packages)) { return @() }
    return @(Get-ChildItem -LiteralPath $packages -Directory -Force -ErrorAction SilentlyContinue |
        ForEach-Object { Join-Path (Join-Path $_.FullName 'LocalCache\Local') $relative } |
        Where-Object { Test-Path -LiteralPath $_ })
}

# Test seam (SSBRIDGE_TEST_VIRTUALIZED): moves the files under $Folder that match a pattern away,
# where the outside doesn't see them, as Windows keeps them in the simulated package's copy.
function Hide-FromOutside([string]$Folder) {
    $simulated = ($env:SSBRIDGE_TEST_PACKAGE -and $env:SSBRIDGE_TEST_PACKAGE -ne '-') -or $env:SSBRIDGE_TEST_REDIRECTED
    if (-not $simulated -or -not $env:SSBRIDGE_TEST_VIRTUALIZED) { return }
    $patterns = Split-List $env:SSBRIDGE_TEST_VIRTUALIZED
    $store = Join-Path (Get-LocalAppData) '.hidden-from-outside'
    foreach ($file in @(Get-ChildItem -LiteralPath $Folder -Recurse -Force -File)) {
        if (@($patterns | Where-Object { $file.FullName -like $_ }).Count -eq 0) { continue }
        New-Item -ItemType Directory -Path $store -Force | Out-Null
        Move-Item -LiteralPath $file.FullName -Destination (Join-Path $store ([guid]::NewGuid().ToString('N') + '-' + $file.Name))
    }
}

# --- Processes outside the package ---------------------------------------------------------------

function Quote-Literal([string]$Text) { return "'" + $Text.Replace("'", "''") + "'" }

# Windows PowerShell 5.1: a .NET Framework program, which DOTNET_STARTUP_HOOKS doesn't reach, so it
# starts whatever the variable names.
function Get-WindowsPowerShell { return Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe' }

# Starts PowerShell code in a process outside any app package: Win32_Process.Create has WMI's
# service create it, so it inherits neither this process's package nor its environment (it gets
# the user's, as a new terminal would). It runs in the caller's session. Returns its id.
function Start-Outside([string]$Code) {
    $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($Code))
    $commandLine = '"' + (Get-WindowsPowerShell) + '" -NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand ' + $encoded
    $result = Invoke-CimMethod -ClassName Win32_Process -MethodName Create -Arguments @{ CommandLine = $commandLine; CurrentDirectory = $env:USERPROFILE }
    if ($result.ReturnValue -ne 0) { throw "Win32_Process.Create returned $($result.ReturnValue)." }
    return [int]$result.ProcessId
}

# Waits for process $Id to end, or for $Done to appear. False on timeout.
function Wait-Outside([int]$Id, [string]$Done, [int]$Seconds) {
    $deadline = (Get-Date).AddSeconds($Seconds)
    while ((Get-Date) -lt $deadline) {
        if ($Done -and (Test-Path -LiteralPath $Done)) { return $true }
        if (-not (Get-Process -Id $Id -ErrorAction SilentlyContinue)) { return $true }
        Start-Sleep -Milliseconds 200
    }
    return $false
}

# Asks a process started outside any app package which of $Paths it sees, through a new folder
# both this process and it see: one in %TEMP%, or else in the user's profile. Checked, not
# assumed: a file written here in each candidate folder, the process outside answers in the ones
# it sees. Returns the folder ($null if none) and, per path, whether it sees it ($null if no folder).
function Invoke-OutsideProbe([string[]]$Paths) {
    $result = [pscustomobject]@{ Shared = $null; Seen = $null }
    $roots = if ($env:SSBRIDGE_TEST_STAGING) { Split-List $env:SSBRIDGE_TEST_STAGING } else { @([IO.Path]::GetTempPath(), $env:USERPROFILE) }
    $name = 'ssbridge-' + [guid]::NewGuid().ToString('N').Substring(0, 12)
    $candidates = @()
    foreach ($root in $roots) {
        $folder = Join-Path $root $name
        try {
            New-Item -ItemType Directory -Path $folder -Force | Out-Null
            [IO.File]::WriteAllText((Join-Path $folder 'probe'), $name)
            Hide-FromOutside $folder
            $candidates += $folder
        }
        catch { }
    }
    if ($candidates.Count -eq 0) { return $result }
    $tests = @($Paths | ForEach-Object { "`$(try { if (Test-Path -LiteralPath $(Quote-Literal $_)) { '1' } else { '0' } } catch { '0' })" }) -join ', '
    $code = @("`$answers = [string[]]@($tests)") + @($candidates | ForEach-Object {
        $probe = Quote-Literal (Join-Path $_ 'probe')
        "if ((Test-Path -LiteralPath $probe) -and [IO.File]::ReadAllText($probe) -eq $(Quote-Literal $name)) { [IO.File]::WriteAllLines($(Quote-Literal (Join-Path $_ 'seen')), `$answers) }"
    }) -join "`n"
    $finished = Wait-Outside (Start-Outside $code) $null 120
    foreach ($folder in $candidates) {
        $seen = Join-Path $folder 'seen'
        if ($finished -and -not $result.Shared -and (Test-Path -LiteralPath $seen)) {
            $result.Shared = $folder
            $result.Seen = @([IO.File]::ReadAllLines($seen) | ForEach-Object { $_ -eq '1' })
            Remove-Item -LiteralPath (Join-Path $folder 'probe'), $seen -Force
        }
        else { Remove-Item -LiteralPath $folder -Recurse -Force -ErrorAction SilentlyContinue }
    }
    return $result
}

# A new folder that this process and processes outside its package both see, for a packaged run
# to hand files over in (see Invoke-OutsideProbe). $null if none.
function New-SharedFolder { return (Invoke-OutsideProbe @()).Shared }

# Whether a process started outside any app package sees each of $Paths ($null if it can't be asked).
function Test-OutsideSees([string[]]$Paths) {
    $probe = Invoke-OutsideProbe $Paths
    if ($probe.Shared) { Remove-Item -LiteralPath $probe.Shared -Recurse -Force -ErrorAction SilentlyContinue }
    if ($null -eq $probe.Seen) { return $null }
    return , [bool[]]$probe.Seen
}

# Runs $Script with Windows PowerShell in a process outside the package, with $Environment (it
# doesn't inherit this process's), and waits for it. $Folder, which both sides see, takes what it
# prints. Returns its exit code and output lines ("O text" for output, "E text" for errors).
function Invoke-Outside([string]$Folder, [string]$Script, [string[]]$Arguments, [hashtable]$Environment) {
    $log = Join-Path $Folder 'outside.log'
    $exit = Join-Path $Folder 'outside.exit'
    $code = New-Object System.Collections.Generic.List[string]
    $code.Add('$ErrorActionPreference = ''Continue''')
    foreach ($name in $Environment.Keys) { $code.Add("`$env:$name = $(Quote-Literal $Environment[$name])") }
    $code.Add('try { [Console]::OutputEncoding = New-Object Text.UTF8Encoding $false } catch { }')
    $quoted = @($Arguments | ForEach-Object { Quote-Literal $_ }) -join ' '
    $code.Add("`$printed = & $(Quote-Literal (Get-WindowsPowerShell)) -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $(Quote-Literal $Script) $quoted 2>&1 | ForEach-Object { if (`$_ -is [Management.Automation.ErrorRecord]) { 'E ' + `$_ } else { 'O ' + `$_ } }")
    $code.Add('$status = $LASTEXITCODE')
    $code.Add("[IO.File]::WriteAllLines($(Quote-Literal $log), [string[]]@(`$printed), (New-Object Text.UTF8Encoding `$false))")
    $code.Add("[IO.File]::WriteAllText($(Quote-Literal "$exit.tmp"), [string]`$status)")
    $code.Add("[IO.File]::Move($(Quote-Literal "$exit.tmp"), $(Quote-Literal $exit))")
    $finished = Wait-Outside (Start-Outside ($code -join "`n")) $exit 600
    $lines = @()
    if (Test-Path -LiteralPath $log) { $lines = @([IO.File]::ReadAllLines($log)) }
    if ($finished -and (Test-Path -LiteralPath $exit)) {
        return [pscustomobject]@{ Code = [int]([IO.File]::ReadAllText($exit).Trim()); Lines = $lines }
    }
    $why = if ($finished) { 'ended without a result' } else { "didn't finish in 10 minutes" }
    return [pscustomobject]@{ Code = 1; Lines = $lines + @("E The process outside the app package $why.") }
}

# Prints what Invoke-Outside returned: output to output, errors to the error stream.
function Write-Relayed($Run) {
    foreach ($line in $Run.Lines) {
        $text = if ($line.Length -gt 2) { $line.Substring(2) } else { '' }
        if ($line.StartsWith('E ')) { [Console]::Error.WriteLine($text) } else { Write-Output $text }
    }
}

# The variables the outside process needs from this one.
function Get-OutsideEnvironment {
    $environment = @{ SSBRIDGE_HOME = (Get-BridgeHome) }
    foreach ($name in 'SSBRIDGE_TEST_HOOKS_FILE', 'SSBRIDGE_TEST_LOCALAPPDATA') {
        $value = [Environment]::GetEnvironmentVariable($name)
        if ($value) { $environment[$name] = $value }
    }
    return $environment
}

# --- Files ------------------------------------------------------------------------------------------

# Deletes $Folder, but its child $Keep when given. Windows won't delete a file a running program has
# loaded (every .NET app started since the install loads the hook), but it will move it: those go
# to the temporary folder. Returns the files left and where the moved ones went.
function Remove-Tree([string]$Folder, [string]$Keep) {
    $result = [pscustomobject]@{ Remaining = @(); MovedTo = $null }
    if (-not (Test-Path -LiteralPath $Folder)) { return $result }
    $kept = if ($Keep) { Join-Path $Folder $Keep } else { $null }
    $isKept = { param($Path) $kept -and ($Path -eq $kept -or $Path.StartsWith($kept + '\', [StringComparison]::OrdinalIgnoreCase)) }
    $clear = {
        foreach ($item in @(Get-ChildItem -LiteralPath $Folder -Force)) {
            if (-not (& $isKept $item.FullName)) { Remove-Item -LiteralPath $item.FullName -Recurse -Force -ErrorAction SilentlyContinue }
        }
    }
    $held = { @(if (Test-Path -LiteralPath $Folder) { Get-ChildItem -LiteralPath $Folder -Recurse -Force -File | Where-Object { -not (& $isKept $_.FullName) } }) }
    & $clear
    $files = @(& $held)
    if ($files.Count -gt 0) {
        $result.MovedTo = Join-Path ([IO.Path]::GetTempPath()) ('ServiceStudioBridge-removed-' + (Get-Date).ToString('yyyyMMddHHmmss') + '-' + [guid]::NewGuid().ToString('N').Substring(0, 4))
        New-Item -ItemType Directory -Path $result.MovedTo -Force | Out-Null
        $i = 0
        foreach ($file in $files) {
            $i++
            try { Move-Item -LiteralPath $file.FullName -Destination (Join-Path $result.MovedTo "$i-$($file.Name)") } catch { }
        }
        & $clear
    }
    if (-not $kept -or -not (Test-Path -LiteralPath $kept)) { Remove-Item -LiteralPath $Folder -Recurse -Force -ErrorAction SilentlyContinue }
    $result.Remaining = @(& $held)
    return $result
}

# --- Claude Code -----------------------------------------------------------------------------------

# The claude CLI: on PATH, or else the one the Claude desktop app keeps, the newest version of
# %LOCALAPPDATA%\Claude-Data\claude_<id>\claude-code\<version>\<build>\claude.exe (there, or in a
# package's private copy of that folder). $null if none.
function Find-Claude {
    # claude.exe first: an npm install also has a claude.ps1, which PowerShell would run instead.
    foreach ($name in 'claude.exe', 'claude') {
        $command = Get-Command $name -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($command) { return $command.Path }
    }
    $local = Get-LocalAppData
    $roots = @(Join-Path $local 'Claude-Data')
    $packages = Join-Path $local 'Packages'
    if (Test-Path -LiteralPath $packages) {
        $roots += @(Get-ChildItem -LiteralPath $packages -Directory -Force -ErrorAction SilentlyContinue | ForEach-Object { Join-Path $_.FullName 'LocalCache\Local\Claude-Data' })
    }
    $found = @()
    foreach ($root in $roots) {
        if (-not (Test-Path -LiteralPath $root)) { continue }
        foreach ($app in @(Get-ChildItem -LiteralPath $root -Directory -Filter 'claude_*' -Force -ErrorAction SilentlyContinue)) {
            $versions = Join-Path $app.FullName 'claude-code'
            if (-not (Test-Path -LiteralPath $versions)) { continue }
            foreach ($folder in @(Get-ChildItem -LiteralPath $versions -Directory -Force -ErrorAction SilentlyContinue)) {
                $version = $null
                if (-not [version]::TryParse(($folder.Name -replace '[-+].*$', ''), [ref]$version)) { continue }
                foreach ($build in @(Get-ChildItem -LiteralPath $folder.FullName -Directory -Force -ErrorAction SilentlyContinue)) {
                    $exe = Join-Path $build.FullName 'claude.exe'
                    if (Test-Path -LiteralPath $exe -PathType Leaf) {
                        $found += [pscustomobject]@{ Version = $version; Time = (Get-Item -LiteralPath $exe).LastWriteTimeUtc; Path = $exe }
                    }
                }
            }
        }
    }
    $best = $found | Sort-Object Version, Time -Descending | Select-Object -First 1
    if ($best) { return $best.Path }
    return $null
}

# One argument on a Windows command line, quoted by the rules programs read it with
# (CommandLineToArgvW): backslashes double before a quote, and quotes are escaped.
function ConvertTo-Argument([string]$Text) {
    $escaped = [regex]::Replace($Text, '(\\*)"', [System.Text.RegularExpressions.MatchEvaluator] { param($m) $m.Groups[1].Value + $m.Groups[1].Value + '\"' })
    $escaped = [regex]::Replace($escaped, '(\\+)$', [System.Text.RegularExpressions.MatchEvaluator] { param($m) $m.Groups[1].Value + $m.Groups[1].Value })
    return '"' + $escaped + '"'
}

# Runs a program with a raw command line; returns its exit code and output.
function Invoke-Native([string]$File, [string]$Arguments) {
    $info = New-Object System.Diagnostics.ProcessStartInfo
    $info.FileName = $File
    $info.Arguments = $Arguments
    $info.UseShellExecute = $false
    $info.RedirectStandardOutput = $true
    $info.RedirectStandardError = $true
    $info.CreateNoWindow = $true
    $process = [Diagnostics.Process]::Start($info)
    $errors = $process.StandardError.ReadToEndAsync()
    $output = $process.StandardOutput.ReadToEnd()
    $process.WaitForExit()
    return [pscustomobject]@{ Code = $process.ExitCode; Output = ($output + $errors.Result).Trim() }
}

# How to run claude in PowerShell: & 'path'.
function Format-ClaudeCommand([string]$Claude) { return '& ' + (Quote-Literal $Claude) }
