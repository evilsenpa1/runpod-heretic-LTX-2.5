# AGENTS.md — LTX-2.5 heretic на RunPod

Обновлено **2026-12-10** после успешного видео-сета. Под остановлен, работа завершена.

## TL;DR — рабочая схема

- GPU: **48 ГБ** (L40S $1.09/ч в US-TX-4; A40 $0.59/ч, когда доступен).
- Модели: **копия всех 42.7 ГБ с global volume на локальный container disk** при старте,
  `MODEL_ROOT=/workspace/models`, `ALLOW_CONTAINER_DISK=1`.
- `container disk` **70 ГБ** (образ ~12 + модели ~44 + запас).
- Никаких network volume и volume disk для моделей: global volume как primary
  **вешает загрузку через FUSE** (mmap и даже `--disable-mmap`).
- Global volume остаётся только источником копии/бэкапом.
- LoRA — только **LTX-2.5** (`ltx25/lora`), 2.3-файлы несовместимы.

## Что получилось

| Работа | Время | Файл |
|---|---|---|
| t2v, 0.5 MP, 2 c, 24 fps, без LoRA | **54 с** (холодный) / **22 с** (прогретый) | `video/LTX_2.5_t2v_00001_.mp4` / `00002` |
| i2v + LoRA `E_Full_Nude_LTX2.5_v1`, strength 1.0, 3 c | **63 с** | `video/LTX-2.5_i2v_00001_.mp4` |

LoRA легла: в логе `Model LTXAV ... 1632 patches attached` (у 2.3-файла было
`0 patches attached` и 3456 `lora key not loaded`).

Скачанные файлы лежат локально в `~/Downloads/ltx25-*.mp4`.

## Путь: что пробовали и почему

1. **Первая схема** global volume + volume disk 20 ГБ — невозможна: RunPod API v2
   отвечает 400 «a volume disk cannot share a pod with network or global volumes».
2. **Global volume как primary** (`MODEL_ROOT=/workspace-global/models`) — загрузка
   трансформера встаёт на FUSE (`request_wait_answer`, GPU 0%). Это было и на
   A40 (CA-MTL-1), и на L40S. `--disable-mmap` не помог.
3. **Симлинки** с global на локальный диск для энкодера/VAE — setup не увидел их
   как файлы и начал заново качать с HF; на 50 ГБ упёрлось в ENOSPC.
4. **Полная локальная копия** `cp -a /workspace-global/models/. /workspace/models/`
   + `ALLOW_CONTAINER_DISK=1` — заработало с первого раза.
5. **Network volume** как альтернатива: создали 50 ГБ в US-WA-1 под RTX 6000 Ada,
   но карта ушла из capacity; L40S US-TX-4 network volumes не поддерживает.
   Том удалили, чтобы не платить $3.5/мес. Если повторять — сначала проверить,
   что выбранный GPU и network volume в одном ДЦ (US-WA-1 / CA-MTL-1 и т.п.).
6. **PATCH env** (`LORA_NAME`) перезапускает контейнер — это ожидаемо; после
   рестарта модели снова копируются с global (~5 мин).

## Как повторить

### Pod (API v2, `POST https://api.runpod.io/v2/pods`)

```json
{
  "name": "ltx25-video",
  "templateId": "svuxy54xcw",
  "cloud": "SECURE",
  "dataCenterIds": ["US-TX-4"],
  "gpu": {"id": "NVIDIA L40S", "count": 1, "minCudaVersion": "12.8"},
  "disk": 70,
  "mounts": {"global": [{"volumeId": "cmxgr8q38000007jpf7krchsu", "path": "/workspace-global"}]},
  "env": {
    "HF_TOKEN": "<hf_read_token>",
    "MODEL_ROOT": "/workspace/models",
    "ALLOW_CONTAINER_DISK": "1",
    "STATE_ROOT": "/workspace/comfy",
    "LORA_DIR": "/workspace/loras",
    "LORA_NAME": "E_Full_Nude_LTX2.5_v1.safetensors"
  },
  "args": "<JSON start command ниже>",
  "stopAt": "<now + 2h, RFC3339>",
  "restarts": {"policy": "NEVER"}
}
```

### Start command (`entrypoint: ["/bin/bash","-c"]`)

```bash
(printf 'nameserver 8.8.8.8\nnameserver 1.1.1.1\n' > /etc/resolv.conf || true);
for i in $(seq 1 30); do
  rm -rf /opt/ltx25
  if git clone --depth 1 https://github.com/evilsenpa1/runpod-heretic-LTX-2.5 /opt/ltx25; then
    mkdir -p /workspace/models
    cp -a /workspace-global/models/. /workspace/models/
    export MODEL_ROOT=/workspace/models ALLOW_CONTAINER_DISK=1
    exec bash /opt/ltx25/setup.sh
  fi
  echo clone failed $i/30
  sleep 10
done
echo FATAL repo unreachable
sleep 3600
```

Boot: образ уже на хосте, копия 44 ГБ ~2–3 мин, setup ~1 мин, итого ~5 мин.
Скачивания с HF нет — все модели уже на global.

### LoRA

1. FileBrowser (`8080`, `admin` + пароль из `~/.config/runpod/filebrowser-password`)
   → `loras/` (или `/workspace/models/loras`).
