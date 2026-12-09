#!/usr/bin/env bash
# Загрузка по манифесту: resume, проверка размера и sha256, атомарная замена.
#
# Почему не `wget -c -O <готовый файл>`: -c дополнил бы существующий файл с его
# текущей длины, и при другом источнике получилась бы склейка двух моделей.
# Здесь всегда пишем в <dest>.part, проверяем байты и хэш, и только потом
# переименовываем поверх.
#
# shellcheck shell=bash

HF_RESOLVE="${HF_RESOLVE:-https://huggingface.co}"

_http_probe() {
    local url="$1"
    if [[ -n "${HF_TOKEN:-}" ]]; then
        curl -sS -I -L -o /dev/null -w '%{http_code}' \
            -H "Authorization: Bearer ${HF_TOKEN}" "$url" 2>/dev/null || true
    else
        curl -sS -I -L -o /dev/null -w '%{http_code}' "$url" 2>/dev/null || true
    fi
}

_curl_fetch() {
    local url="$1" part="$2"
    local -a args=(
        --fail --location
        --retry 5 --retry-delay 5 --retry-all-errors
        --connect-timeout 20
        --speed-time 180 --speed-limit 4096
        --continue-at - --output "$part"
    )
    if [[ -t 2 ]]; then
        args+=(--progress-bar)
    else
        args+=(--silent --show-error)
    fi
    if [[ -n "${HF_TOKEN:-}" ]]; then
        args+=(--header "Authorization: Bearer ${HF_TOKEN}")
    fi
    curl "${args[@]}" "$url"
}

# Файл считается готовым, только если сходятся размер и маркер с sha256.
# Хэшировать 21 ГБ на каждом старте пода бессмысленно: маркер пишется один раз
# после успешной проверки, дальше сверяется только размер.
verified_ok() {
    local dest="$1" bytes="$2" sha="$3"
    [[ -f "$dest" ]] || return 1
    [[ "$(file_size "$dest")" == "$bytes" ]] || return 1
    [[ -f "${dest}.verified" ]] || return 1
    [[ "$(tr -d '[:space:]' < "${dest}.verified")" == "$sha" ]] || return 1
    return 0
}

sha256_of() { sha256sum "$1" | awk '{print $1}'; }

# Перенос .part на целевое имя. На локальном диске и network volume это rename —
# мгновенно. На объектном хранилище (global volume) rename не поддерживается,
# поэтому копируем и удаляем источник. Атомарность нам не нужна: ComfyUI
# стартует только после проверки и переноса, читателей в этот момент нет.
promote_file() {
    local src="$1" dst="$2"
    if [[ "${MOVE_MODE:-rename}" == "rename" ]] && mv -f -- "$src" "$dst" 2>/dev/null; then
        return 0
    fi
    log "rename недоступен, копирую $(basename "$src") ($(human_size "$(file_size "$src")")) — это дольше"
    if ! cp -f -- "$src" "$dst"; then
        rm -f -- "$dst"
        return 1
    fi
    sync
    rm -f -- "$src"
}

