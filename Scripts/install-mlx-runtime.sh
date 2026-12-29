#!/bin/zsh
set -euo pipefail
umask 077  # private profile for newly created files; existing permissions unchanged
cd "$(dirname "$0")"

# Used by the standalone installer, model installer, verifier and benchmark.
# This mode checks names and object types only; there is no download or write.
profile_root() {
    local base="$HOME/Library/Application Support" marker
    local legacy="$base/AURA"
    if [[ -d "$legacy" && ! -L "$legacy" ]]; then
        for marker in archive.sqlite agent-v1.json spending-v1.json tasks-v1.json jobs-v1.json; do
            if [[ -f "$legacy/$marker" && ! -L "$legacy/$marker" ]]; then print -r -- "$legacy"; return; fi
        done
        for marker in Models Runtime; do
            if [[ -d "$legacy/$marker" && ! -L "$legacy/$marker" ]]; then print -r -- "$legacy"; return; fi
        done
    fi
    print -r -- "$base/Donet"
}
if [[ "${1:-}" == "--print-profile-root" ]]; then profile_root; exit 0; fi

if [[ "${1:-}" != "--confirm-install" ]]; then
    printf '%s\n' 'Эта добровольная установка создаёт Python-окружение и загружает зависимости mlx-vlm (не модель).' \
        'Если согласны: ./install-mlx-runtime.sh --confirm-install'
    exit 2
fi
[[ "$(uname -m)" == arm64 ]] || { echo 'Нужен Mac с Apple Silicon'; exit 1; }
[[ -f requirements-mlx.lock && ! -L requirements-mlx.lock ]] || { echo 'Не найден проверенный requirements-mlx.lock рядом со скриптом'; exit 1; }
uv_bin="$(command -v uv || true)"
if [[ -z "$uv_bin" && -x "$HOME/.local/bin/uv" ]]; then uv_bin="$HOME/.local/bin/uv"; fi
[[ -n "$uv_bin" ]] || { echo 'Установите uv самостоятельно: https://docs.astral.sh/uv/'; exit 1; }

root="$(profile_root)"
runtime="$root/Runtime/mlx-qwen35"
for target_dir in "$root" "$root/Runtime" "$runtime" "$runtime/venv"; do
    [[ ! -L "$target_dir" ]] || { echo 'Остановлено: папка установки является символической ссылкой.'; exit 1; }
done
mkdir -p "$runtime"
if [[ ! -x "$runtime/venv/bin/python" ]]; then
    "$uv_bin" venv --python 3.12 "$runtime/venv"
fi
"$uv_bin" pip sync --python "$runtime/venv/bin/python" requirements-mlx.lock
printf '\nPython MLX готов: %s\nМодели не загружались. Выберите этот Python и свою папку модели в Donet → Модели.\n' "$runtime/venv/bin/python"
