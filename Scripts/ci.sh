#!/bin/zsh
# CI entry point for a fresh public tree. No publication, private keys, cloud,
# live providers or model/MLX downloads. Build/package only in a fresh export.
set -euo pipefail
cd "$(dirname "$0")/.."
output=""
if (( $# > 0 )); then
  [[ "$#" == 2 && "$1" == --preview-output && "$2" == /* && ! -e "$2" && ! -L "$2" && -d "${2:h}" ]] || { print -u2 'Usage: Scripts/ci.sh [--preview-output /absolute/new-dir]'; exit 2; }
  output="$2"
fi
[[ "$(uname -s)/$(uname -m)" == Darwin/arm64 ]] || { print -u2 'Requires macOS on Apple Silicon'; exit 2; }
sdk="$(xcrun --sdk macosx --show-sdk-version)"
[[ "${sdk%%.*}" -ge 26 ]] || { print -u2 'Requires macOS SDK 26 or newer'; exit 2; }
swift --version; printf 'macOS SDK: %s\n' "$sdk"
if [[ "${GITHUB_ACTIONS:-false}" == true ]]; then
  # A PR must not silently add tracked files that our curated build ignores.
  python3 -B - <<'PYTHON'
import runpy,subprocess
expected={str(s) for s in runpy.run_path("Scripts/prepare-github.py")["members"]()}
tracked={p.decode("utf-8") for p in subprocess.check_output(["git","ls-files","-z"]).split(b"\0") if p}
if tracked!=expected:
    raise SystemExit("Tracked files and Scripts/github-files.txt disagree; review the public snapshot before merging.")
PYTHON
fi
unset AURA_LIVE_LOCAL AURA_LIVE_PATCH AURA_LIVE_SUMMARY AURA_TEST_SWIFTPM DONET_LIVE_NEUTRAL_DISCOVERY
tmp="$(mktemp -d "${TMPDIR:-/tmp}/donet-ci.XXXXXXXX")"
trap 'rm -rf -- "$tmp"' EXIT
python3 -B Scripts/prepare-github.py "$tmp/source"
(cd "$tmp/source" && shasum -a 256 -c donet-github-source.zip.sha256)
cd "$tmp/source/Donet"
(cd . && shasum -a 256 -c ../SOURCE_MANIFEST.sha256 >/dev/null)
# Local Git-only initialization lets the private-checkout audit discover files
# exactly the same way in a downloaded archive. No commit, account or remote.
git init --quiet .
python3 -B Scripts/audit-public-source.py
python3 -B Scripts/test-source-export.py
python3 -B Scripts/test-public-prep.py
python3 -B Scripts/test-profile-selection.py
python3 -B Scripts/test-gui-setup.py
# Swift Testing also defaults to parallel execution in older SwiftPM. On the
# shared 3-core GitHub VM, running hundreds of fixtures concurrently can
# starve deadline-sensitive mock workers. Run cases sequentially; keep all
# test coverage, cancellation and real application deadlines unchanged.
swift test --jobs 2 --no-parallel
./Scripts/build.sh release
/usr/bin/codesign --verify --strict dist/Donet.app
[[ "$(lipo -archs dist/Donet.app/Contents/MacOS/Donet)" == arm64 ]]
./Scripts/dmg.sh
(cd dist && shasum -a 256 -c donet.dmg.sha256)
if [[ -n "$output" ]]; then
  mkdir -- "$output"
  version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' dist/Donet.app/Contents/Info.plist)"
  build="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' dist/Donet.app/Contents/Info.plist)"
  name="Donet-${version}-preview.${build}-r1-arm64.dmg"
  cp dist/donet.dmg "$output/$name"
  (cd "$output" && shasum -a 256 "$name" > "$name.sha256" && shasum -a 256 -c "$name.sha256")
fi
print 'Offline suite, clean source export, app signature and read-only mounted preview passed.'