download_one() {
    local repo="$1" src="$2" dest="$3" bytes="$4" sha="$5"
    local url="${HF_RESOLVE}/${repo}/resolve/main/${src}"
    local part="${dest}.part" attempt code got actual

    if verified_ok "$dest" "$bytes" "$sha"; then
        log "готово: $(basename "$dest") ($(human_size "$bytes"))"
        return 0
    fi

    mkdir -p "$(dirname "$dest")"

    # Прошлый запуск мог успеть скачать файл, но не дойти до переноса. Тогда сеть не нужна.
    if [[ -f "$part" && "$(file_size "$part")" == "$bytes" ]]; then
        log "частичный $(basename "$part") уже нужного размера, проверяю хэш"
        if [[ "$(sha256_of "$part")" == "$sha" ]] && promote_file "$part" "$dest"; then
            printf '%s\n' "$sha" >"${dest}.verified"
            log "проверено: $(basename "$dest")"
            return 0
        fi
        warn "проверка или перенос не удались, качаю заново"
        rm -f "$part"
    fi

    if [[ -f "$part" ]]; then
        log "продолжаю $(basename "$part") с $(human_size "$(file_size "$part")")"
    fi

    for attempt in 1 2; do
        if [[ "$attempt" == 2 ]]; then
            warn "вторая попытка: качаю $(basename "$dest") с нуля"
            rm -f "$part"
        fi

        log "качаю $(basename "$dest") ($(human_size "$bytes")) -> $dest"
        if ! _curl_fetch "$url" "$part"; then
            code="$(_http_probe "$url")"
            case "$code" in
                401 | 403)
                    die "HF отдал $code для ${repo}. Проверь HF_TOKEN и что лицензия модели принята (Agree and Access)."
                    ;;
                404)
                    die "HF отдал 404 для ${url}: файл переименован или удалён. Правь lib/manifest.tsv."
                    ;;
                416)
                    # Частичный файл уже полного размера: curl отказался добавлять байты.
                    log "файл уже полного размера (416), перехожу к проверке"
                    ;;
                *)
                    warn "curl не докачал $(basename "$part") (http=${code:-нет ответа}), проверяю размер"
                    ;;
            esac
        fi

        got="$(file_size "$part")"
        if [[ "$got" != "$bytes" ]]; then
            warn "размер не совпал: $(human_size "$got") вместо $(human_size "$bytes")"
            continue
        fi

        log "считаю sha256 ($(human_size "$bytes"))..."
        actual="$(sha256_of "$part")"
        if [[ "$actual" != "$sha" ]]; then
            warn "sha256 не совпал: $actual вместо $sha"
            continue
        fi

        if ! promote_file "$part" "$dest"; then
            warn "не удалось перенести $(basename "$part") на место"
            continue
        fi
        printf '%s\n' "$sha" >"${dest}.verified"
        log "проверено: $(basename "$dest")"
        return 0
    done

    die "не смог получить ${src} (см. предупреждения выше)"
}

# Отбирает строки манифеста под текущие ENCODER/PROMPT_ENHANCER.
manifest_select() {
    local manifest="$1"
    awk -F'|' -v enc="${ENCODER:-int8}" -v enh="${PROMPT_ENHANCER:-1}" '
        /^[[:space:]]*#/ { next }
        NF < 6          { next }
        $1 == "always" || $1 == enc || ($1 == "enhancer" && enh == "1") { print }
    ' "$manifest"
}

# Global volume — объектное хранилище с eventual consistency: файл, записанный в
# прошлой сессии, может не появиться в листинге сразу. Если маркер .verified есть,
# а самого файла не видно, ждём, а не качаем 40 ГБ заново.
wait_for_models_visible() {
    local manifest="$1" attempt missing_but_marked profile repo src dest bytes sha
    for attempt in 1 2 3; do
        missing_but_marked=0
        while IFS='|' read -r profile repo src dest bytes sha; do
            [[ -z "${dest:-}" ]] && continue
            [[ -f "${MODEL_ROOT}/${dest}.verified" ]] || continue
            [[ -f "${MODEL_ROOT}/${dest}" ]] && continue
            missing_but_marked=1
        done < <(manifest_select "$manifest")
        ((missing_but_marked)) || return 0
        warn "маркер .verified есть, файла не видно (том ещё не отдал листинг) — жду 5 с, попытка ${attempt}/3"
        sleep 5
    done
}

# Сколько байт ещё нужно скачать (для проверки свободного места до загрузки).
manifest_missing_bytes() {
    local manifest="$1" total=0 profile repo src dest bytes sha
    while IFS='|' read -r profile repo src dest bytes sha; do
        [[ -z "${dest:-}" ]] && continue
        verified_ok "${MODEL_ROOT}/${dest}" "$bytes" "$sha" || total=$((total + bytes))
    done < <(manifest_select "$manifest")
    printf '%s' "$total"
}

download_manifest() {
    local manifest="$1" profile repo src dest bytes sha
    while IFS='|' read -r profile repo src dest bytes sha; do
        [[ -z "${dest:-}" ]] && continue
        download_one "$repo" "$src" "${MODEL_ROOT}/${dest}" "$bytes" "$sha"
    done < <(manifest_select "$manifest")
}
