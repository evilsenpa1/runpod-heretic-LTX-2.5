#!/usr/bin/env bash
# Офлайн-проверки: синтаксис, манифест, воркфлоу, рендер, утечка секретов.
# Не требует GPU и сети. Запуск: tests/dry-run.sh
set -Eeuo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."
MANIFEST="lib/manifest.tsv"
fail=0

ok() { printf 'ok    %s\n' "$*"; }
bad() {
    printf 'FAIL  %s\n' "$*"
    fail=$((fail + 1))
}
skip() { printf 'skip  %s\n' "$*"; }

human() {
    awk -v b="$1" 'BEGIN {
        split("B KiB MiB GiB TiB", u, " "); i = 1
        while (b >= 1024 && i < 5) { b /= 1024; i++ }
        printf (i == 1 ? "%.0f %s" : "%.2f %s"), b, u[i]
    }'
}

# 1. Синтаксис всех скриптов
for f in setup.sh lib/*.sh tests/*.sh; do
    if bash -n "$f" 2>/dev/null; then ok "bash -n $f"; else bad "bash -n $f"; fi
done

# 2. shellcheck, если установлен
if command -v shellcheck >/dev/null 2>&1; then
    if shellcheck -x -S warning setup.sh lib/*.sh tests/*.sh; then
        ok "shellcheck"
    else
        bad "shellcheck"
    fi
else
    skip "shellcheck не установлен"
fi

# 3. Манифест: формат, профили, размеры, хэши, отсутствие пробелов и дублей
if awk -F'|' '
    /^[[:space:]]*#/ { next }
    NF != 6 {
        printf "      строка %d: ожидалось 6 полей, получено %d\n", NR, NF
        err = 1
        next
    }
    $1 !~ /^(always|int8|bf16|enhancer)$/ {
        printf "      строка %d: неизвестный профиль %s\n", NR, $1
        err = 1
    }
    $5 !~ /^[0-9]+$/ {
        printf "      строка %d: размер не число: %s\n", NR, $5
        err = 1
    }
    $6 !~ /^[0-9a-f]{64}$/ {
        printf "      строка %d: sha256 не 64 hex-символа\n", NR
        err = 1
    }
    $3 ~ / / {
        printf "      строка %d: пробел в URL-пути (нужен %%20)\n", NR
        err = 1
    }
    $4 ~ / / {
        printf "      строка %d: пробел в назначении\n", NR
        err = 1
    }
    {
        if (seen[$4]++) {
            printf "      строка %d: дубль назначения %s\n", NR, $4
            err = 1
        }
    }
    END { exit err ? 1 : 0 }
' "$MANIFEST"; then
    ok "манифест: формат и уникальность"
else
    bad "манифест: формат и уникальность"
fi

# 4. Суммарные размеры профилей (справочно + защита от случайного «0»)
for prof in int8 bf16; do
    total="$(awk -F'|' -v p="$prof" '
        /^[[:space:]]*#/ { next }
        NF != 6        { next }
        $1 == "always" || $1 == p || $1 == "enhancer" { s += $5 }
        END { print s + 0 }
    ' "$MANIFEST")"
    if ((total > 20000000000)); then
        ok "манифест: профиль ${prof} = $(human "$total")"
    else
        bad "манифест: профиль ${prof} подозрительно мал ($(human "$total"))"
    fi
done

# 5. Воркфлоу: валидный JSON, заголовок, нет официального имени, ровно один наш энкодер
for wf in workflows/*.json; do
    if python3 - "$wf" <<'PY'
import json
import sys

path = sys.argv[1]
data = json.load(open(path, encoding="utf-8"))
raw = json.dumps(data, ensure_ascii=False)

errors = []
if not data.get("name"):
    errors.append("нет заголовка name")

if "gemma4-12b-with-proj-ltx-2.5" in raw:
    errors.append("осталась ссылка на официальный энкодер")

def clip_loaders(nodes):
    return [n for n in nodes if n.get("type") == "CLIPLoader"]

subgraphs = (data.get("definitions") or {}).get("subgraphs") or []
loaders = [n for sg in subgraphs for n in clip_loaders(sg.get("nodes") or [])]

main = [n for n in loaders if "{{TEXT_ENCODER}}" in (n.get("widgets_values") or [])]
enh = [n for n in loaders if "gemma4_e2b_it_int8_convrot.safetensors" in (n.get("widgets_values") or [])]

if len(main) != 1:
    errors.append(f"CLIPLoader с нашим энкодером: {len(main)}, ожидался 1")
if len(enh) != 1:
    errors.append(f"CLIPLoader с prompt enhancer: {len(enh)}, ожидался 1")
if raw.count("{{TEXT_ENCODER_URL}}") < 1:
    errors.append("нет ни одного URL-плейсхолдера {{TEXT_ENCODER_URL}}")

for e in errors:
    print(f"      {e}", file=sys.stderr)
sys.exit(1 if errors else 0)
PY
    then
        ok "воркфлоу $(basename "$wf")"
    else
        bad "воркфлоу $(basename "$wf")"
    fi
done

# 6. Рендер: подстановка под профиль int8, без остатков плейсхолдеров
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

enc="$(source lib/common.sh && ENCODER=int8 encoder_filename)"
enc_url="https://huggingface.co/example/repo/resolve/main/encoder.safetensors"

for wf in workflows/*.json; do
    out="${tmp}/$(basename "$wf")"
    sed -e "s|{{TEXT_ENCODER_URL}}|${enc_url}|g" -e "s|{{TEXT_ENCODER}}|${enc}|g" "$wf" >"$out"
    if grep -q '{{TEXT_ENCODER' "$out"; then
        bad "рендер: остались плейсхолдеры в $(basename "$wf")"
        continue
    fi
    if python3 -c '
import json, sys
data = json.load(open(sys.argv[1], encoding="utf-8"))
raw = json.dumps(data)
assert "heretic-dnn-int8convrot" in raw, "энкодер не подставился в widgets_values"
assert "{{" not in raw, "остались фигурные плейсхолдеры"
' "$out"; then
        ok "рендер $(basename "$wf")"
    else
        bad "рендер $(basename "$wf")"
    fi
done

# 6b. LoRA-вариант: узел вставляется внутрь сабграфа, исходник не меняется
if python3 -c 'compile(open("lib/lora_workflow.py", encoding="utf-8").read(), "lib/lora_workflow.py", "exec")'; then
    ok "python: lib/lora_workflow.py"
else
    bad "python: lib/lora_workflow.py"
fi

for wf in workflows/*.json; do
    src="${tmp}/$(basename "$wf")"
    out="${tmp}/lora-$(basename "$wf")"
    if python3 lib/lora_workflow.py "$src" "$out" "test-lora.safetensors" 2>/dev/null &&
        python3 - "$out" <<'PY'
import json
import sys

wf = json.load(open(sys.argv[1], encoding="utf-8"))
sg = (wf.get("definitions") or {}).get("subgraphs")[0]
lora = [n for n in sg["nodes"] if n["type"] == "LoraLoaderModelOnly"]
assert len(lora) == 1, "нет LoraLoaderModelOnly"
assert lora[0]["widgets_values"][0] == "test-lora.safetensors"
unet = next(n for n in sg["nodes"] if n["type"] == "UNETLoader")
unet_links = unet["outputs"][0]["links"]
assert len(unet_links) == 1, "выход UNETLoader не перевешен на LoRA"
by_id = {ln["id"]: ln for ln in sg["links"]}
assert by_id[unet_links[0]]["target_id"] == lora[0]["id"]
PY
    then
        ok "lora-вариант $(basename "$wf")"
    else
        bad "lora-вариант $(basename "$wf")"
    fi
done

# 7. Секреты и .env
if grep -rIn --exclude-dir=.git -E 'hf_[A-Za-z0-9]{20,}' . >/dev/null 2>&1; then
    bad "найдено похожее на HF-токен"
else
    ok "секретов в репозитории нет"
fi

if grep -qE '^HF_TOKEN=$' .env.example; then
    ok ".env.example: HF_TOKEN пуст"
else
    bad ".env.example: HF_TOKEN должен быть пустым"
fi

if grep -qxE '\.env' .gitignore; then
    ok ".gitignore: .env игнорируется"
else
    bad ".gitignore: нет .env"
fi

if ((fail > 0)); then
    printf '\nпровалено проверок: %d\n' "$fail"
    exit 1
fi
printf '\nвсе проверки прошли\n'
