#!/bin/zsh
set -u
cd "$(dirname "$0")/.."
app="dist/Donet.app/Contents/MacOS/Donet"
profile_root="$(Scripts/install-mlx-runtime.sh --print-profile-root)" || exit $?
python="$profile_root/Runtime/mlx-qwen35/venv/bin/python"
if [[ ! -x "$app" || ! -x "$python" ]]; then
    echo 'Сначала установите MLX и соберите Donet через Scripts/build.sh.'
    exit 2
fi
profile='(version 1)(allow default)(deny network*)(deny file-write*)(deny process-fork)'
/usr/bin/sandbox-exec -p "$profile" "$python" -I -B -c 'import socket,errno; s=socket.socket(socket.AF_INET,socket.SOCK_STREAM); s.settimeout(2); r=s.connect_ex(("127.0.0.1",9)); print("Sandbox connect errno:",r,errno.errorcode.get(r)); assert r in (errno.EPERM,errno.EACCES)' || exit 3
samples="$(mktemp)"
trap 'rm -f "$samples"' EXIT
echo '=== Before ==='
sysctl -n vm.swapusage
vm_stat | grep -E 'Pages free:|File-backed pages:|Swapouts:'
"$app" --ui-test --ui-mlx "$@" &
pid=$!
while kill -0 "$pid" 2>/dev/null; do
    for child in $(pgrep -P "$pid" 2>/dev/null || true); do
        ps -o rss=,pcpu= -p "$child" >> "$samples" 2>/dev/null || true
    done
    sleep 0.35
done
wait "$pid"
result=$?
echo '=== After ==='
sysctl -n vm.swapusage
vm_stat | grep -E 'Pages free:|File-backed pages:|Swapouts:'
awk 'NF>=2 {if($1>max)max=$1;if($2>cpu)cpu=$2} END{if(NR>0)printf("Sampled child RSS peak %.2f GiB, CPU %.1f%% (RSS does not fully measure unified GPU allocations)\n",max/1048576,cpu);else print "No child RSS samples"}' "$samples"
exit "$result"
