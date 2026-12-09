#!/usr/bin/env bash
# Дымовой прогон setup.sh без GPU и сети: подставные ComfyUI, python, nvidia-smi
# и разреженные файлы моделей точного размера с маркерами sha256.
# Проверяет разбор env, предполётные проверки, конфиг путей, рендер воркфлоу и
# аргументы запуска ComfyUI. Скачивание не выполняется (все файлы «уже есть»).
set -Eeuo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."
ROOT="$PWD"
fail=0
ok() { printf 'ok    %s\n' "$*"; }
skip() { printf 'skip  %s\n' "$*"; }
bad() {
    printf 'FAIL  %s\n' "$*"
    fail=$((fail + 1))
}

tmp="$(mktemp -d)"
neg="$(mktemp -d "$HOME/.ltx25-smoke-XXXXXX" 2>/dev/null || echo "")"
trap 'rm -rf "$tmp" "$neg"' EXIT

BIN="${tmp}/bin"
COMFY="${tmp}/comfyui"
MODELS="${tmp}/models"
STATE="${tmp}/state"
LORAS="${tmp}/loras"
mkdir -p "$BIN" "${COMFY}/comfy" "${COMFY}/comfy_extras" "${COMFY}/.venv-cu128/bin" "$MODELS" "$STATE" "$LORAS"

# --- подставной ComfyUI ---
cat >"${COMFY}/main.py" <<'PY'
import sys
print("COMfyUI-ARGS: " + " ".join(sys.argv[1:]))
PY
: >"${COMFY}/comfy/cli_args.py"
cat >"${COMFY}/comfy_extras/nodes_lt.py" <<'PY'
class LTXVDualCFGGuider:
    pass
PY

# --- подставной python: отвечает на проверку CUDA, иначе печатает argv ---
cat >"${COMFY}/.venv-cu128/bin/python" <<'SH'
#!/usr/bin/env bash
if [[ "${1:-}" == "-c" ]]; then
    exit 0
fi
if [[ "${1:-}" == "-" ]]; then
    echo "torch 2.10.0, cuda 12.8, device Fake L40S"
    exit 0
fi
exec python3 "$@"
SH
chmod +x "${COMFY}/.venv-cu128/bin/python"

# --- подставной nvidia-smi: 48 ГБ ---
cat >"${BIN}/nvidia-smi" <<'SH'
#!/usr/bin/env bash
case "$*" in
    *memory.total*) echo "49140" ;;
    *name*) echo "NVIDIA L40S" ;;
esac
SH
chmod +x "${BIN}/nvidia-smi"

# --- «уже скачанные» модели: разреженные файлы точного размера + маркер sha ---
awk -F'|' '
    /^[[:space:]]*#/ { next }
    NF != 6 { next }
    $1 == "always" || $1 == "int8" || $1 == "enhancer" { print $4 "|" $5 "|" $6 }
' lib/manifest.tsv |
    while IFS='|' read -r dest bytes sha; do
        mkdir -p "${MODELS}/$(dirname "$dest")"
        truncate -s "$bytes" "${MODELS}/${dest}"
        printf '%s\n' "$sha" >"${MODELS}/${dest}.verified"
    done

# --- прогон ---
log="${tmp}/setup.log"
set +e
PATH="${BIN}:$PATH" \
    HF_TOKEN="" \
    ENCODER=int8 \
    PROMPT_ENHANCER=1 \
    ALLOW_CONTAINER_DISK=1 \
    MODEL_ROOT="$MODELS" \
    STATE_ROOT="$STATE" \
    LORA_DIR="$LORAS" \
    LORA_NAME="test-lora.safetensors" \
    COMFYUI="$COMFY" \
    bash setup.sh >"$log" 2>&1
rc=$?
set -e

if ((rc != 0)); then
    bad "setup.sh завершился с кодом $rc"
    sed 's/^/      /' "$log"
    exit 1
fi
ok "setup.sh отработал с кодом 0"

if grep -q "COMfyUI-ARGS:" "$log"; then
    ok "ComfyUI запущен"
else
    bad "ComfyUI не запускался"
    sed 's/^/      /' "$log"
fi

if grep -q "качаю" "$log"; then
    bad "полез качать при готовых файлах"
else
    ok "готовые файлы не перекачивались"
fi

for arg in --extra-model-paths-config --output-directory --user-directory --reserve-vram; do
    if grep -q -- "$arg" "$log"; then ok "аргумент $arg"; else bad "нет аргумента $arg"; fi
done

if [[ -f "${STATE}/extra_model_paths.yaml" ]] && grep -q "base_path: ${MODELS}" "${STATE}/extra_model_paths.yaml"; then
    ok "extra_model_paths.yaml указывает на ${MODELS}"
else
    bad "extra_model_paths.yaml не создан или указывает не туда"
fi

if grep -q -- "${LORAS}" "${STATE}/extra_model_paths.yaml"; then
    ok "локальная папка LoRA в extra_model_paths.yaml"
else
    bad "локальная папка LoRA не попала в extra_model_paths.yaml"
