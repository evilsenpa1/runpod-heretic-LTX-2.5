# runpod-heretic-LTX-2.5

Обвязка для запуска **LTX-2.5 (22B, видео + синхронный звук) в ComfyUI на RunPod** с
**uncensored-энкодером** [DeepNeuralNerd/Gemma-4-12B-it-uncensored-heretic-…-LTX_2.5_ComfyUI](https://huggingface.co/DeepNeuralNerd/Gemma-4-12B-it-uncensored-heretic-DeepNeuralNerd-LTX_2.5_ComfyUI)
вместо штатного Gemma 4.

Репозиторий не содержит весов. Он содержит: манифест с точными размерами и sha256,
идемпотентный загрузчик, три воркфлоу ComfyUI и запуск с моделями на volume.

## Требования

- GPU **48 ГБ** (L40S / RTX A6000 / RTX PRO 6000). Меньше 24 ГБ не поедет: только int8-трансформер весит 21.5 ГБ.
- Хранилище на 42.7 ГБ моделей: **global volume** (первые 100 ГБ бесплатны, не привязан к датацентру).
- `/workspace` (outputs, input, temp, воркфлоу, LoRA) — **container disk 40 ГБ**. Он эфемерный:
  на Stop/restart стирается. Модели на global переживают, outputs надо скачать, LoRA — залить
  заново. Если нужна персистентность `/workspace` — **network volume** (монтируется туда же,
  но привязывает под к своему ДЦ, $0.07/ГБ/мес).
  **Volume disk вместе с global volume API v2 не разрешает** (400): либо global, либо локальный диск.
- **HF read-токен** и принятая лицензия на [Lightricks/LTX-2.5](https://huggingface.co/Lightricks/LTX-2.5) (кнопка *Agree and Access*): трансформер и VAE отдаются только авторизованным.
- Образ ComfyUI с версией **≥ 0.35.0** (`LTXVDualCFGGuider`); проверено на серии
  `runpod/comfyui:1.5.0-comfyuiv0.35.0-cuda12.8`.

## Деплой

1. Хранилище: global volume на `/workspace-global` (модели), `/workspace` остаётся на container disk.
   Network volume нужен только если хочешь сохранять outputs/LoRA между Stop. Детали — в
   [docs/runpod.md](docs/runpod.md).
2. Взять образ `runpod/comfyui:1.5.0-comfyuiv0.35.0-cuda12.8`, container disk **40 ГБ**, GPU 48 ГБ,
   порты **8188** (ComfyUI) и **8080** (FileBrowser для заливки LoRA).
3. Environment: `HF_TOKEN` (secret), `ENCODER=int8`, `PROMPT_ENHANCER=1`, `RESERVE_VRAM=1.5`,
   `MODEL_ROOT=/workspace-global/models`, `STATE_ROOT=/workspace/comfy`,
   `FILEBROWSER=1`, `FILEBROWSER_PASSWORD` (secret, 12+ символов), `LORA_NAME=<файл>`
   (последние три — по желанию, см. раздел [LoRA](#lora)).
4. Container Start Command — **JSON-форма**, не голая строка (пояснение в [docs/runpod.md](docs/runpod.md)):

   ```json
   {"entrypoint":["/bin/bash","-c"],"cmd":["(printf 'nameserver 8.8.8.8\\nnameserver 1.1.1.1\\n' > /etc/resolv.conf || true); for i in $(seq 1 30); do rm -rf /opt/ltx25; if git clone --depth 1 https://github.com/evilsenpa1/runpod-heretic-LTX-2.5 /opt/ltx25; then exec bash /opt/ltx25/setup.sh; fi; echo clone failed $i/30; sleep 10; done; echo FATAL repo unreachable; sleep 3600"]}
   ```

   Для приватного репозитория clone упадёт — либо сделай репозиторий публичным, либо
   добавь read-токен GitHub в URL. Секретов в самом репозитории нет и быть не должно.

5. Первый старт качает 42.7 ГБ (5–15 минут в зависимости от датацентра). Повторный —
   секунды, всё уже на volume.

Подробная раскладка полей RunPod — в [docs/runpod.md](docs/runpod.md).

## Что происходит при старте

`setup.sh` идёт строго по шагам и падает с `FATAL:` при первой проблеме:

1. находит ComfyUI и его python (в образе: `/opt/comfyui-baked`, `.venv-cu128`);
2. проверяет, что в `comfy_extras/nodes_lt.py` есть `LTXVDualCFGGuider` (ComfyUI ≥ 0.35.0);
3. проверяет, что torch видит CUDA;
4. проверяет VRAM (48 ГБ — норма, 24–44 ГБ — предупреждение);
5. считает, сколько байт не хватает, и проверяет свободное место **до** загрузки;
6. генерирует `extra_model_paths.yaml` (модели на volume, код в образе);
7. рендерит воркфлоу из шаблонов, подставляя имя файла энкодера под текущий профиль;
8. качает недостающее: `.part` → проверка размера → проверка sha256 → атомарный `mv`;
9. запускает ComfyUI на `0.0.0.0:8188`.

## Модели

| Файл | Папка | Размер |
|---|---|---|
| `ltx-2.5-22b-distilled-transformer-comfy-int8-convrot.safetensors` | `diffusion_models/` | 21.50 ГБ |
| `gemma4-12b-uncensored-heretic-dnn-int8convrot.safetensors` | `text_encoders/` | 13.17 ГБ |
| `gemma4_e2b_it_int8_convrot.safetensors` (prompt enhancer) | `text_encoders/` | 5.20 ГБ |
| `ltx-2.5-video-vae-bf16.safetensors` | `vae/` | 1.47 ГБ |
| `ltx-2.5-audio-vae-bf16.safetensors` | `vae/` | 0.36 ГБ |
| `ltx-2.5-latent-spatial-upscaler-x2-bf16-1.0.safetensors` | `latent_upscale_models/` | 1.00 ГБ |

Итого **42.70 ГБ** (`ENCODER=int8`). Профиль `ENCODER=bf16` добавляет 13 ГБ (55.8 ГБ) и
на 48 ГБ не рекомендуется: 26.3 ГБ энкодера + 21.5 ГБ трансформера не оставят места
под VAE-декод.

Манифест — `lib/manifest.tsv`: там же sha256 каждого файла. Размер и хэш берутся из
HF API (`/api/models/<repo>?blobs=true`), а не «примерно столько гигабайт».

## LoRA

Файлы `.safetensors` кладутся в `/workspace/loras` — это container disk (POSIX),
поэтому новый файл виден ComfyUI после F5, без перезапуска пода. На Stop папка
стирается; после старта LoRA нужно залить заново (или подключить network volume).

- **FileBrowser** (порт 8080): `https://<pod-id>-8080.proxy.runpod.net`, логин `admin`,
  пароль из `FILEBROWSER_PASSWORD`. Закинуть файл в `loras/`.
- **SFTP**: при включённом SSH (`PUBLIC_KEY`, порт 22) — `scp` в `/workspace/loras/`.
- Если задан `LORA_NAME` (только имя файла), `setup.sh` создаёт копии воркфлоу
  `*-lora.json`: `LoraLoaderModelOnly` уже вставлен **внутри сабграфа** между
  `UNETLoader` и обоими `LTXVDualCFGGuider`. Для другого файла — один раз вручную:
  **Enter subgraph** → `LoraLoaderModelOnly` → MODEL от `UNETLoader` на вход, её
  MODEL — на гайдеры.
- Если LoRA нужна между Stop — network volume 20 ГБ на `/workspace` (тогда под
  привязан к ДЦ тома). Глобальная папка `/workspace-global/models/loras` тоже
  существует, но hot-reload на object storage ненадёжен: листинг и mtime могут
  отставать.
- **Совместимость.** LoRA обучена под конкретную базу: файл с `ss_ltx_version: 2.3`
  и `ss_sd_model_name: ltx-2.3-22b-dev` на LTX-2.5 distilled может дать слабый
  эффект или не примениться. Трансформер здесь int8-convrot: применение LoRA к
  квантованным весам зависит от поддержки в ComfyUI. Начинать с strength 0.5–0.8
  и короткого клипа.

## Переменные окружения

| Переменная | По умолчанию | Смысл |
|---|---|---|
| `HF_TOKEN` | — | read-токен HF; обязателен, если чего-то не хватает на диске |
| `ENCODER` | `int8` | `int8` (13.2 ГБ) или `bf16` (26.3 ГБ) |
| `PROMPT_ENHANCER` | `1` | качать ли `gemma4_e2b` (5.2 ГБ) для prompt enhancer |
| `RESERVE_VRAM` | `1.5` | ГБ, оставляемые свободными в VRAM |
| `MODEL_ROOT` | авто | куда класть веса: `/workspace-global/models`, иначе `/workspace/models` |
| `STATE_ROOT` | `/workspace/comfy` | outputs/inputs/temp/воркфлоу (нужна обычная ФС) |
| `LORA_DIR` | `/workspace/loras` | локальная папка LoRA: hot-reload, заливка через FileBrowser/SFTP |
| `LORA_NAME` | — | имя файла LoRA, для которого сделать `*-lora.json` с готовой нодой |
| `FILEBROWSER` | `0` | `1` — поднять FileBrowser (порт 8080) для заливки файлов |
| `FILEBROWSER_PASSWORD` | — | пароль `admin`, 12+ символов; обязателен при `FILEBROWSER=1` |
| `MOVE_MODE` | `auto` | `auto`/`rename`/`copy`: как переносить скачанный файл на место |
| `PORT` | `8188` | публичный порт ComfyUI (или nginx при `COMFY_AUTH`) |
| `COMFY_BIND` | `0.0.0.0` | на каком адресе слушает сам ComfyUI; `127.0.0.1` — наружу не смотрит |
| `COMFY_AUTH` | — | `user:password` или `auto`: nginx с basic auth на `PORT`, ComfyUI на `127.0.0.1:(PORT+1)` |
| `TUNNEL_HOST` | — | хост пода Qwen: поднять `ssh -R` и отдать туда ComfyUI |
| `TUNNEL_PORT` | `22` | SSH-порт пода Qwen |
| `TUNNEL_USER` | `dev` | пользователь на той стороне туннеля |
| `TUNNEL_LOCAL_PORT` | `8189` | порт, который туннель занимает на стороне Qwen |
| `COMFYUI` | автопоиск | путь к ComfyUI, если раскладка образа другая |

## Доступ и шифрование

Три режима, выбираются переменными пода:

1. **Туннель.** `PORTS` = только `22/tcp`, ComfyUI слушает
   `127.0.0.1:8188` (`COMFY_BIND=127.0.0.1`). `setup.sh` поднимает
   `ssh -R 127.0.0.1:8189:127.0.0.1:8188` в под Qwen; ключ приезжает файлом по SSH
   после старта (в env его нет), а в `authorized_keys` он ограничен `permitlisten`. Публичного HTTP-порта нет вообще; трафик идёт по SSH.
2. **Прокси RunPod + пароль (по умолчанию в `ltxctl`).** `COMFY_AUTH=auto` (или `user:pass`), порт `8188`
   опубликован. nginx требует basic auth, ComfyUI прячется на `127.0.0.1:8189`.
   При `auto` пароль рождается в поде и отдаётся только по SSH — в env его нет.
   TLS даёт прокси RunPod (терминируется у них — для E2E не годится).
3. **Открыто (не надо).** Ни туннеля, ни пароля — только для изолированной сети.

Что где лежит: модели — на `MODEL_ROOT` (global volume, публичные веса, шифровать
нечего), промпты и видео — на container disk, который стирается на terminate.
Наружу ничего не выставляется, кроме SSH и (во втором режиме) прокси-порта.

## Решения, которые стоит знать

- **Global volume — только под модели.** Он не привязан к датацентру и первые 100 ГБ
  бесплатны, но это объектное хранилище: нет атомарного rename, прав на файлы,
  блокировок. Модели — чтение больших файлов, ровно их сценарий. `outputs/temp/user`
  должны лежать на обычном диске: ComfyUI пишет туда мелко и часто.
- **ComfyUI не копируется на volume.** Код и venv остаются в образе, модели и
  пользовательские данные — на volume через `--extra-model-paths-config`,
  `--output-directory`, `--user-directory`. Версия ComfyUI не дрейфует, бут быстрый,
  и не приходится тащить 3 ГБ и ломать абсолютные пути venv. Заодно поэтому
  предупреждение Runpod «Unsupported volume type» (оно про шаблоны, которые ставят
  Python-окружение в `/workspace`) к нам не относится.
- **Никогда не `wget -c -O` поверх готового файла** — только `.part`, проверка и перенос.
- **Проверка не «файл существует», а размер + sha256.** Недокачанный safetensors ComfyUI
  видит, но падает при загрузке; HTML-страница ошибки с расширением `.safetensors` выглядит
  как модель до момента загрузки.
- **Хэш считается один раз.** После успешной проверки рядом лежит `<файл>.verified`;
  на следующих стартах сверяется только размер, чтобы не хэшировать 21 ГБ каждый раз.
- **Jupyter не поднимается.** FileBrowser — только при `FILEBROWSER=1` и с паролем
  12+; он нужен, чтобы заливать LoRA и забирать outputs. Root — `/workspace`
  (локальный диск), не global volume: объектное хранилище не держит chmod/rename,
  на которых FileBrowser спотыкается. Shell, который даёт Jupyter, не запускается.
- **Кастомных нод нет.** T2V/I2V/FLF2V собраны на core-нодах ComfyUI.
- **Воркфлоу с плейсхолдером.** В JSON вместо имени энкодера стоит `{{TEXT_ENCODER}}`,
  подстановка идёт при старте под профиль `int8`/`bf16`; отрендеренные копии кладутся в
  `user/default/workflows` и не перезаписываются, если ты их правил.

## После старта

1. Открыть HTTP-сервис порта 8188 (`https://<pod-id>-8188.proxy.runpod.net`).
2. В сайдбаре **Workflows** — три файла: `LTX-2.5 T2V / I2V / FLF2V (heretic encoder)`.
   В `CLIPLoader` уже стоит наш файл.
3. **Не открывать шаблоны из Template Library**: они ссылаются на официальное имя
   энкодера, которого на диске нет.
4. `prompt_enhance` в ноде LTX-2.5 выключен. Если включить — промпт перепишет обычная
   instruction-tuned Gemma 2B, и она может смягчить формулировки; для точности исходного
   промпта оставляй выключенным.
5. **LoRA**: открыть FileBrowser на 8080, закинуть `.safetensors` в `loras/`, вернуться
   в ComfyUI, F5. Появится в списке `LoraLoaderModelOnly`; при заданном `LORA_NAME` —
   готовый воркфлоу `...-lora.json`.

## Диагностика

| Симптом | Причина | Что делать |
|---|---|---|
| `FATAL: не нашёл ComfyUI` | другой образ/раскладка | задать `COMFYUI=/путь/к/ComfyUI` или взять образ из требований |
| `HF отдал 401/403` | нет токена или не принята лицензия | `HF_TOKEN` + *Agree and Access* в репозитории LTX-2.5 |
| `ComfyUI старше 0.35.0` | старый образ (`comfyuiv0.30.0`) | образ с `comfyuiv0.35.0` или новее |
| `CUDA out of memory` | 24 ГБ карта, длинный клип, большой megapixels | 48 ГБ; уменьшить megapixels/кадры, поднять `RESERVE_VRAM` |
| в списках моделей два одинаковых пункта | такой файл уже вшит в образ | удалить вшитый (`/opt/comfyui-baked/models/...`) или игнорировать: наш путь идёт первым |
| воркфлоу не открывается, «missing node» | открыт шаблон из Template Library | открывать из сайдбара Workflows |
| LoRA не видна в списке | ComfyUI закэшировал листинг | F5; файл должен лежать в `/workspace/loras` |
| LoRA не применяется или ошибка загрузки | LoRA от другой базы (LTX-2.3 dev) или int8-трансформер | strength 0.5–0.8; проверить `ss_ltx_version` в метаданных; базовый воркфлоу без LoRA |
| FileBrowser не открылся | не задан `FILEBROWSER_PASSWORD` (12+) или не выставлен порт 8080 | смотреть лог пода; пароль — секретом, порт 8080 при создании |
| первый старт долгий | качается 42.7 ГБ | нормально; прогресс в логах пода по файлам |

## Обновление

- **Версия образа** — поле шаблона; теги вида `runpod/comfyui:<w>-comfyuiv<v>-cuda12.8`
  живут на Docker Hub, старые rc-теги удаляются. Проверять существование тега перед пином.
- **Модели** — правка `lib/manifest.tsv` (размер + sha256 из HF API).
- **Воркфлоу** — обновить `workflows/*.json`; чтобы применилось, удалить старые копии в
  `/workspace/comfy/user/default/workflows/` (они не перезаписываются намеренно).

## Лицензии и правовое

- Веса LTX-2.5 — лицензия Lightricks, энкодер — производная **Gemma Terms** от Google
  (через `llmfan46/gemma-4-12B-it-uncensored-heretic`). Перед коммерческим использованием
  читать оба текста; в репозитории весов нет, только ссылки и хэши.
- Энкодер abliterated: фильтры сняты. Ответственность за сгенерированный контент — на
  владельце пода; ToS RunPod и закон никто не отменял.
- У ComfyUI нет аутентификации: URL прокси-порта 8188 — это доступ к генерации и к твоим
  файлам на volume. Не публикуй его. FileBrowser на 8080 закрыт паролем
  (`FILEBROWSER_PASSWORD`), но это запись в `/workspace` — пароль должен быть длинным
  и не переиспользоваться.

## Проверки

```bash
tests/dry-run.sh   # синтаксис, манифест, JSON воркфлоу, рендер плейсхолдеров, утечки секретов
tests/smoke.sh     # сквозной прогон setup.sh на подставных ComfyUI/python/nvidia-smi
```

Оба работают без GPU и без сети. `smoke.sh` создаёт разреженные файлы моделей точного
размера (`truncate`), поэтому 42 ГБ на диск не тратятся, а весь путь «проверки → конфиг
путей → рендер воркфлоу → запуск» действительно исполняется, включая идемпотентность
повторного старта.

## Ограничения

Не реализовано намеренно: long-form (>10 с, нарезка на чанки), lipsync-аватар, DFR-пайплайн
(отдельная gated IC-LoRA), bf16-трансформер (42 ГБ), GGUF-кванты для карт < 24 ГБ,
батч-рендер по API.
