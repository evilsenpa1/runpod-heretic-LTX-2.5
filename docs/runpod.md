# Настройки RunPod

Пошагово, значения проверены на 09.12.2026.

## 1. Хранилище

Схема: модели — на global volume (не привязан к ДЦ, первые 100 ГБ бесплатны),
рабочая папка — на container disk. Volume disk (persistent) вместе с global volume
API v2 **не разрешает** (400): «a volume disk cannot share a pod with network or
global volumes». Поэтому либо global + container disk, либо network volume для
`/workspace` (тогда под привязан к ДЦ), либо volume disk без global.

### Схема (рекомендуемая)

| Что | Куда | Размер |
|---|---|---|
| Модели | **global volume** → mount path `/workspace-global` | 42.7 ГБ (`ENCODER=int8`) |
| outputs, input, temp, воркфлоу, LoRA | **container disk** → `/workspace` | ~28 ГБ свободно из 40 |
| образ ComfyUI + зависимости | container disk | 40 ГБ |

Env: `MODEL_ROOT=/workspace-global/models`, `STATE_ROOT=/workspace/comfy`.

Container disk эфемерный: на Stop/restart `/workspace` стирается — outputs, LoRA и
база FileBrowser пропадают. Модели на global остаются, повторно не качаются.
Скачивай результаты до Stop, LoRA заливай заново. Если это неудобно — network
volume 20–30 ГБ на `/workspace` (см. ниже): персистентно, но под привязан к ДЦ тома.

Global volume — объектное хранилище: первые **100 ГБ бесплатны**, нет атомарного
rename, прав на файлы, блокировок, eventual consistency. Для чтения больших весов
это ровно тот сценарий, под который он сделан; для temp/outputs/venv — нет.

Важно: mount path global volume задаётся при деплое (по умолчанию `/workspace`).
Поставь `/workspace-global` вручную, иначе он займёт `/workspace`.

Почему не volume disk: 42.7 ГБ моделей + state требуют ≥60 ГБ, это $0.10/ГБ/мес в
работе и **$0.20/ГБ/мес на Stop**; network volume дешевле ($0.07/ГБ/мес) и
переживает Terminate. А вместе с global volume volume disk всё равно нельзя.

Что скрипт делает сам:

- **проверяет, что `MODEL_ROOT` на томе**, и падает с `FATAL`, если он оказался на
  контейнерном диске (иначе 40 ГБ уехали бы в контейнер и пропали). Осознанный обходной
  путь — `ALLOW_CONTAINER_DISK=1`;
- пробует `rename` в `MODEL_ROOT`: если не работает (объектное хранилище) — переключается
  на «скачать в `.part`, проверить sha256, скопировать, удалить»;
- если маркер `.verified` есть, а файла не видно (global volume ещё не отдал листинг) —
  ждёт до 15 секунд, а не качает 40 ГБ заново;
- `MODEL_ROOT` можно не задавать вообще: подхватит `/workspace-global/models`, а если его
  нет — `/workspace/models`.

**Предупреждение «Unsupported volume type» на странице деплоя — ожидаемое.** Runpod
показывает его по образу (`runpod/comfyui` в своём `/start.sh` создаёт venv в
`/workspace`), а не по нашей старт-команде: `entrypoint` переопределён, `/start.sh`
не запускается. Деплой это предупреждение не блокирует. Единственное условие, при
котором оно становится правдой: global volume смонтирован в `/workspace` — так делать
нельзя, только `/workspace-global`.

Проверка после старта (Web Terminal):

```bash
ls /workspace-global/models/text_encoders      # модели на global volume
ls -d /workspace/runpod-slim/ComfyUI 2>/dev/null  # НЕ должно существовать (это делал бы /start.sh)
tr '\0' ' ' </proc/1/cmdline; echo             # должен быть python main.py, а не /start.sh
```

`/workspace/runpod-slim` при этом существует — там база FileBrowser, это нормально.

