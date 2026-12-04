# Service Studio MCP Bridge

> Part of this fork of `outsystems11-mcp`. What the bridge is for, and the rule that it gives way
> to Service Studio's own MCP server, are in
> [`servicestudio-mcp-oml/BRIDGE.md`](../servicestudio-mcp-oml/BRIDGE.md). Commands below run from
> the repository root.

MCP access to the OutSystems 11 environment that Service Studio is signed in to, so
a coding agent can list applications and modules, read version histories, consumers and public
elements, download any module version, open modules and add dependencies to an open one, all without a database connection or a person
clicking through Service Studio.

It's a .NET startup hook. Service Studio loads it at start through `DOTNET_STARTUP_HOOKS`, and
it serves MCP on `http://127.0.0.1:48720/mcp`. The hook itself is a small .NET Standard loader
(`ServiceStudioBridge.Hook.dll`) that any .NET app can load. It loads the bridge
(`ServiceStudioBridge.dll`, .NET 10) only inside Service Studio. That's far from Service Studio's own MCP server
(41820 and the ports after it) and below the ephemeral ports macOS and Windows hand out (49152 and up). Every call goes through
Service Studio's own server connection: its login, its services, the same ones its
*Open from environment* and *Manage Dependencies* dialogs use. The bridge never sees a password
or a session secret.

## Tools

| Tool | What it returns |
| --- | --- |
| `status` | Bridge and Service Studio versions, each window's module, environment (host and name) and user |
| `listApplications` | Applications and their modules |
| `listModules` | Modules: kind, application, current version, last upload |
| `getModuleVersions` | A module's full version history: number, uploader, time, comment, which one is published |
| `getConsumers` | Modules that reference a module, by name, each with its application |
| `getElementConsumers` | Modules that reference one public element (an action, entity, structure…), as *Find Usages in all Modules* lists them before searching each; on request, each one's usage count, also of a static record, attribute or entity action |
| `searchPublicElements` | Public elements, as *Manage Dependencies* searches them |
| `getApplicationDependencies` | An application's dependencies on other applications |
| `listReferenceable` | The producers a module can reference, with signature hashes |
| `downloadModule` | A module's OML file, published, latest or any version number, and its path |
| `openModule` | Opens a module in a new Service Studio tab, as *Open from environment* does (no file written) |
| `closeModule` | Closes a module's tab in Service Studio, as the tab's *Close* does, asking nobody; refuses unsaved changes unless `force` (*Don't Save*) |
| `closeDialog` | Closes the dialogs that block a module's tab, as their close button does: only Service Studio messages whose close answer commits nothing, bringing the tab forward first when Service Studio holds one until it's in front |
| `compareModule` | Compares an open module with a server version three ways, as Compare and Merge does with no window: what differs, where, conflicts |
| `mergeModule` | Merges a server version into an open module three ways (automatic resolution, per-element sides), as one undoable step, unsaved |
| `addDependency` | Adds a dependency on another module's public element to a module open in Service Studio (unsaved) |
| `layoutFlows` | Lays out a module's logic flows on Service Studio's grid, notes wrapped and placed (one unsaved, undoable step) |
| `uploadModules` | Uploads open modules to the environment as new versions without publishing them, as Service Studio's *Upload* does |
| `createApplication` | Creates an empty application on the server (name, kind, description, colour, icon) |
| `updateApplication` | Changes an application's name, description, colour or icon, or converts it to Service |
| `createModule` | Creates a module in an application, as *Create Module* does, open and unsaved |
| `cloneModule` | Clones a module, open or published, as *Module › Clone* does, under a new name, open and unsaved |
| `moveModule` | Moves a module into another application on the server, as the application page's *Move* does |
| `convertModule` | Converts an open module to Service or a Library, as *Module › Convert* does, unsaved |
| `setReferenceTenantIdentifier` | Sets *Show Tenant Identifier* on an open module's reference to a multi-tenant entity (unsaved) |
| `getWarnings` | An open module's TrueChange warnings, each saying whether the developer hid it |
| `hideWarning` | Hides a warning in an open module, or shows it again, as *Hide Warning* in the TrueChange tab does (unsaved) |

Every result says which environment it came from: host, display name and user.

Pick versions from `getModuleVersions`, then pass the number to `downloadModule`. For example,
"Ana's last upload after the published version" is the highest version above the published one
whose uploader is Ana.

## Which environment

Whichever one Service Studio is signed in to. Nothing in the bridge or its configuration names
an environment: sign in to another one in Service Studio and the next call reads that one. If
Service Studio is signed in to several at once, the tools ask for a `host` instead of guessing.

## Safety

- **Never saves or publishes a module.** `openModule`, `addDependency`, `layoutFlows`,
  `createModule`, `cloneModule`, `convertModule`, `setReferenceTenantIdentifier` and `hideWarning` change only what's open in
  Service Studio, as unsaved edits;
  you save and publish. `uploadModules` adds versions without publishing them, and
  `createApplication`, `updateApplication` and `moveModule` change applications on the server:
  agents call them only when you ask.
- **No deletes.** Service Studio's services can also delete modules and applications; the bridge
  exposes none of that. `closeModule` refuses a module with unsaved changes; with `force`, which
  agents pass only when you say to, it drops them as *Don't Save* does (and a module never
  published with them). `moveModule` refuses to move an application's last module, which would
  delete the application.