fi

for wf in t2v i2v flf2v; do
    f="${STATE}/user/default/workflows/${wf}.json"
    if [[ -f "$f" ]] && grep -q "gemma4-12b-uncensored-heretic-dnn-int8convrot" "$f" && ! grep -q "{{TEXT_ENCODER" "$f"; then
        ok "воркфлоу ${wf}.json отрендерен под int8"
    else
        bad "воркфлоу ${wf}.json не отрендерен"
    fi
done

# Вариант с LoRA: нода внутри сабграфа, исходный воркфлоу не изменён
for wf in t2v i2v flf2v; do
    f="${STATE}/user/default/workflows/${wf}-lora.json"
    if [[ -f "$f" ]] && grep -q "LoraLoaderModelOnly" "$f" && grep -q "test-lora.safetensors" "$f"; then
        ok "воркфлоу ${wf}-lora.json с LoraLoaderModelOnly"
    else
        bad "воркфлоу ${wf}-lora.json не создан"
    fi
done
if grep -q "LoraLoaderModelOnly" "${STATE}/user/default/workflows/t2v.json"; then
    bad "базовый t2v.json изменён при генерации LoRA-варианта"
else
    ok "базовый t2v.json не изменён"
fi

# повторный прогон должен быть идемпотентным и не трогать воркфлоу
before="$(sha256sum "${STATE}/user/default/workflows/t2v.json" | awk '{print $1}')"
PATH="${BIN}:$PATH" HF_TOKEN="" ENCODER=int8 ALLOW_CONTAINER_DISK=1 MODEL_ROOT="$MODELS" STATE_ROOT="$STATE" \
    LORA_DIR="$LORAS" LORA_NAME="test-lora.safetensors" COMFYUI="$COMFY" bash setup.sh >"${tmp}/setup2.log" 2>&1
after="$(sha256sum "${STATE}/user/default/workflows/t2v.json" | awk '{print $1}')"
if [[ "$before" == "$after" ]] && grep -q "уже есть на volume" "${tmp}/setup2.log"; then
    ok "повторный старт идемпотентен"
else
    bad "повторный старт переписал воркфлоу"
fi

# promote_file: перенос на место должен работать и там, где нет atomic rename
# (global volume — объектное хранилище)
probe="${tmp}/promote"
mkdir -p "$probe"
for mode in rename copy; do
    printf 'payload' >"${probe}/f.${mode}.part"
    if (
        set -Eeuo pipefail
        source lib/common.sh
        source lib/download.sh
        MOVE_MODE="$mode"
        promote_file "${probe}/f.${mode}.part" "${probe}/f.${mode}.bin" 2>/dev/null
        [[ -f "${probe}/f.${mode}.bin" ]] || exit 1
        [[ ! -f "${probe}/f.${mode}.part" ]] || exit 1
        grep -q payload "${probe}/f.${mode}.bin"
    ); then
        ok "promote_file в режиме ${mode}"
    else
        bad "promote_file в режиме ${mode}"
    fi
done

# Модели на контейнерном диске без явного разрешения — это FATAL, а не тихая
# загрузка 40 ГБ в контейнер (проверяем только если есть путь на той же ФС, что /)
if [[ -n "$neg" ]] && [[ "$(stat -c %d "$neg")" == "$(stat -c %d /)" ]]; then
    set +e
    PATH="${BIN}:$PATH" HF_TOKEN="" ENCODER=int8 MODEL_ROOT="${neg}/models" STATE_ROOT="$STATE" \
        LORA_DIR="$LORAS" COMFYUI="$COMFY" bash setup.sh >"${tmp}/setup3.log" 2>&1
    rc3=$?
    set -e
    if ((rc3 != 0)) && grep -q "лежит на контейнерном диске" "${tmp}/setup3.log"; then
        ok "модели на контейнерном диске отвергаются"
    else
        bad "нет отказа при MODEL_ROOT на контейнерном диске (rc=$rc3)"
    fi
else
    skip "проверка контейнерного диска (нет пути на одной ФС с /)"
fi

# FILEBROWSER=1 без пароля — это FATAL, а не открытый файловый менеджер по прокси-URL
set +e
PATH="${BIN}:$PATH" HF_TOKEN="" ENCODER=int8 ALLOW_CONTAINER_DISK=1 MODEL_ROOT="$MODELS" STATE_ROOT="$STATE" \
    LORA_DIR="$LORAS" COMFYUI="$COMFY" FILEBROWSER=1 FILEBROWSER_PASSWORD="" bash setup.sh >"${tmp}/setup4.log" 2>&1
rc4=$?
set -e
if ((rc4 != 0)) && grep -q "FILEBROWSER_PASSWORD" "${tmp}/setup4.log"; then
    ok "FileBrowser без пароля отвергается"
else
    bad "FileBrowser стартует без пароля (rc=$rc4)"
fi

if ((fail > 0)); then
    printf '\nпровалено проверок: %d\n' "$fail"
    exit 1
fi
printf '\nдымовой прогон прошёл\n'
