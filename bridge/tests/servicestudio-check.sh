#!/bin/sh
# Checks that the installed Service Studio still has every member the bridge's openModule and
# addDependency resolve, without starting Service Studio: it loads its assemblies next to the
# bridge's and prints the bridge's status Capabilities. Run it after a Service Studio update.
# Usage: bridge/tests/servicestudio-check.sh [Service Studio's assembly folder]
# Needs the .NET SDK. Touches nothing outside a temporary folder. Runs on macOS, and on Windows in
# Git Bash.
set -u

repo=$(cd "$(dirname "$0")/.." && pwd -P)
work=$(mktemp -d)
case "$(uname -s)" in
  MINGW*|MSYS*|CYGWIN*)
    windows=yes
    work=$(cygpath -m "$work")   # C:/…: a path both Git Bash and Windows programs read
    studio=${1:-C:/Program Files/OutSystems/Service Studio 11/Service Studio}
    ;;
  *)
    windows=""
    studio=${1:-/Applications/ServiceStudio.app/Contents/Resources/app/ServiceStudio.app/Contents/MacOS}
    ;;
esac
trap 'rm -rf "$work"' EXIT
[ -f "$studio/ServiceStudio.Presenter.dll" ] || { echo "No Service Studio assemblies in $studio: pass the folder that has ServiceStudio.Presenter.dll."; exit 2; }

dotnet build "$repo/src/ServiceStudioBridge.csproj" -c Release -nologo -v q -o "$work/bridge" >/dev/null || exit 1
dotnet build "$repo/tests/servicestudio-check/ServiceStudioCheck.csproj" -c Release -nologo -v q -o "$work/check" >/dev/null || exit 1

if [ -n "$windows" ]; then
  version=$(SSB_FILE=$(cygpath -w "$studio/ServiceStudio.exe") powershell.exe -NoProfile -NonInteractive -Command '(Get-Item -LiteralPath $env:SSB_FILE).VersionInfo.FileVersion' 2>/dev/null | tr -d '\r')
else
  version=$(plutil -extract CFBundleShortVersionString raw "$studio/../Info.plist" 2>/dev/null)
fi
version=${version:-unknown}
echo "Service Studio $version"
export SSBRIDGE_HOME="$work/home"   # the bridge's log and config stay in the temporary folder
mkdir -p "$SSBRIDGE_HOME"
if dotnet "$work/check/ServiceStudioCheck.dll" "$work/bridge" "$studio"; then
  echo "All capabilities resolve."
else
  echo "Some capabilities don't resolve in this Service Studio build: see above."
  exit 1
fi
