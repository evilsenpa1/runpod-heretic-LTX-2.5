#!/usr/bin/env bash
# Предполётные проверки окружения: ComfyUI, python, CUDA, LTX-ноды, GPU, место.
# Ничего не качает и не меняет — только проверяет и падает с понятным текстом.
# shellcheck shell=bash

find_comfyui() {
    if [[ -n "${COMFYUI:-}" ]]; then
        [[ -f "${COMFYUI}/main.py" ]] || die "COMFYUI=${COMFYUI}, но там нет main.py"
        printf '%s' "$COMFYUI"
        return 0
    fi

    local c
    for c in \
        /opt/comfyui-baked \
        /workspace/runpod-slim/ComfyUI \
        /workspace/ComfyUI \
        /opt/ComfyUI \
        /opt/comfyui \
        /ComfyUI; do
        if [[ -f "${c}/main.py" ]]; then
            printf '%s' "$c"
            return 0
        fi
    done

    # Последняя попытка: ищем каталог, где рядом с main.py лежит comfy/cli_args.py.
    local found
    found="$(find /opt /workspace -maxdepth 4 -type f -name main.py 2>/dev/null \
        | while read -r m; do d="$(dirname "$m")"; [[ -f "${d}/comfy/cli_args.py" ]] && { printf '%s' "$d"; break; }; done)"
    if [[ -n "$found" ]]; then
        warn "ComfyUI найден поиском: $found (передай COMFYUI=... чтобы зафиксировать)"
        printf '%s' "$found"
        return 0
    fi

    die "не нашёл ComfyUI (main.py). Образ не тот? Задай COMFYUI=/путь/к/ComfyUI."
}

find_python() {
    local c="$1" p
    # Порядок: сначала venv образа (в разных версиях он в разных местах), потом
    # системный python. Кандидат принимается только если в нём есть torch и
    # safetensors — иначе ComfyUI упадёт на импорте уже после загрузки 42 ГБ.
    local -a candidates=(
        "${c}/.venv-cu128/bin/python"
        "${c}/.venv/bin/python"
        "${c}/venv/bin/python"
        "/workspace/runpod-slim/.venv-cu128/bin/python"
        "/opt/venv/bin/python"
        "python3"
    )

    for p in "${candidates[@]}"; do
        if [[ "$p" == "python3" ]]; then
            have python3 || continue
        else
            [[ -x "$p" ]] || continue
        fi
        if "$p" -c 'import torch, safetensors' >/dev/null 2>&1; then
            printf '%s' "$p"
            return 0
        fi
        warn "кандидат ${p} не подошёл: нет torch и/или safetensors"
    done

    die "не нашёл python с torch и safetensors. Образ не тот? Ожидался comfyuiv0.35.0 (runpod/comfyui)."
}

check_cuda() {
    local py="$1" out
    if out="$("$py" - <<'PY'
import sys

try:
    import torch
except Exception as exc:  # noqa: BLE001 - сообщение нужнее трассы
    print(f"torch не импортируется: {exc}", file=sys.stderr)
    sys.exit(1)

print(
    f"torch {torch.__version__}, cuda {torch.version.cuda}, "
    f"device {torch.cuda.get_device_name(0) if torch.cuda.is_available() else 'нет'}"
)
sys.exit(0 if torch.cuda.is_available() else 1)
PY
    )"; then
        log "$out"
    else
        die "${out:-torch не видит CUDA: образ сломан или GPU не проброшен}"
    fi
}

# LTX-2.5 воркфлоу требуют узел LTXVDualCFGGuider, он появился в ComfyUI 0.35.0.
# Проверяем не версию из файла (в образе он генерируется сборкой и может быть
# пустым), а наличие класса в исходниках — это ровно то, что важно.
check_ltx_nodes() {
    local c="$1"
    local f="${c}/comfy_extras/nodes_lt.py"
    [[ -f "$f" ]] || die "нет ${f}: это не та сборка ComfyUI"
    if ! grep -q "LTXVDualCFGGuider" "$f"; then
        die "ComfyUI старше 0.35.0 (в nodes_lt.py нет LTXVDualCFGGuider) — воркфлоу LTX-2.5 не откроются. Нужен образ с comfyuiv0.35.0 или новее."
    fi
    log "ноды LTX-2.5 на месте"
}

check_gpu() {
    if ! have nvidia-smi; then
        warn "nvidia-smi не найден, проверку VRAM пропускаю"
        return 0
    fi
    local mb
    mb="$(nvidia-smi --query-gpu=memory.total --format=csv,noheader,nounits 2>/dev/null | head -n1 | tr -d ' ')"
    if [[ -z "$mb" ]]; then
        warn "nvidia-smi не отдал объём VRAM"
        return 0
    fi
    log "GPU: $(nvidia-smi --query-gpu=name --format=csv,noheader 2>/dev/null | head -n1), $(human_size $((mb * 1024 * 1024))) VRAM"

    if ((mb < 24000)); then
        die "меньше 24 ГБ VRAM: int8-трансформер (21.5 ГБ) с энкодером сюда не влезет. Нужен 48 ГБ (или GGUF-путь, который этот репозиторий не собирает)."
    fi
    if ((mb < 44000)); then
        warn "меньше 44 ГБ VRAM: поедет с офлоадом, медленно и с риском OOM на длинных клипах"
    fi
}

