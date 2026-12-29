#!/bin/zsh
set -euo pipefail
umask 077  # private profile for newly created files; existing permissions unchanged
cd "$(dirname "$0")/.."
if [[ "${1:-}" != "--confirm-download" ]]; then
    echo 'Установка потребует ~8,2 ГБ модели и отдельный Python MLX runtime.'
    echo 'После согласия: Scripts/install-mlx.sh --confirm-download'
    exit 2
fi
[[ "$(uname -m)" = arm64 ]] || { echo 'Нужен Apple Silicon'; exit 1; }
root="$(Scripts/install-mlx-runtime.sh --print-profile-root)" || exit $?
Scripts/install-mlx-runtime.sh --confirm-install
folder="$root/Models/Qwen3.5-9B-MLX-6bit"
for target_dir in "$root" "$root/Models" "$folder"; do
    [[ ! -L "$target_dir" ]] || { echo 'Остановлено: символическая ссылка в пути модели.'; exit 1; }
done
mkdir -p "$folder"
repo='mlx-community/Qwen3.5-9B-6bit'
revision='76fe4065e622cf34990d3c13ef80ec8531c9a0f7'
base="https://huggingface.co/$repo/resolve/$revision"
for name in config.json tokenizer.json tokenizer_config.json model.safetensors.index.json chat_template.jinja preprocessor_config.json processor_config.json video_preprocessor_config.json vocab.json README.md; do
    /usr/bin/curl -fL --retry 3 --silent --show-error "$base/$name" -o "$folder/$name.part"
    mv "$folder/$name.part" "$folder/$name"
done
verify() {
    [[ -f "$1" ]] && [[ "$(shasum -a 256 "$1" | cut -d' ' -f1)" = "$2" ]]
}
download() {
    local name="$1" hash="$2"
    if verify "$folder/$name" "$hash"; then echo "$name: уже проверен"; return; fi
    /usr/bin/curl -fL --retry 3 --continue-at - "$base/$name" -o "$folder/$name.part"
    if ! verify "$folder/$name.part" "$hash"; then
        echo "SHA-256 не совпадает: $name. Повторите загрузку после проверки частичного файла."
        return 1
    fi
    mv "$folder/$name.part" "$folder/$name"
    echo "$name: SHA-256 совпадает"
}
download model-00001-of-00002.safetensors 5a18de09d568e8c9c05a558291558a6e38c675cb98de04e7ac10b8ae99ea2e77
download model-00002-of-00002.safetensors 24a20e26216d658fbfe2e41e7238685638d544519e1747dc59961b7be839661d
verify "$folder/tokenizer.json" 87a7830d63fcf43bf241c3c5242e96e62dd3fdc29224ca26fed8ea333db72de4
echo "MLX runtime и Qwen3.5 9B 6-bit готовы: $folder"