2. При `LORA_NAME` в env setup сам собирает `*-lora.json` с
   `LoraLoaderModelOnly` внутри сабграфа.
3. Вручную: `/opt/ltx25/lib/lora_workflow.py <src.json> <dst.json> <имя.safetensors>`.
4. F5 в ComfyUI → `t2v-lora` / `i2v-lora` / `flf2v-lora`; strength 0.5–0.8.
5. Для сохранности: `cp /workspace/models/loras/<файл> /workspace-global/models/loras/`.

Проверенные LoRA:

| Файл | Метаданные | Результат |
|---|---|---|
| `5fingering-ltx-mfng-step00004500.safetensors` | LTX-2.3, `ss_ltx_version: 2.3` | 3456/3456 ключей мимо, 0 patches — **не работает** |
| `E_Full_Nude_LTX2.5_v1.safetensors` | `ltx25/lora`, база Lightricks/LTX-2.5, rank 32 | 1632 patches, i2v 63 с — **работает** |

## Деньги

- L40S **$1.09/ч**; A40 **$0.59/ч** (когда есть); RTX 6000 Ada $1.09; RTX PRO 6000 96 ГБ $2.69.
- Один клип: ~**$0.016** холодный / ~**$0.007** прогретый (0.5 MP, 2 c).
- Клип с LoRA: ~**$0.019** (63 с).
- Global volume: 43.6 ГБ — в бесплатные 100 ГБ, хранение $0; чтения при копировании
  стоят копейки (Class B).
- Network volume 50 ГБ: **$3.5/мес**; volume disk 50 ГБ: $5/мес в работе, $10/мес на Stop.
- Полный месяц «видео + Qwen-кодинг»: ~$18–57 в зависимости от часов; типично **$31**
  (20 ч видео на A40 + 40 ч кодинга на 4090) или **$41**, если всё на A40.

## Грабли (запомнить)

- Global volume — object storage: **не использовать как MODEL_ROOT**; только копия
  на локальный диск. FUSE-зависание не лечится `--disable-mmap`.
- `volume disk` + `global`/`network` — 400. `network` + `global` — можно.
- Симлинки вместо копирования setup не считает готовыми файлами — он снова качает.
- `container disk` 50 ГБ мало для всех моделей; нужно 70 ГБ.
- `ALLOW_CONTAINER_DISK=1` — модели и outputs на Stop пропадают; скачивать заранее.
- `PATCH /v2/pods/{id}` с env перезапускает контейнер; после этого boot ~5 мин.
- Network volume привязан к ДЦ; GPU должен быть в том же ДЦ и в наличии.
- «Missing node packages» при первом открытии воркфлоу — гонка фронтенда; F5 лечит.
- `comfyui.log` может быть пустым — смотреть container logs через API или `exec`.

## API и доступы

- Base: `https://api.runpod.io/v2` (REST v1 отключён 15.11.2026).
- `~/.config/runpod/env`:
  - `RUNPOD_API_KEY` — read + catalog + billing;
  - `RUNPOD_API_KEY_WRITE` — pods/templates/volumes write;
  - `HF_TOKEN` — действующий HF read-токен (старый, засветившийся, отозвать).
- `~/.config/runpod/filebrowser-password` — пароль FileBrowser.
- Диагностика без SSH: `POST /v2/pods/{id}/exec` (нужен `pods:write`), логи —
  `GET /v2/pods/{id}/logs` (SSE, `tail`, `source=container|system`).
- `GET /v2/billing/balance` — баланс.

## Состояние после уборки

- Под `z3ljxvok8szhzf` — **terminated**, подов 0.
- Network volumes: 0 (US-WA-1 удалён).
- Global volume `particular_sapphire_prawn` (`cmxgr8q38000007jpf7krchsu`) —
  **оставлен**: 43.6 ГБ моделей + 2 LoRA, в бесплатные 100 ГБ; ускорит повтор.
  Если нужен полный ноль — удалить том отдельно.
- Шаблоны: `ltx25-heretic-v2` (`svuxy54xcw`) — рабочий; старый `ltx25-heretic`
  (`23beghok21`) — устаревшая схема, удалён.
- Локально: скачанные видео в `~/Downloads/ltx25-*.mp4`.

## Другие модели (Qwen, на будущее)

`0bserverx/Qwen3.8-27B-Heretic-Abliterated-Uncensored-GGUF`:

- гибридная attention (16 full из 64 слоёв, 4 KV-головы, head_dim 256) →
  KV всего ~64 КиБ/токен: 32k ≈ 2 ГиБ, 64k ≈ 4, 128k ≈ 8, 262k ≈ 16.
- Q4_K_M-multilingual **15.41 ГиБ** — 24 ГБ GPU, 32–64k; Q5 17.91 — 24 ГБ впритык;
  Q6 20.57 / Q8 26.63 — 48 ГБ.
- 4090 24 ГБ community $0.34/ч — лучший прайс для Q4; A40 48 ГБ $0.59/ч — для Q5/Q6.
- 40 ч/мес: ~$14 на 4090 или ~$24 на A40; 24/7: $248 / $431.
- Для агентного кодинга брать `-multilingual` (chat template/tool-calls);
  `-mtp` (+0.42 ГиБ) — спекулятивное декодирование, нужен свежий llama.cpp.