Стоимость: storage бесплатный, но **запросы к global volume платные** (Class B, чтения,
$0.0005 за 1000). Модель 21.5 ГБ при каждой генерации перечитывается (с кэшем в RAM),
поэтому при активной работе смотри биллинг.

### Если нужна персистентность /workspace

- **Create Network Volume** 20–30 ГБ в датацентре, где будешь брать GPU; mount path
  `/workspace`. Уменьшить потом нельзя, только увеличить.
- global volume остаётся на `/workspace-global` (модели), network — state/LoRA/outputs.
  Такая комбинация API разрешает; volume disk + global — нет.
- Полноценный POSIX и быстрые записи, $0.07/ГБ/мес независимо от того, запущен под или нет.
  Outputs и LoRA переживают Stop и Terminate.
- **Минус:** GPU можно арендовать только в этом датацентре. Именно это превращается в
  «гоняться за картами».

`df` на global volume может не отдавать свободное место — скрипт это переживает и
пишет предупреждение вместо падения.

## 2. GPU

| VRAM | Что получится |
|---|---|
| **48 ГБ** (L40S, RTX A6000, RTX PRO 6000) | рекомендуемый вариант: int8-трансформер + int8-энкодер, VAE-декод влезает |
| 80 ГБ (A100, H100) | можно `ENCODER=bf16`, но дороже без выигрыша в скорости |
| 24–32 ГБ | поедет с офлоадом, медленно, OOM на длинных клипах; скрипт предупредит |
| < 24 ГБ | не поедет, скрипт остановится (`FATAL`) |

Почему container disk 40 ГБ, а не 10 и не 100: образ `1.5.0-…-cuda12.8` — 5.72 ГБ
**сжатых** слоёв, на диске распаковывается примерно в 11–13 ГБ (один слой torch+CUDA — 4.9 ГБ
сжатого), плюс `/tmp` и логи. При 10 ГБ под может не подняться. 100 ГБ из подсказки
шаблона — потому что у него старт-команда качает модели **в контейнер**; здесь модели
живут на volume, и контейнерному диску больше 40 ГБ делать нечего. Container disk
эфемерный: на Stop стирается вместе с подом, модели на `/workspace` остаются.

## 3. Шаблон

**Templates → New Template** (или My Templates → Create):

| Поле | Значение |
|---|---|
| Template Name | `LTX-2.5 heretic` |
| Container Image | `runpod/comfyui:1.5.0-comfyuiv0.35.0-cuda12.8` |
| Container Disk | `40 GB` |
| Volume | **global volume** → mount path `/workspace-global`; `/workspace` — container disk<br>(volume disk с global API не разрешает) |
| Expose HTTP Ports | `8188` (ComfyUI), `8080` (FileBrowser) |
| Expose TCP Ports | `22` — только если нужен SSH (см. ниже) |

Про образ: нужен ComfyUI **≥ 0.35.0**. Тег `1.4.0-rc.164-comfyuiv0.35.0-cuda12.8`,
который встречается в чужих гайдах (и в шаблоне «LTX2.5 Consistent Avatar Lipsync»),
**удалён с Docker Hub** — 404, под с таким образом не поднимется.

Живые теги с ComfyUI 0.35.0: `1.4.0`, `1.4.1`, `1.5.0`, `1.6.0`, `1.7.0`, `2.0.0`, `2.1.0`
(все `-comfyuiv0.35.0-cuda12.8`). Берём **`1.5.0`**: на этой серии образов работают
community-шаблоны под LTX (значит, раскладка `/opt/comfyui-baked` + `.venv-cu128`
подтверждена практикой). Более новые `2.x` тоже должны подойти — `setup.sh` ищет ComfyUI
в нескольких местах и падает с понятным текстом, если раскладка другая, — но их
внутренности не проверены.

Проверить существование тега:

```bash
curl -s -o /dev/null -w '%{http_code}\n' \
  https://hub.docker.com/v2/repositories/runpod/comfyui/tags/1.5.0-comfyuiv0.35.0-cuda12.8
```

