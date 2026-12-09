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

MODEL_ROOT="${MODEL_ROOT:-/workspace/models}"
STATE_ROOT="${STATE_ROOT:-/workspace/comfy}"
ENCODER="${ENCODER:-int8}"
PROMPT_ENHANCER="${PROMPT_ENHANCER:-1}"
RESERVE_VRAM="${RESERVE_VRAM:-1.5}"
PORT="${PORT:-8188}"
HF_TOKEN="${HF_TOKEN:-}"
MOVE_MODE="${MOVE_MODE:-auto}"

export MODEL_ROOT STATE_ROOT HF_TOKEN MOVE_MODE

case "$ENCODER" in
    int8 | bf16) ;;
    *) die "ENCODER должен быть int8 или bf16, получено '${ENCODER}'" ;;
esac
case "$PROMPT_ENHANCER" in
    0 | 1) ;;
    *) die "PROMPT_ENHANCER должен быть 0 или 1, получено '${PROMPT_ENHANCER}'" ;;
esac

[[ "$MODEL_ROOT" = /* ]] || die "MODEL_ROOT должен быть абсолютным путём: '${MODEL_ROOT}'"
[[ "$STATE_ROOT" = /* ]] || die "STATE_ROOT должен быть абсолютным путём: '${STATE_ROOT}'"

log "модели: ${MODEL_ROOT}"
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
check_model_mount
probe_move_mode
maybe_start_sshd

missing="$(manifest_missing_bytes "${HERE}/lib/manifest.tsv")"
if ((missing > 0)) && [[ -z "$HF_TOKEN" ]]; then
    die "нужно скачать $(human_size "$missing"), а HF_TOKEN пуст. Сделай read-токен на huggingface.com/settings/tokens и прими лицензию на huggingface.co/Lightricks/LTX-2.5"
fi
check_disk "$missing"

warn_baked_duplicates "$COMFYUI"
write_extra_paths
render_workflows
download_manifest "${HERE}/lib/manifest.tsv"

log "запускаю ComfyUI на 0.0.0.0:${PORT}"
cd "$COMFYUI"
exec "$PY" main.py \
    --listen 0.0.0.0 \
    --port "$PORT" \
    --disable-auto-launch \
    --extra-model-paths-config "${STATE_ROOT}/extra_model_paths.yaml" \
    --output-directory "${STATE_ROOT}/output" \
    --input-directory "${STATE_ROOT}/input" \
    --temp-directory "${STATE_ROOT}/temp" \
    --user-directory "${STATE_ROOT}/user" \
    --reserve-vram "$RESERVE_VRAM"
