#!/bin/zsh
# Repeatable test of the actual candidate app, not the developer's user profile.
# No public web requests, paid API, microphone or model downloads.
set -euo pipefail
cd "$(dirname "$0")/.."
app="${1:-$PWD/dist/Donet.app}"
[[ -x "$app/Contents/MacOS/Donet" ]] || { print -u2 'Build Donet.app first.'; exit 2; }
/usr/bin/codesign --verify --strict "$app"
exe="$app/Contents/MacOS/Donet"
run() { print -- "\n--- $* ---"; "$exe" --ui-test "$@"; }
run --ui-fresh --ui-web-search --ui-weather --ui-weather-layout
run --ui-fresh --ui-web-search --ui-weather --ui-weather-layout --light
run --ui-wake
run --ui-permissions
run --ui-reasoning
run --ui-web-search --ui-fresh --ui-usability
run --ui-web-search --ui-fresh --ui-usability --light
run --ui-cloud-keys
run --ui-cloud-keys --light
print 'Packaged offline/mock UI regression PASS'
