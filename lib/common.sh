#!/usr/bin/env bash
# Общие помощники: логи, фатальные ошибки, форматирование размеров.
# Подключается из setup.sh: source lib/common.sh
# shellcheck shell=bash

LOG_TAG="${LOG_TAG:-setup}"

log()  { printf '%s [%s] %s\n' "$(date -u +%H:%M:%S)" "$LOG_TAG" "$*" >&2; }
warn() { printf '%s [%s] WARN: %s\n' "$(date -u +%H:%M:%S)" "$LOG_TAG" "$*" >&2; }
die()  { printf '%s [%s] FATAL: %s\n' "$(date -u +%H:%M:%S)" "$LOG_TAG" "$*" >&2; exit 1; }

have() { command -v "$1" >/dev/null 2>&1; }

file_size() { stat -c%s "$1" 2>/dev/null || printf '0'; }

human_size() {
    awk -v b="${1:-0}" 'BEGIN {
        split("B KiB MiB GiB TiB", u, " ")
        i = 1
        while (b >= 1024 && i < 5) { b /= 1024; i++ }
        printf (i == 1 ? "%.0f %s" : "%.2f %s"), b, u[i]
    }'
}

# Имя файла текстового энкодера для текущего профиля. Держим в одном месте:
# его подставляет setup.sh в воркфлоу (плейсхолдер {{TEXT_ENCODER}}).
encoder_filename() {
    case "${ENCODER:-int8}" in
        int8) printf 'gemma4-12b-uncensored-heretic-dnn-int8convrot.safetensors' ;;
        bf16) printf 'gemma4-12b-uncensored-heretic-dnn-bf16.safetensors' ;;
        *)    die "ENCODER должен быть int8 или bf16, получено '${ENCODER:-}'" ;;
    esac
}