`cuda12.8` — для Ada/Hopper. Для Blackwell (5090, RTX PRO 6000) при проблемах с драйвером
есть теги `-cuda13.0` / `-cuda13.2`.

## 4. Environment Variables

| Переменная | Значение | Обязательна |
|---|---|---|
| `HF_TOKEN` | read-токен Hugging Face (`hf_...`) | да, пока есть что качать |
| `ENCODER` | `int8` | нет (по умолчанию `int8`) |
| `PROMPT_ENHANCER` | `1` | нет |
| `RESERVE_VRAM` | `1.5` | нет |
| `PORT` | `8188` | нет |
| `MODEL_ROOT` | авто (`/workspace-global/models`, затем `/workspace/models`) | нет |
| `STATE_ROOT` | `/workspace/comfy` | нет |
| `LORA_DIR` | `/workspace/loras` | нет |
| `LORA_NAME` | — | нет (имя файла для готового `*-lora.json`) |
| `FILEBROWSER` | `0` | нет (`1` — поднять FileBrowser на 8080) |
| `FILEBROWSER_PASSWORD` | — | да при `FILEBROWSER=1`, 12+ символов, секретом |
| `MOVE_MODE` | `auto` | нет (`auto`/`rename`/`copy`) |
| `ALLOW_CONTAINER_DISK` | `0` | нет (`1` разрешает модели на контейнерном диске) |

`HF_TOKEN` добавь как **Secret**, а не обычной переменной: он попадает в env контейнера.

Jupyter-пароли не нужны: этот репозиторий не запускает `/start.sh` образа.
FileBrowser — только при `FILEBROWSER=1`: он нужен, чтобы заливать LoRA и
забирать outputs. Пароль `FILEBROWSER_PASSWORD` (12+ символов) обязателен,
добавляй его секретом. Root у FileBrowser — `/workspace` (локальный диск), а не
global volume: объектное хранилище не держит chmod/rename.

**SSH.** Поскольку `/start.sh` не запускается, sshd сам не поднимется: без него нет ни
SSH, ни Web Terminal, отладка — только по логам пода. Если шелл нужен, включи в шаблоне
**SSH terminal access** (Runpod положит ключ в `PUBLIC_KEY`) и порт `22` в Expose TCP
Ports — `setup.sh` сам создаст `authorized_keys` и запустит sshd. Без `PUBLIC_KEY` скрипт
ничего не открывает.

## 5. Container Start Command

Поле принимает две формы. Голая строка записывается в **CMD** и передаётся
аргументами образу, а у `runpod/comfyui` ENTRYPOINT — `/start.sh`, который аргументы
игнорирует и поднимает Jupyter + свой ComfyUI с пустой папкой моделей. Поэтому нужен
JSON, который задаёт entrypoint явно:

```json
{"entrypoint":["/bin/bash","-c"],"cmd":["(printf 'nameserver 8.8.8.8\\nnameserver 1.1.1.1\\n' > /etc/resolv.conf || true); for i in $(seq 1 30); do rm -rf /opt/ltx25; if git clone --depth 1 https://github.com/evilsenpa1/runpod-heretic-LTX-2.5 /opt/ltx25; then exec bash /opt/ltx25/setup.sh; fi; echo clone failed $i/30; sleep 10; done; echo FATAL repo unreachable; sleep 3600"]}
```

Три вещи в этой команде не случайны:

- **`printf ... > /etc/resolv.conf`** — контейнер на Runpod иногда стартует раньше DNS,
  и `git clone` падает с `Could not resolve host: github.com`. Публичные резолверы
  снимают проблему; `|| true` — на случай, если файл примонтирован только для чтения.
- **Цикл из 30 попыток по 10 секунд** — сеть в новом датацентре может подняться не сразу.
- **`rm -rf /opt/ltx25` на каждой попытке** — иначе повторный клон упирается в
  «destination path already exists».

Если после 30 попыток репозиторий так и не скачался, контейнер печатает `FATAL` и
уходит в `sleep 3600` — без цикла перезапусков, но и без работы. В этом случае под
надо остановить и запустить заново: на практике помогает со второй попытки.