- **Answers nothing that goes ahead.** `closeDialog` closes a Service Studio message only when
  its close button's answer, read from Service Studio's own catalogue, commits nothing (OK on an
  error or notice, a question's Cancel, the missing-dependencies prompt's "not now"); it leaves
  every other dialog for you, and agents close only dialogs their own calls raised. Unasked, the
  bridge closes only the reference check's messages in the modules agents open, its own
  `openModule`'s and Service Studio's.
- **Merges nothing unasked.** `mergeModule` changes only the open module, as one undoable step,
  unsaved, and refuses while a conflict has no side; agents call it only when you ask.
- **Your access, nothing more.** It acts as the user Service Studio is signed in as, so it can
  do only what that user can.
- **Local and authenticated.** It listens on 127.0.0.1 only. It requires a bearer token kept in
  a file only you can read, and refuses requests that carry an `Origin` header (web pages) or a
  foreign `Host`.
- **Fails soft.** Nothing from Service Studio is bound at compile time: every member is looked
  up by name when a tool runs. A Service Studio update that renames something makes that tool
  answer with an error; Service Studio itself keeps starting normally. `status` says up front
  whether `openModule` and `addDependency` work with the running build (`Capabilities`).
- **Leaves other apps alone.** `DOTNET_STARTUP_HOOKS` reaches every .NET app you open, and a
  hook an app's runtime can't load stops that app from starting. The loader targets .NET
  Standard 2.0, so apps on any runtime load it; anywhere but Service Studio it returns at once,
  and the bridge's assembly is never loaded.
- **Opt out** for one launch with `SSBRIDGE_DISABLE=1`, or for good with `bridge/scripts/uninstall.sh`
  (`uninstall.ps1` on Windows).

## Known limitations

- **Modules that share a name.** Tools find a module by name. When two modules have the same
  name (an espace and an extension, say), the tool answers with an error naming both and can't
  act on either.

## Install (macOS)

Needs the .NET SDK 10. No package and no admin rights: everything goes in your home folder.

```bash
bridge/scripts/install.sh
```

The script:

- builds the hook and the bridge into `~/Library/Application Support/ServiceStudioBridge/bin/`,
  with a `VERSION` file;
- writes `config.json` (just the port; `--port` changes it), a `token` and `headers.sh` there;
- adds a login item, `~/Library/LaunchAgents/local.servicestudiobridge.plist`, which appends
  the hook to `DOTNET_STARTUP_HOOKS` at every login and keeps any hook already there. macOS
  shows a notice that "Service Studio MCP Bridge" can run in the background, and lists it under
  System Settings › General › Login Items & Extensions. Turning it off there stops the bridge
  from loading after your next login.

Then quit and reopen Service Studio, and register the bridge with Claude Code using the command
the script prints. It uses a `headersHelper`, so the token never sits in a config file.

**Updating the bridge:** run the script again from an up-to-date checkout. It rebuilds the bridge
and keeps the token, the port, the login item and the registration. Then quit and reopen Service
Studio, which keeps the old bridge loaded until then, and start a new agent session. The version
an install has is in `bin/VERSION` and in the `status` tool; the current one is in
[`BRIDGE.md`](../servicestudio-mcp-oml/BRIDGE.md) § Setup, and agents offer the update when
yours is older.

