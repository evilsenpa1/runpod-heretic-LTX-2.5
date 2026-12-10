# AGENTS.md — LTX-2.5 heretic на RunPod

Состояние на **2026-12-10 ~00:45Z**. Под остановлен, работа продолжается позже.

## Коротко

- Шаблон: **`ltx25-heretic-v2`**, id `svuxy54xcw`, образ
  `runpod/comfyui:1.5.0-comfyuiv0.35.0-cuda12.8`, disk 40 ГБ, порты 8188 + 8080.
- Global volume: **`particular_sapphire_prawn`**, id `cmxgr8q38000007jpf7krchsu`.
  В нём лежат все 6 моделей (42.7 ГБ, sha256 проверен) и резервная копия LoRA.
- Последний под: `4sw7rjfepcmpcz`, EU-SE-1, A40 48 ГБ, $0.59/ч — **terminated**.
- Баланс после остановки: **$9.518**.
- Модели скачаны, ComfyUI и FileBrowser поднимались, LoRA видна ComfyUI.
- **LoRA несовместима с LTX-2.5**: 3456 из 3456 ключей `lora key not loaded`,
  `0 patches attached`. Нужна LoRA, обученная на LTX-2.5.
- Генерация не доведена: второй промпт завис на `Model Initializing 0/8`
  (GPU 0%, ~20 ГБ VRAM). Первый был прерван пользователем на 106-й секунде.
- **HF-токен засветился** в выводе `ps` (мой `exec`), его надо сменить.
  RunPod Secret `{{ RUNPOD_SECRET_HF_TOKEN }}` в под **не подставился** — передавали
  `HF_TOKEN` явно в теле pod create.

## Коммиты

| Коммит | Что |
|---|---|
| `76b4e0e` | 40 ГБ container disk, проверка тома, DNS-retry в старт-команде |
| `11f592f` | FileBrowser, локальная папка LoRA, `*-lora.json` с нодой в сабграфе |
| `f101b7d` | docs: global volume нельзя совмещать с volume disk |

Все три запушены в `origin/main`. Этот `AGENTS.md` — локальный коммит, не запушен.

## Ограничения RunPod API (важно)

- REST v1 (`rest.runpod.io`) **отключён** 15.11.2026. База — `https://api.runpod.io/v2`.
- **Volume disk (persistent) + global volume вместе нельзя** — 400:
  «a volume disk cannot share a pod with network or global volumes».
- Global volume — object storage: нет atomic rename/прав/блокировок, eventual
  consistency. Для чтения весов подходит, для temp/outputs/venv — нет.
- Рабочая схема:
  - модели → global volume в `/workspace-global`;
  - `/workspace` → container disk 40 ГБ (эфемерный: Stop/restart стирает outputs,
    LoRA, БД FileBrowser);
  - если нужна персистентность `/workspace` — network volume (монтируется в
    `/workspace`, под привязывается к ДЦ тома, $0.07/ГБ/мес).

## Конфиг шаблона

Env:

```
HF_TOKEN=<hf read token>        # Secret-ссылка не сработала, нужен literal
ENCODER=int8
PROMPT_ENHANCER=1
RESERVE_VRAM=1.5
MODEL_ROOT=/workspace-global/models
STATE_ROOT=/workspace/comfy
LORA_DIR=/workspace/loras
LORA_NAME=5fingering-ltx-mfng-step00004500.safetensors
FILEBROWSER=1
FILEBROWSER_PASSWORD=<32 hex; файл ~/.config/runpod/filebrowser-password>
```

Старт-команда — JSON, клонирует репозиторий в `/opt/ltx25` и делает
`exec bash /opt/ltx25/setup.sh` (DNS + 30 ретраев clone). Она в шаблоне уже стоит.

## Что проверено

- `tests/dry-run.sh` и `tests/smoke.sh` — зелёные (включая LoRA-инъекцию).
- Модели: 6/6, размеры и sha256 (`.verified`):
  - transformer 21 504 034 224 B
  - encoder 13 167 724 346 B
  - prompt enhancer 5 199 997 904 B
  - video VAE 1 472 223 346 B
  - audio VAE 364 866 540 B
  - upscaler 995 778 752 B
- ComfyUI 8188 → 200, FileBrowser 8080 → 200.
- `LTXVDualCFGGuider` в `/object_info` есть.
- `LoraLoaderModelOnly` видит `5fingering-ltx-mfng-step00004500.safetensors`.
- Скорость чтения global в тесте: ~536 МБ/с (64 МБ), т.е. сам том не «мёртвый».