check_disk() {
    local need="$1" avail_kb need_kb
    ((need > 0)) || return 0
    avail_kb="$(df -Pk "$MODEL_ROOT" 2>/dev/null | awk 'NR==2 {print $4}')"
    # df на объектном хранилище (global volume) может не знать про квоту и
    # вернуть 0 или мусор. Тогда честнее пропустить проверку, чем падать зря.
    if [[ ! "${avail_kb:-}" =~ ^[0-9]+$ ]] || ((avail_kb == 0)); then
        warn "df не сообщил свободное место для ${MODEL_ROOT} (объектное хранилище?) — проверку места пропускаю"
        return 0
    fi
    need_kb=$((need / 1024 + 2097152)) # +2 ГиБ на .part-файлы и мелочи
    if ((avail_kb < need_kb)); then
        die "на ${MODEL_ROOT} не хватает места: нужно $(human_size $((need_kb * 1024))), свободно $(human_size $((avail_kb * 1024)))"
    fi
    log "место: нужно $(human_size "$need"), свободно $(human_size $((avail_kb * 1024)))"
}

# Global volume — объектное хранилище: rename там не поддерживается. Проверяем
# один раз на старте и выбираем способ переноса, чтобы не узнать это на 21 ГБ.
probe_move_mode() {
    local f="${MODEL_ROOT}/.move-probe.$$" t="${MODEL_ROOT}/.move-probe.$$.2"

    case "${MOVE_MODE:-auto}" in
        rename | copy)
            log "перенос файлов: ${MOVE_MODE} (задано вручную)"
            return 0
            ;;
        auto) ;;
        *) die "MOVE_MODE должен быть auto, rename или copy, получено '${MOVE_MODE}'" ;;
    esac

    : >"$f" 2>/dev/null || die "нет доступа на запись в ${MODEL_ROOT}"

    if mv -f -- "$f" "$t" 2>/dev/null; then
        rm -f -- "$t"
        MOVE_MODE=rename
        log "rename на ${MODEL_ROOT}: работает, перенос мгновенный"
    else
        rm -f -- "$f" "$t"
        MOVE_MODE=copy
        warn "rename на ${MODEL_ROOT} не работает (объектное хранилище, например global volume) — каждый файл будет копироваться после проверки, загрузка станет дольше один раз"
    fi
}

ensure_layout() {
    mkdir -p \
        "${MODEL_ROOT}"/{checkpoints,diffusion_models,text_encoders,vae,loras,latent_upscale_models,model_patches,upscale_models,audio_encoders} \
        "${STATE_ROOT}"/{output,input,temp,user/default/workflows}
}

# SSH. Мы не запускаем /start.sh образа, поэтому sshd сам не поднимется, а значит
# не будет ни SSH, ни Web Terminal для отладки. Если в шаблоне включён
# "SSH terminal access", Runpod кладёт публичный ключ в PUBLIC_KEY — поднимаем sshd
# сами. Без PUBLIC_KEY ничего не делаем и ничего не открываем.
maybe_start_sshd() {
    [[ -n "${PUBLIC_KEY:-}" ]] || return 0

    local sshd_bin=""
    for sshd_bin in /usr/sbin/sshd /usr/bin/sshd; do
        [[ -x "$sshd_bin" ]] && break
        sshd_bin=""
    done
    if [[ -z "$sshd_bin" ]]; then
        warn "SSH включён в шаблоне, но sshd в образе не найден"
        return 0
    fi

    mkdir -p /root/.ssh /run/sshd
    chmod 700 /root/.ssh
    printf '%s\n' "$PUBLIC_KEY" >/root/.ssh/authorized_keys
    chmod 600 /root/.ssh/authorized_keys
    ssh-keygen -A >/dev/null 2>&1 || true

    if "$sshd_bin" 2>/dev/null; then
        log "sshd запущен (ключ из PUBLIC_KEY), порт 22"
    else
        warn "sshd не стартовал — отладка останется только по логам"
    fi
}

device_of() { stat -c %d "$1" 2>/dev/null || printf 'x'; }

