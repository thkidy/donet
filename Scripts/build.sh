#!/bin/zsh
set -euo pipefail
cd "$(dirname "$0")/.."
config="${1:-release}"
[[ "$config" == release || "$config" == debug ]] || { print -u2 'Usage: Scripts/build.sh [release|debug]'; exit 2; }
# Do not embed the developer's local home/checkout in built file labels or
# debug maps. Release additionally strips ordinary/local debug symbols.
swift build -c "$config" --jobs 2 --product Donet \
    -Xswiftc -file-prefix-map -Xswiftc "$PWD=/DonetSource" \
    -Xswiftc -debug-prefix-map -Xswiftc "$HOME=/DonetBuildHome" \
    -Xcc "-ffile-prefix-map=$PWD=/DonetSource" \
    -Xcc "-fdebug-prefix-map=$HOME=/DonetBuildHome"
bin="$(swift build -c "$config" --show-bin-path)"
app="dist/Donet.app"
mkdir -p dist/Backups.noindex
staging="$(mktemp -d "$PWD/dist/.donet-build.XXXXXX")"
trap 'rm -rf -- "$staging"' EXIT
candidate="$staging/Donet.app"
mkdir -p "$candidate/Contents/"{MacOS,Resources/LocalMLXSetup} "$staging/Previous" "$staging/Verification"
# Explicit allowlist: no home directory, models, runtime, archives, keys, DBs,
# environment files, git data, or arbitrary project resources enter the app.
cp Resources/Info.plist "$candidate/Contents/"
cp Resources/Donet.icns "$candidate/Contents/Resources/"
# Keep the licence and attribution with the application even after drag-and-drop.
cp LICENSE THIRD_PARTY_NOTICES.md "$candidate/Contents/Resources/"
install -m 755 "$bin/Donet" "$candidate/Contents/MacOS/Donet"
if [[ "$config" == release ]]; then /usr/bin/strip -S -x "$candidate/Contents/MacOS/Donet"; fi
cp Resources/LocalMLXSetup.txt "$candidate/Contents/Resources/LocalMLXSetup/README.txt"
cp Scripts/requirements-mlx.lock Scripts/README-MLX.md "$candidate/Contents/Resources/LocalMLXSetup/"
cp Resources/qwen35-q6-manifest.txt "$candidate/Contents/Resources/LocalMLXSetup/"
install -m 755 Scripts/gui-setup-mlx.sh "$candidate/Contents/Resources/LocalMLXSetup/gui-setup-mlx.sh"
install -m 755 Scripts/install-mlx-runtime.sh "$candidate/Contents/Resources/LocalMLXSetup/install-mlx-runtime.sh"
# The bundle identity intentionally remains unchanged for prior settings and
# Keychain namespace. This is an ad-hoc local signature, NOT Developer ID.
codesign --force --sign - --identifier app.aura.mac "$candidate"
codesign --verify --strict "$candidate"
[[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$candidate/Contents/Info.plist")" == Donet ]]
[[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$candidate/Contents/Info.plist")" == app.aura.mac ]]
# Optional pre-install GUI check of the candidate itself (isolated profile).
# No actual microphone, screen capture, cloud API or live web requests.
if [[ "${DONET_VERIFY_CANDIDATE:-0}" == 1 ]]; then
    "$candidate/Contents/MacOS/Donet" --ui-test --ui-web-search
fi
archives=()
restore_previous() {
    for old in "$staging/Previous/"*.app(N); do
        [[ ! -e "dist/${old:t}" ]] || continue
        mv -- "$old" "dist/${old:t}"
    done
}
# Preserve a verified exact ZIP (including code-signing resources) before
# removing either launchable old bundle. This handles first rename and future
# Donet upgrades. Never delete an unverified backup or touch installed apps.
for old in dist/Donet.app dist/AURA.app; do
    [[ -e "$old" ]] || continue
    [[ -d "$old" && ! -L "$old" ]] || { print -u2 "Not a regular application bundle: $old"; exit 1; }
    codesign --verify --strict "$old"
    base="${old:t:r}"
    stem="dist/Backups.noindex/${base}.previous-$(date +%Y%m%d-%H%M%S)"
    previous="$stem.zip"
    n=1
    while [[ -e "$previous" ]]; do previous="$stem-$n.zip"; ((n+=1)); done
    tempzip="$staging/$base.zip"
    /usr/bin/ditto -c -k --sequesterRsrc --keepParent "$old" "$tempzip"
    /usr/bin/unzip -tq "$tempzip"
    verification="$staging/Verification/$base"
    mkdir -p "$verification"
    /usr/bin/ditto -x -k "$tempzip" "$verification"
    codesign --verify --strict "$verification/${old:t}"
    mv -- "$tempzip" "$previous"
    archives+=("$previous")
done
# Old bundles are only moved after ALL archives have passed verification.
for old in dist/Donet.app dist/AURA.app; do
    if [[ -e "$old" ]] && ! mv -- "$old" "$staging/Previous/${old:t}"; then
        restore_previous
        exit 1
    fi
done
if ! mv -- "$candidate" "$app"; then
    restore_previous
    exit 1
fi
if ! codesign --verify --strict "$app"; then
    mv -- "$app" "$staging/Failed.app"
    restore_previous
    exit 1
fi
# Any pre-rename uncompressed backups are moved as-is, never overwritten.
for legacy in dist/AURA.previous-*.app(N) dist/Donet.previous-*.app(N); do
    destination="dist/Backups.noindex/${legacy:t}"
    if [[ ! -e "$destination" ]]; then mv -- "$legacy" "$destination"; fi
done
for previous in "$archives[@]"; do echo "Verified rollback: $PWD/$previous"; done
echo "$PWD/$app"
