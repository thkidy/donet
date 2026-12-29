#!/bin/zsh
# A maintainer action ONLY. This deliberately submits the reviewed app and DMG
# to Apple's notarization service. Never run in CI, a PR, or with raw tokens.
set -euo pipefail
cd "$(dirname "$0")/.."
usage() {
  print -u2 -- 'Usage: Scripts/distribution.sh --submit-to-apple "Developer ID Application: Name (TEAMID)" "Keychain profile" /absolute/new-release-directory'
}
if [[ "$#" != 4 || "$1" != --submit-to-apple ]]; then usage; exit 2; fi
identity="$2"; profile="$3"; output="$4"
[[ "$identity" == 'Developer ID Application: '* && -n "$profile" && "$profile" != -* && "$output" == /* && ! -e "$output" && ! -L "$output" && -d "${output:h}" && -z "${CI:-}" ]] || { usage; exit 2; }
[[ "$(uname -sm)" == 'Darwin arm64' ]] || { print -u2 -- 'Requires Apple Silicon macOS.'; exit 2; }
stage="$(mktemp -d "${output:h}/.donet-distribution.XXXXXXXX")"
trap 'rm -rf -- "$stage"' EXIT
python3 -B Scripts/prepare-github.py "$stage/src"
cd "$stage/src/Donet"
./Scripts/build.sh release
app="$PWD/dist/Donet.app"
req='anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists'
/usr/bin/codesign --force --sign "$identity" --timestamp --options runtime "$app"
/usr/bin/codesign --verify --strict -R="$req" "$app"
# Submit first, check actual JSON verdict, then staple the exact same object.
notarize() {
    local artifact="$1" ticket="$2"
    /usr/bin/xcrun notarytool submit "$artifact" --keychain-profile "$profile" --wait --timeout 45m --output-format json > "$ticket"
    python3 - "$ticket" <<'PY'
import json,sys
with open(sys.argv[1]) as f: result=json.load(f)
if result.get('status')!='Accepted':
    raise SystemExit('Apple did not accept this submission: '+str(result.get('id','unknown id'))+' ('+str(result.get('status','unknown status'))+')')
PY
}
/usr/bin/ditto -c -k --keepParent "$app" "$stage/Donet-app.zip"
notarize "$stage/Donet-app.zip" "$stage/app.notary.json"
/usr/bin/xcrun stapler staple "$app"
/usr/bin/xcrun stapler validate "$app"
/usr/sbin/spctl --assess --type execute --verbose=2 "$app"
DONET_SIGNED_PAYLOAD=1 ./Scripts/dmg.sh
dmg="$PWD/dist/donet.dmg"
/usr/bin/codesign --force --sign "$identity" --timestamp "$dmg"
/usr/bin/codesign --verify --strict -R="$req" "$dmg"
notarize "$dmg" "$stage/dmg.notary.json"
/usr/bin/xcrun stapler staple "$dmg"
/usr/bin/xcrun stapler validate "$dmg"
/usr/bin/codesign --verify --strict -R="$req" "$dmg"
/usr/sbin/spctl --assess --type open --context context:primary-signature --verbose=2 "$dmg"
/usr/bin/hdiutil verify "$dmg"
version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$app/Contents/Info.plist")"
build="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$app/Contents/Info.plist")"
mkdir "$stage/result"
name="Donet-${version}-build${build}-arm64.dmg"
cp "$dmg" "$stage/result/$name"
(cd "$stage/result" && shasum -a 256 "$name" > "$name.sha256" && shasum -a 256 -c "$name.sha256")
[[ ! -e "$output" && ! -L "$output" ]] || { print -u2 'Destination appeared; will not replace it.'; exit 1; }
# mkdir exclusively reserves a new destination; link fails instead of clobbering.
mkdir -- "$output"
ln -- "$stage/result/$name" "$output/$name"
ln -- "$stage/result/$name.sha256" "$output/$name.sha256"
(cd "$output" && shasum -a 256 -c "$name.sha256")
print -- "Developer ID distribution candidate: $output/$name"
print -- 'Still test a real quarantined download/copy/launch on a second clean Mac before attaching to a public release. Nothing uploaded to GitHub.'
