#!/bin/zsh
set -euo pipefail
cd "$(dirname "$0")/.."
app="$PWD/dist/Donet.app"
output="$PWD/dist/donet.dmg"
[[ -d "$app" && ! -L "$app" ]] || { print -u2 'Build Donet.app first with Scripts/build.sh'; exit 2; }
codesign --verify --strict "$app"
[[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$app/Contents/Info.plist")" == Donet ]] || exit 1
staging="$(mktemp -d "$PWD/dist/.donet-dmg.XXXXXX")"
mount="$staging/mount"
mounted=0
cleanup() {
    if (( mounted )); then /usr/bin/hdiutil detach "$mount" || { print -u2 "Could not unmount $mount; staging left intact"; return; }; fi
    rm -rf -- "$staging"
}
trap cleanup EXIT
payload="$staging/payload"
mkdir -p "$payload" "$mount"
/usr/bin/ditto "$app" "$payload/Donet.app"
ln -s /Applications "$payload/Applications"
version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$app/Contents/Info.plist")"
build="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$app/Contents/Info.plist")"
cp "$app/Contents/Resources/LICENSE" "$app/Contents/Resources/THIRD_PARTY_NOTICES.md" "$payload/"
if [[ "${DONET_SIGNED_PAYLOAD:-0}" == 1 ]]; then
    # Only the external, operator-initiated Developer ID workflow sets this.
    /usr/bin/codesign --verify --strict -R='anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists' "$app"
    /usr/bin/xcrun stapler validate "$app"
    printf 'DONET %s (BUILD %s) — DEVELOPER ID APPLICATION\n' "$version" "$build" > "$payload/Read Me.txt"
else
    printf 'DONET %s (BUILD %s) — DEVELOPMENT PREVIEW\n' "$version" "$build" > "$payload/Read Me.txt"
fi
cat >> "$payload/Read Me.txt" <<'READ'

Drag Donet.app to Applications. This arm64 image requires macOS 26+ and Apple Silicon; no Intel binary is included. Quit an older AURA/Donet instance before launching the new app. Existing recognized AURA data and model paths are retained; model weights and dialogs are not copied.

No model weights, Python runtime, conversation history, credentials or private data are included. Choose your local model and runtime in Models, or optionally supply your own cloud provider settings and Keychain API key. The bundled LocalMLXSetup folder contains only installation instructions, scripts and the pinned model manifest, not an installed runtime or weights. Internet/model downloads and paid cloud requests are optional and require consent.
READ
if [[ "${DONET_SIGNED_PAYLOAD:-0}" != 1 ]]; then
    print -r -- 'This development preview is ad-hoc signed, not Developer ID signed or notarized. Gatekeeper may reject it. Do not disable Gatekeeper; build from reviewed source or use a verified notarized release.' >> "$payload/Read Me.txt"
fi
/usr/bin/hdiutil create -volname Donet -srcfolder "$payload" -format UDZO -imagekey zlib-level=9 -ov "$staging/donet.dmg"
/usr/bin/hdiutil verify "$staging/donet.dmg"
/usr/bin/hdiutil attach -readonly -nobrowse -noautoopen -mountpoint "$mount" "$staging/donet.dmg" >/dev/null
mounted=1
[[ -d "$mount/Donet.app" && "$(readlink "$mount/Applications")" == /Applications && -f "$mount/Read Me.txt" ]]
codesign --verify --strict "$mount/Donet.app"
if [[ "${DONET_SIGNED_PAYLOAD:-0}" == 1 ]]; then
    /usr/bin/xcrun stapler validate "$mount/Donet.app"
fi
# Fail closed on an unexpected payload, large weight or credential file.
# System-created metadata at the volume root is not application content.
python3 - "$mount" "${DONET_SIGNED_PAYLOAD:-0}" <<'PY'
from pathlib import Path
import sys
root=Path(sys.argv[1])
allowed_top={'Donet.app','Applications','Read Me.txt','LICENSE','THIRD_PARTY_NOTICES.md','.DS_Store','.Spotlight-V100','.Trashes','.fseventsd','.metadata_never_index','.VolumeIcon.icns'}
for p in root.iterdir():
    if p.name not in allowed_top: raise SystemExit('Unexpected image root entry: '+p.name)
expected={'Contents/Info.plist','Contents/MacOS/Donet','Contents/Resources/Donet.icns','Contents/Resources/LICENSE','Contents/Resources/THIRD_PARTY_NOTICES.md','Contents/Resources/LocalMLXSetup/README.txt','Contents/Resources/LocalMLXSetup/requirements-mlx.lock','Contents/Resources/LocalMLXSetup/README-MLX.md','Contents/Resources/LocalMLXSetup/install-mlx-runtime.sh','Contents/Resources/LocalMLXSetup/gui-setup-mlx.sh','Contents/Resources/LocalMLXSetup/qwen35-q6-manifest.txt'}
if sys.argv[2]=='1': expected.add('Contents/CodeResources')  # stapler's ticket (verified above)
app=root/'Donet.app'
for p in app.rglob('*'):
    if p.is_symlink(): raise SystemExit('Unexpected symlink in app')
    if p.is_file():
        rel=p.relative_to(app).as_posix()
        if rel in expected or rel=='Contents/_CodeSignature/CodeResources': continue
        raise SystemExit('Unexpected packaged file: '+rel)
if not all((app/name).is_file() for name in expected): raise SystemExit('Incomplete app payload')
for name in ('LICENSE','THIRD_PARTY_NOTICES.md'):
    if (root/name).read_bytes()!=(app/'Contents/Resources'/name).read_bytes(): raise SystemExit('Notice mismatch: '+name)
print('DMG file allowlist verified; app signature verified on read-only mounted image.')
PY
# The same installed application entry point, isolated temporary data/profile.
if [[ "${DONET_DMG_UI_TEST:-0}" == 1 ]]; then
    "$mount/Donet.app/Contents/MacOS/Donet" --ui-test --ui-fresh
fi
/usr/bin/hdiutil detach "$mount" >/dev/null
mounted=0
if [[ -e "$output" ]]; then
    previous="$PWD/dist/Backups.noindex/donet.previous-$(date +%Y%m%d-%H%M%S).dmg"
    mkdir -p "$PWD/dist/Backups.noindex"
    [[ ! -e "$previous" ]] || { print -u2 'Backup collision; existing image not replaced'; exit 1; }
    mv -- "$output" "$previous"
    if ! mv -- "$staging/donet.dmg" "$output"; then mv -- "$previous" "$output"; exit 1; fi
else
    mv -- "$staging/donet.dmg" "$output"
fi
# Record a checksum for reviewers; this is not a notarization ticket.
shasum -a 256 "$output" | sed 's#  .*/#  #' > "$output.sha256"
ls -lh "$output"
cat "$output.sha256"