`rm -rf` перед клоном обязателен: если скрипт упадёт с `FATAL`, контейнер завершится,
Runpod перезапустит его с той же командой, и без очистки `git clone` будет падать на
«destination path already exists» — вместо понятной ошибки получится цикл перезапусков.

Что делает: клонирует репозиторий в `/opt/ltx25` (container disk, не volume) и запускает
`setup.sh`, который заканчивается `exec` в ComfyUI. `exec` важен: ComfyUI становится
главным процессом, и SIGTERM от Runpod доходит до него.

Если поле не примет JSON (в некоторых версиях консоли так), второй вариант — обернуть
всё в `bash -c` строкой и дополнительно убедиться, что в UI выключены переключатели
Jupyter: тогда `CMD` останется аргументом `/start.sh`, и это будет заметно по логам
пода (вместо `[setup] модели: ...` пойдёт вывод `/start.sh`).

Если репозиторий приватный — `git clone` попросит креды и упадёт. Варианты: сделать репозиторий
публичным (секретов в нём нет) или использовать `https://<token>@github.com/...` в URL.

Обновить код на поде: пересоздать под (шаблон клонирует заново при старте). Global volume
с моделями остаётся, повторного скачивания не будет; `/workspace` начнётся с чистого
container disk.

## 6. После старта

1. Дождаться в логах `запускаю ComfyUI на 0.0.0.0:8188`.
2. `Connect → HTTP Service [8188]` → откроется UI.
3. **Workflows** в сайдбаре → `LTX-2.5 T2V (heretic encoder)` и т.д.

Первый бут: `качаю ...` по каждому файлу, затем `проверено: ...`. Порядок и объём — по
манифесту, 42.7 ГБ. Прерывание безопасно: при следующем старте `.part` продолжается с
места обрыва, а несовпавший по sha256 файл перекачивается.

### LoRA

1. `Connect → HTTP Service [8080]` → FileBrowser (логин `admin`, пароль из
   `FILEBROWSER_PASSWORD`). Закинуть `.safetensors` в папку `loras/`.
   Без FileBrowser — `scp` в `/workspace/loras/` при включённом SSH.
2. F5 в ComfyUI. Новый файл появится в `LoraLoaderModelOnly` — без перезапуска пода.
3. Если задан `LORA_NAME` (только имя файла), в сайдбаре есть копии `*-lora.json`:
   `LoraLoaderModelOnly` уже стоит внутри сабграфа между `UNETLoader` и
   `LTXVDualCFGGuider`. Для другого файла — один раз вручную: **Enter subgraph** →
   добавить `LoraLoaderModelOnly` → MODEL от `UNETLoader` на её вход, её MODEL — на
   гайдеры.

Папка `/workspace/loras` — container disk: после Stop она пустая, LoRA надо залить
заново. Если нужна библиотека между Stop — network volume на `/workspace` (тогда под
привязан к ДЦ тома). Глобальная `/workspace-global/models/loras` для hot-reload не
годится: object storage отдаёт листинг с задержкой.

Ограничение: LoRA обучена под конкретную базу. Файл с `ss_ltx_version: 2.3` /
`ltx-2.3-22b-dev` на LTX-2.5 distilled может дать слабый эффект; трансформер здесь
int8-convrot, и применение LoRA к квантованным весам зависит от ComfyUI. Начинать
со strength 0.5–0.8 и короткого клипа.

## 7. Остановка

**Stop pod** — модели на global volume остаются, `/workspace` (container disk, outputs и
LoRA) стирается: результаты скачать заранее. `Terminate` удаляет и под, и container disk;
global volume и network volume остаются.

## 8. Если нужен свой шаблон в консоли RunPod

RunPod не импортирует шаблоны файлом: это просто набор полей из раздела 3–5. Если позже
захочешь опубликовать шаблон для других, значения выше — полный набор. Не публикуй
`HF_TOKEN` в шаблоне: у каждого пользователя должен быть свой.
