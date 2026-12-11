#!/usr/bin/env bash
# LTX-2.5 на RunPod: проверки -> докачка моделей -> запуск ComfyUI.
#
# Запускается как Container Start Command шаблона RunPod. Всё идемпотентно:
# повторный старт пода ничего не качает и не ломает уже сделанные правки.
set -Eeuo pipefail

HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "${HERE}/lib/common.sh"
# shellcheck source=lib/preflight.sh
source "${HERE}/lib/preflight.sh"
# shellcheck source=lib/download.sh
source "${HERE}/lib/download.sh"

MODEL_ROOT="${MODEL_ROOT:-}"
STATE_ROOT="${STATE_ROOT:-/workspace/comfy}"
LORA_DIR="${LORA_DIR:-/workspace/loras}"
LORA_NAME="${LORA_NAME:-}"
ENCODER="${ENCODER:-int8}"
PROMPT_ENHANCER="${PROMPT_ENHANCER:-1}"
RESERVE_VRAM="${RESERVE_VRAM:-1.5}"
PORT="${PORT:-8188}"
HF_TOKEN="${HF_TOKEN:-}"
MOVE_MODE="${MOVE_MODE:-auto}"
FILEBROWSER="${FILEBROWSER:-0}"
FILEBROWSER_PASSWORD="${FILEBROWSER_PASSWORD:-}"
COMFY_AUTH="${COMFY_AUTH:-}"
COMFY_BIND="${COMFY_BIND:-0.0.0.0}"

export MODEL_ROOT STATE_ROOT LORA_DIR LORA_NAME HF_TOKEN MOVE_MODE

case "$ENCODER" in
    int8 | bf16) ;;
    *) die "ENCODER должен быть int8 или bf16, получено '${ENCODER}'" ;;
esac
case "$PROMPT_ENHANCER" in
    0 | 1) ;;
    *) die "PROMPT_ENHANCER должен быть 0 или 1, получено '${PROMPT_ENHANCER}'" ;;
esac
case "$FILEBROWSER" in
    0 | 1) ;;
    *) die "FILEBROWSER должен быть 0 или 1, получено '${FILEBROWSER}'" ;;
esac

[[ "$STATE_ROOT" = /* ]] || die "STATE_ROOT должен быть абсолютным путём: '${STATE_ROOT}'"
[[ "$LORA_DIR" = /* ]] || die "LORA_DIR должен быть абсолютным путём: '${LORA_DIR}'"

resolve_model_root
log "состояние: ${STATE_ROOT}"
log "энкодер: ${ENCODER}, prompt enhancer: ${PROMPT_ENHANCER}"

COMFYUI="$(find_comfyui)"
PY="$(find_python "$COMFYUI")"
log "ComfyUI: ${COMFYUI}"
log "python:  ${PY}"

check_ltx_nodes "$COMFYUI"
check_cuda "$PY"
check_gpu

ensure_layout
probe_move_mode
maybe_start_sshd
maybe_start_filebrowser

# С паролем ComfyUI уходит на loopback, а наружу смотрит nginx на PORT.
if [[ -n "$COMFY_AUTH" ]]; then
    start_comfy_auth_proxy
    COMFY_LISTEN=127.0.0.1
    COMFY_PORT=$((PORT + 1))
else
    COMFY_LISTEN="$COMFY_BIND"
    COMFY_PORT="$PORT"
fi
start_reverse_tunnel "$COMFY_PORT"

wait_for_models_visible "${HERE}/lib/manifest.tsv"
missing="$(manifest_missing_bytes "${HERE}/lib/manifest.tsv")"
if ((missing > 0)) && [[ -z "$HF_TOKEN" ]]; then
    die "нужно скачать $(human_size "$missing"), а HF_TOKEN пуст. Сделай read-токен на huggingface.com/settings/tokens и прими лицензию на huggingface.co/Lightricks/LTX-2.5"
fi
check_disk "$missing"

warn_baked_duplicates "$COMFYUI"
write_extra_paths
render_workflows
download_manifest "${HERE}/lib/manifest.tsv"

log "запускаю ComfyUI на ${COMFY_LISTEN}:${COMFY_PORT}"
cd "$COMFYUI"
exec "$PY" main.py \
    --listen "$COMFY_LISTEN" \
    --port "$COMFY_PORT" \
    --disable-auto-launch \
    --enable-cors-header \
    --extra-model-paths-config "${STATE_ROOT}/extra_model_paths.yaml" \
    --output-directory "${STATE_ROOT}/output" \
    --input-directory "${STATE_ROOT}/input" \
    --temp-directory "${STATE_ROOT}/temp" \
    --user-directory "${STATE_ROOT}/user" \
    --reserve-vram "$RESERVE_VRAM"