## LoRA: почему не сработало

Файл `~/Downloads/5fingering-ltx-mfng-step00004500.safetensors` (856 МБ):

- `modelspec.architecture: LTX2/lora`
- `ss_ltx_version: 2.3`
- `ss_sd_model_name: ltx-2.3-22b-dev.safetensors`
- rank 64, alpha 64, 3456 тензоров.

На LTX-2.5 distilled + int8-convrot ComfyUI выдал **3456 warning
`lora key not loaded`** (все тензоры) и `0 patches attached`. Это не strength
и не ошибка загрузки — **другая раскладка ключей**. Для тестов нужна LoRA,
обученная на LTX-2.5 (лучше на distilled, а не dev).

## Генерация: открытый вопрос

- Первый промпт (`7d0f1f1a…`) был прерван пользователем: `Cancelling running
  prompt`, `Processing interrupted`, `Prompt executed in 106.18 seconds`.
  Output не сохранился (это нормально для interrupt).
- Второй (`fcf22319-cfc0-4abe-af4f-e8b4097d0cfd`) с LoRA-нодой завис:
  `0/8 [00:00, Model Initializing ...]`, GPU 0%, VRAM росла до ~20 ГБ,
  процесс спал в `ep_poll`, один поток в `request_wait_answer` (FUSE).
  Логи дальше не росли.
- Что проверить в следующий раз:
  1. Сначала базовый `t2v.json` **без LoRA** — изолировать LoRA/сабграф.
  2. Перезапустить под: возможно, залип после interrupt.
  3. Если повторится на `Model Initializing` — смотреть FUSE/global read;
     вариант — network volume под модели (POSIX, быстрее и без object storage).
  4. Короткий клип: 2 с, 0.4–0.6 MP; смотреть `nvidia-smi` и `boot.log`.

## Как продолжить

1. Создать под из шаблона `svuxy54xcw` с global volume и явным `HF_TOKEN`:

```json
{
  "name": "ltx25-heretic",
  "templateId": "svuxy54xcw",
  "cloud": "SECURE",
  "dataCenterIds": ["EU-SE-1"],
  "gpu": {"id": "NVIDIA A40", "count": 1, "minCudaVersion": "12.8"},
  "mounts": {"global": [{"volumeId": "cmxgr8q38000007jpf7krchsu", "path": "/workspace-global"}]},
  "env": {"HF_TOKEN": "<hf_read_token>"},
  "stopAt": "<now + 3h, RFC3339>",
  "restarts": {"policy": "NEVER"}
}
```

2. Модели уже на global — повторного скачивания не будет, boot быстрый.
3. Загрузить LoRA через FileBrowser (`https://<pod-id>-8080.proxy.runpod.net`,
   `admin` + пароль) в `loras/`, F5 в ComfyUI.
4. Открыть `t2v-lora.json` (LoRA уже в сабграфе) или базовый `t2v.json`.
5. Перед Stop скачать outputs из `comfy/output`; LoRA после Stop залить заново
   (резервная копия на global лежит, но она от 2.3 и бесполезна для 2.5).

## Доступы и секреты

- `~/.config/runpod/env`:
  - `RUNPOD_API_KEY` — новый ключ (pods/templates, catalog:read, billing:read);
  - `RUNPOD_API_KEY_WRITE` — старый ключ (pods/templates write);
  - `HF_TOKEN` — **сменить**, засветился.
- `~/.config/runpod/filebrowser-password` — пароль FileBrowser.
- API v2: `https://api.runpod.io/v2`; `POST /v2/pods/{id}/exec` удобен для
  диагностики без SSH (нужен `pods:write`).
- В репозиторий секреты не класть. `HF_TOKEN` и API-ключи — только в env/секреты.

## Ссылки

- ComfyUI (был): `https://4sw7rjfepcmpcz-8188.proxy.runpod.net`
- FileBrowser (был): `https://4sw7rjfepcmpcz-8080.proxy.runpod.net`
- HF энкодер: https://huggingface.co/DeepNeuralNerd/Gemma-4-12B-it-uncensored-heretic-DeepNeuralNerd-LTX_2.5_ComfyUI
- LTX-2.5 (gated): https://huggingface.co/Lightricks/LTX-2.5