**Service Studio updates** don't affect it. An update replaces the app; the hook, its
configuration and the login item live in your home folder.

## Install (Windows)

Needs the .NET SDK 10, and Windows PowerShell 5.1 or PowerShell 7. No package and no admin
rights: everything goes in `%LOCALAPPDATA%\ServiceStudioBridge\`. From the repository root:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File bridge\scripts\install.ps1
```

The script:

- builds the hook and the bridge into `bin\`, with a `VERSION` file;
- writes `config.json` (just the port; `-Port` changes it, and refuses 41800-41860 and the
  ranges Windows reserves, which `netsh interface ipv4 show excludedportrange protocol=tcp`
  lists), a `token` only you can read, and `headers.cmd`;
- last, once the hook is in place, appends it to your user `DOTNET_STARTUP_HOOKS` variable and
  keeps any hook already there. It never names a file that isn't there: a .NET app whose startup
  hook is missing doesn't start. Windows keeps user variables, so nothing runs at login.
  Programs started from then on get it, Service Studio from the Start menu included; programs
  already running, terminals included, don't. A user variable hides a machine-wide one of the
  same name, so when there's a machine-wide `DOTNET_STARTUP_HOOKS`, the first install copies its
  hooks into yours.

Then quit and reopen Service Studio from the Start menu, and register the bridge with Claude Code:
the script prints the PowerShell command (`& '…\claude.exe' mcp add-json --scope user
servicestudio-bridge --% "…"`), for the `claude` on `PATH` or, without one, the Claude desktop
app's own (`%LOCALAPPDATA%\Claude-Data\claude_<id>\claude-code\<version>\…\claude.exe`, the
newest). `-Register` runs it for you, replacing an earlier registration. Only when it finds no
`claude` at all does it print the entry to add to `mcpServers` in `%USERPROFILE%\.claude.json`.
Claude Code runs a `headersHelper` with `cmd.exe` on Windows, hence `headers.cmd`.

**From the Claude desktop app** (an agent's shell, say), the script works the same. The app is an
MSIX package, and Windows keeps the files the shells it starts create under `%LOCALAPPDATA%` in
the package's private copy (`%LOCALAPPDATA%\Packages\Claude_<id>\LocalCache\Local\…`), which no
program outside the app sees, while their changes to your environment variables reach every
program. Package identity alone doesn't settle whether a shell is affected: a shell Claude Code
starts in the app can have none (`GetCurrentPackageFamilyName` finds no package) and still have
its writes redirected. So the script judges by the effect: it writes a file under
`%LOCALAPPDATA%` and looks where it lands, in a package's private copy or not where a process
started outside the app sees it. If redirected, it builds there (an SDK an agent installed from
the app may exist only there), and does everything else from a process it starts outside the
package through WMI (`Win32_Process.Create`), in Windows PowerShell, which `DOTNET_STARTUP_HOOKS`
doesn't reach. The build goes in a folder both sides see, `%TEMP%` or else your user folder,
checked rather than assumed; the process outside checks every built file before it changes
anything. Either way, before it names the hook in `DOTNET_STARTUP_HOOKS`, a process started
outside the app checks that it's there. The script also deletes any private copy of the bridge's
folder an app package kept (an install from inside the app before 0.26.2 could leave one).
`uninstall.ps1` works the same way.

**Updating the bridge:** run the script again from an up-to-date checkout. Every .NET app you
start loads the hook, and Windows won't overwrite a file a running program has loaded, but it
will rename one. So the script moves each old file into `stale\` and puts the new one in its
place at once. Service Studio and the other running programs keep the old files until they
restart, and the next install deletes them once nothing holds them. If a program has a file open
in a way that stops even the rename, the script undoes what it did and names the file: close that
program (signing out and back in closes them all) and run it again. It keeps the token, the port
and the registration.

**Removing it:** `bridge\scripts\uninstall.ps1` first takes the hook out of
`DOTNET_STARTUP_HOOKS` (other hooks stay; the variable goes when nothing else is left), then
deletes the folder, asking before it deletes `downloads\` (`-KeepDownloads` or `-DeleteDownloads`
answer for it). If it can't change the variable, it deletes nothing. Files a running program
still has loaded go to your temporary folder. Then open new terminals: ones open before still
name the hook, and .NET apps started from them fail until you do.

### Troubleshooting on Windows

**Service Studio (or any .NET app) won't start after installing.** It closes before showing a
window, or a .NET tool fails at once. The Application log says why: Event Viewer › Windows Logs ›
Application, source ".NET Runtime", event 1026, "Startup hook assembly
'…\ServiceStudioBridge.Hook.dll' failed to load", with a `FileNotFoundException`. Or, in
Windows PowerShell:

```powershell
Get-WinEvent -FilterHashtable @{ LogName = 'Application'; ProviderName = '.NET Runtime'; Id = 1026 } -MaxEvents 3 | Format-List TimeCreated, Message
```

Your user `DOTNET_STARTUP_HOOKS` names a hook that isn't there: the path it gives doesn't exist
for programs outside the Claude desktop app, say, because an install before 0.26.2 ran from inside
it. Clear the variable, in Windows PowerShell (`powershell`, not `pwsh`, which is a .NET app and
fails the same way):

```powershell
[Environment]::SetEnvironmentVariable('DOTNET_STARTUP_HOOKS', $null, 'User')
```

If it holds other hooks you want to keep, edit it instead: Start › "Edit environment variables for
your account", and delete only the entry naming `ServiceStudioBridge.Hook.dll`. Then open Service
Studio from the Start menu (terminals opened before still have the old value), and install again
from an up-to-date checkout.

## Files

On macOS they're in `~/Library/Application Support/ServiceStudioBridge/`, on Windows in
`%LOCALAPPDATA%\ServiceStudioBridge\`. `SSBRIDGE_HOME` overrides both, for the bridge and the
install scripts.

| File | Contents |
| --- | --- |
| `config.json` | `port`, read at start |
| `bin/` | The hook and the bridge, and `VERSION`, the installed bridge's version |
| `token`, `headers.sh` (macOS) or `headers.cmd` (Windows) | The bearer token and the helper that sends it |
| `bridge.log` | Start-up and error log |
| `downloads/` | Default folder for `downloadModule` |
| `stale/` (Windows) | Old files a running program still had loaded when the bridge was updated |

## Develop

```bash
bridge/tests/smoke.sh
```

```bash
bridge/tests/install-roundtrip.sh
```

```bash
bridge/tests/servicestudio-check.sh
```

`smoke.sh` loads the hook into a fake process named `ServiceStudio` and checks the HTTP and MCP
surface. It also checks that the hook stays out of other processes, and that apps on .NET 8 still
start with it (skipped when no .NET 8 runtime is installed). `install-roundtrip.sh` (macOS) runs the install and uninstall scripts against a temporary home
folder with a stand-in `launchctl`. Neither one touches Service Studio or your login environment.
The layout `layoutFlows` runs is in `src/Layout/`, apart from Service Studio; read
[`LAYOUT.md`](LAYOUT.md) before changing it.
`servicestudio-check.sh` loads the installed Service Studio's assemblies, without starting it, and
checks that `openModule` and `addDependency` still find every Service Studio member they use: run
it after each Service Studio update.

On Windows, run `smoke.sh` and `servicestudio-check.sh` in Git Bash, with `dotnet` on `PATH`
(`servicestudio-check.sh` looks in `C:\Program Files\OutSystems\Service Studio 11\Service Studio`
unless given a folder), and the install roundtrip in PowerShell:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File bridge\tests\install-roundtrip.ps1
```

It runs `install.ps1` and `uninstall.ps1` against a temporary home folder, with a file standing in
for your user `DOTNET_STARTUP_HOOKS` (`SSBRIDGE_TEST_HOOKS_FILE`), a stand-in `ServiceStudio.exe`
holding the installed hook and bridge while it updates and uninstalls, and a stand-in `claude.exe`
where the Claude desktop app keeps its own. Then it runs them as if from inside an app package,
with the seams `scripts\common.ps1` lists: package detection, the process outside, and files
written inside that the outside doesn't see. It leaves your variables, your Claude Code
configuration and any installed bridge alone, and runs from a terminal or from inside the Claude
desktop app.