# MODEL_ROOT: если не задан — берём первый примонтированный том. Если задан, но
# лежит на контейнерном диске — это ошибка, а не предупреждение: иначе 40 ГБ
# молча уедут в контейнер и пропадут при остановке пода.
resolve_model_root() {
    local root_dev
    root_dev="$(device_of /)"

    if [[ -z "${MODEL_ROOT:-}" ]]; then
        local cand parent
        for cand in /workspace-global/models /workspace/models; do
            parent="${cand%/models}"
            [[ -d "$parent" ]] || continue
            if [[ "$(device_of "$parent")" != "$root_dev" ]]; then
                MODEL_ROOT="$cand"
                log "MODEL_ROOT не задан, беру ${MODEL_ROOT} (том примонтирован)"
                break
            fi
        done
        [[ -n "${MODEL_ROOT:-}" ]] || die "не вижу примонтированного тома для моделей. Примонтируй global volume в /workspace-global (mount path задаётся при деплое) или задай MODEL_ROOT явно."
    fi

    mkdir -p "$MODEL_ROOT" || die "не могу создать ${MODEL_ROOT}"

    if [[ "$(device_of "$MODEL_ROOT")" == "$root_dev" ]]; then
        if [[ "${ALLOW_CONTAINER_DISK:-0}" == "1" ]]; then
            warn "MODEL_ROOT на контейнерном диске (ALLOW_CONTAINER_DISK=1): модели пропадут при Stop"
            return 0
        fi
        die "${MODEL_ROOT} лежит на контейнерном диске, а не на томе — 39.8 GiB уйдут в никуда и исчезнут при остановке пода. Примонтируй global volume в /workspace-global. Если так и задумано — ALLOW_CONTAINER_DISK=1."
    fi

    log "модели: ${MODEL_ROOT} (том на месте)"
}

# Модели лежат на volume, код ComfyUI остаётся в образе — версия не дрейфует,
# бут занимает секунды. is_default: true ставит наш путь первым в поиске.
write_extra_paths() {
    local f="${STATE_ROOT}/extra_model_paths.yaml"
    cat >"$f" <<YAML
# Сгенерировано setup.sh. Не редактировать: перезапишется при старте.
ltx25:
  base_path: ${MODEL_ROOT}
  is_default: true
  checkpoints: checkpoints
  diffusion_models: diffusion_models
  text_encoders: text_encoders
  vae: vae
  loras: loras
  latent_upscale_models: latent_upscale_models
  model_patches: model_patches
  upscale_models: upscale_models
  audio_encoders: audio_encoders
  clip_vision: clip_vision
  embeddings: embeddings
  controlnet: controlnet
YAML
    log "конфиг путей: $f"
}

# В образе могут лежать свои модели с теми же именами: тогда в списках ComfyUI
# будет два одинаковых пункта. Не ломает, но путает — предупреждаем.
warn_baked_duplicates() {
    local comfy="$1" profile repo src dest bytes sha
    while IFS='|' read -r profile repo src dest bytes sha; do
        [[ -z "${dest:-}" ]] && continue
        if [[ -f "${comfy}/models/${dest}" ]]; then
            warn "в образе уже есть models/${dest} — в списке будет два пункта с этим именем"
        fi
    done < <(manifest_select "${HERE}/lib/manifest.tsv")
}

# Адрес файла энкодера для текущего профиля — подставляется в метаданные
# properties.models, чтобы кнопка "download missing model" вела на нужный файл,
# а не на gated-репозиторий Lightricks с чужим именем (там был бы 404).
encoder_url() {
    local row repo src
    row="$(awk -F'|' -v enc="${ENCODER:-int8}" '
        /^[[:space:]]*#/ { next }
        $1 == enc        { print $2 "|" $3; exit }
    ' "${HERE}/lib/manifest.tsv")"
    repo="${row%%|*}"
    src="${row##*|}"
    [[ -n "$repo" && -n "$src" ]] || die "в манифесте нет строки профиля '${ENCODER}'"
    printf '%s/%s/resolve/main/%s' "${HF_RESOLVE:-https://huggingface.co}" "$repo" "$src"
}

# Воркфлоу хранятся в репозитории с плейсхолдерами {{TEXT_ENCODER}} /
# {{TEXT_ENCODER_URL}}: так профиль int8/bf16 выбирается при старте, а не правкой
# JSON руками. Копируем в user-directory на volume, существующие файлы не
# перезаписываем — там могут быть правки пользователя.
render_workflows() {
    local dst="${STATE_ROOT}/user/default/workflows"
    local enc enc_url f base out
    enc="$(encoder_filename)"
    enc_url="$(encoder_url)"
    mkdir -p "$dst"

    for f in "${HERE}"/workflows/*.json; do
        [[ -f "$f" ]] || continue
        base="$(basename "$f")"
        out="${dst}/${base}"
        if [[ -f "$out" ]]; then
            log "воркфлоу ${base} уже есть на volume, не трогаю"
            continue
        fi
        sed -e "s|{{TEXT_ENCODER_URL}}|${enc_url}|g" -e "s|{{TEXT_ENCODER}}|${enc}|g" "$f" >"${out}.tmp"
        python3 -c 'import json,sys; json.load(open(sys.argv[1]))' "${out}.tmp" \
            || die "отрендеренный ${base} — невалидный JSON"
        if grep -q '{{TEXT_ENCODER' "${out}.tmp"; then
            rm -f "${out}.tmp"
            die "в ${base} остался неразвёрнутый плейсхолдер {{TEXT_ENCODER...}}"
        fi
        mv "${out}.tmp" "$out"
        log "воркфлоу ${base} -> ${out}"
    done
}
