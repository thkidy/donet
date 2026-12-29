#!/bin/zsh -f
# Bundled first-run helper. Only the signed, fixed catalog can be installed.
# No sudo, remote script, account, cloud token, user shell profile or auto-start.
set -euo pipefail
umask 077
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
mode="${1:-}"
[[ ( "$mode" == --runtime || "$mode" == --model ) && $# == 4 && "$2" == --confirmed ]] || exit 2
root="$3"; statusfile="$4"; here="${0:A:h}"
[[ "$(uname -m)" == arm64 && -f "$statusfile" && ! -L "$statusfile" && "$root" == /* && ! -L "$root" ]] || exit 3
report() { print -r -- "$1" > "$statusfile"; }
error() { report "$1"; exit 1; }
safe_dir() { [[ ! -L "$1" && ( ! -e "$1" || -d "$1" ) ]] || error unsafe; /bin/mkdir -p "$1"; }
safe_file() { [[ ! -L "$1" && ( ! -e "$1" || ( -f "$1" && "$(stat -f %l "$1")" == 1 ) ) ]] || error unsafe; }
verify() { [[ -f "$1" && ! -L "$1" && "$(stat -f '%z' "$1")" == "$2" ]] && [[ "$(/usr/bin/shasum -a 256 "$1" | /usr/bin/awk '{print $1}')" == "$3" ]]; }
# The app passes a literal Application Support path. Fail closed if any
# parent was replaced by a symbolic link. Tests use canonical temp paths.
[[ "${root:A}" == "${root:a}" ]] || error unsafe
safe_dir "$root"; safe_dir "$root/Setup"
base="$root/Setup"
# shlock atomically recovers stale locks after cancellation, crash or reboot.
safe_file "$base/install.lock"
/usr/bin/shlock -p $$ -f "$base/install.lock" || error busy
trap '/bin/rm -f -- "$base/install.lock"' EXIT
fetch() { /usr/bin/curl --disable --fail --location --proto '=https' --proto-redir '=https' --connect-timeout 15 --speed-limit 512 --speed-time 90 --silent --show-error "$@"; }
if [[ "$mode" == --runtime ]]; then
    safe_dir "$root/Runtime"; runtime="$root/Runtime/donet-mlx-086"
    if [[ -e "$runtime" || -L "$runtime" ]]; then
        [[ ! -L "$runtime" && -f "$runtime/.donet-owner-v1" && ! -L "$runtime/.donet-owner-v1" ]] || error occupied
    else
        /bin/mkdir "$runtime"; print -r -- 'Donet first-run runtime v1' > "$runtime/.donet-owner-v1"
    fi
    safe_file "$runtime/.donet-ready"
    if [[ -f "$runtime/.donet-ready" && ! -L "$runtime/venv" && ! -L "$runtime/venv/bin" && -x "$runtime/venv/bin/python" ]]; then
        if /usr/bin/sandbox-exec -p '(version 1)(allow default)(deny network*)(deny file-write*)(deny process-fork)' "$runtime/venv/bin/python" -IB -c 'import mlx.core; import importlib.util as u; from importlib.metadata import version; assert u.find_spec("mlx_vlm") and version("mlx-vlm") == "0.8.6"'; then report ready; exit 0; fi
    fi
    # This is a separate managed path, never an imported/legacy environment.
    safe_dir "$runtime/venv"; [[ ! -L "$runtime/venv/bin" ]] || error unsafe; safe_dir "$base/tools"; safe_dir "$base/uv-cache"; safe_dir "$base/python"
    export UV_NO_CONFIG=1 UV_NO_PROGRESS=1 UV_CACHE_DIR="$base/uv-cache" UV_PYTHON_INSTALL_DIR="$base/python" UV_INDEX_URL=https://pypi.org/simple
    export UV_PYTHON_PREFERENCE=only-managed UV_NO_ENV_FILE=1
    # Pin and verify the official archive. Do not execute curl | sh or change PATH globally.
    bundle="$base/tools/uv-aarch64-0.14.0.tgz"; safe_file "$bundle"; safe_file "$bundle.part"
    digest=9f29a3f22aff771cb5695eb5e3f77e359177e6d09ea0278b0aa3928ec6b63fb1
    report tools
    if ! verify "$bundle" 14761448 "$digest"; then
        fetch --max-filesize 14761448 -o "$bundle.part" 'https://github.com/astral-sh/uv/releases/download/0.14.0/uv-aarch64-apple-darwin.tar.gz' || error connection
        verify "$bundle.part" 14761448 "$digest" || error integrity
        mv -f "$bundle.part" "$bundle"
    fi
    uv="$base/tools/uv-0.14.0"; safe_file "$uv"; safe_file "$uv.part"
    /usr/bin/tar -xOzf "$bundle" uv-aarch64-apple-darwin/uv > "$uv.part" || error integrity
    chmod 700 "$uv.part"; mv -f "$uv.part" "$uv"
    report python
    if [[ ! -x "$runtime/venv/bin/python" ]]; then
        "$uv" venv --relocatable --allow-existing --python 3.12 "$runtime/venv" || error python-failed
    fi
    report libraries
    "$uv" pip sync --only-binary :all: --python "$runtime/venv/bin/python" "$here/requirements-mlx.lock" || error libraries-failed
    # Verify the runtime just installed, not a user-selected Python.
    HF_HUB_OFFLINE=1 TRANSFORMERS_OFFLINE=1 /usr/bin/sandbox-exec -p '(version 1)(allow default)(deny network*)(deny file-write*)(deny process-fork)' "$runtime/venv/bin/python" -IB -c 'import mlx.core; import importlib.util as u; from importlib.metadata import version; assert u.find_spec("mlx_vlm") and version("mlx-vlm") == "0.8.6"' || error libraries-failed
    print -r -- 'mlx-vlm 0.8.6' > "$runtime/.donet-ready"; report ready
else
    safe_dir "$root/Models"; dest="$root/Models/Donet-Qwen35-Q6-76fe4065"; stage="$base/model-76fe4065"
    manifest="$here/qwen35-q6-manifest.txt"; [[ -f "$manifest" && ! -L "$manifest" ]] || error integrity
    [[ ! -L "$dest" ]] || error unsafe
    check_folder() {
        while read -r digest size name; do
            verify "$1/$name" "$size" "$digest" || return 1
        done < "$manifest"
    }
    if [[ -e "$dest" ]]; then
        report verify
        check_folder "$dest" || error occupied
        report ready; exit 0
    fi
    safe_dir "$stage"
    host='https://huggingface.co/mlx-community/Qwen3.5-9B-6bit/resolve/76fe4065e622cf34990d3c13ef80ec8531c9a0f7'
    while read -r digest size name; do
        [[ "$name" != */* && "$name" != .* && "$size" == <-> ]] || error integrity
        file="$stage/$name"; safe_file "$file"; safe_file "$file.part"
        report verify
        if verify "$file" "$size" "$digest"; then continue; fi
        # An interrupted transfer is resumable. A corrupt complete partial is discarded.
        if [[ -f "$file.part" && "$(stat -f '%z' "$file.part")" -ge "$size" ]]; then
            if verify "$file.part" "$size" "$digest"; then mv -f "$file.part" "$file"; continue; fi
            /bin/rm -f -- "$file.part"
        fi
        report "download:$name"
        if http_code="$(fetch --max-filesize "$size" --continue-at - -w '%{http_code}' -o "$file.part" "$host/$name")"; then :; else
            code=$?
            # A refused/invalid Range or 416 must not keep a broken partial forever.
            [[ "$code" != 33 && "$http_code" != 416 ]] || /bin/rm -f -- "$file.part"
            [[ "$http_code" != 429 ]] || error rate-limited
            error connection
        fi
        report verify
        if ! verify "$file.part" "$size" "$digest"; then /bin/rm -f -- "$file.part"; error integrity; fi
        mv -f "$file.part" "$file"
    done < "$manifest"
    # The folder only becomes an installed model once all files verify.
    [[ ! -e "$dest" && ! -L "$dest" ]] || error occupied
    mv "$stage" "$dest"; report ready
fi
