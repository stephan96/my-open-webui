# Open WebUI – Local RAG & Chat Stack

## Introduction

This repository contains a self-hosted [Open WebUI](https://github.com/open-webui/open-webui)
stack built with Docker Compose. It provides a local, private ChatGPT-style interface on
top of [Ollama](https://ollama.com), with:

- **Knowledge bases (RAG)**: upload documents (PDFs, scans, configs, ...). They are
  converted by Docling, embedded by Ollama, stored in PostgreSQL/pgvector, and searched
  with hybrid search (BM25 + vector) plus a reranker.
- **Web search** through a private SearXNG metasearch instance.
- **A sandboxed terminal** (Open Terminal) where the model can run commands.
- **PostgreSQL + Redis** as a production-grade backend instead of the default SQLite.

The stack runs on a desktop with a GPU that is used **by Ollama on the host**
(see [Hardware](#hardware)). The containers never access the GPU directly. The GPU/CPU
choice only changes tuning values (see [GPU vs. CPU-only](#gpu-vs-cpu-only)).

### Hardware

| Component | Current host |
|-----------|--------------|
| Mainboard | ASUS ProArt X870E-Creator WiFi |
| CPU       | AMD Ryzen 9 9950X (16 cores / 32 threads) |
| RAM       | 64 GB DDR5 |
| GPU       | AMD Radeon AI PRO R9700 32 GB (gfx1201, ROCm), direct PCIe 5.0 x16 slot |
| OS        | Ubuntu 26.04 LTS |

The CPU's integrated graphics (gfx1036, 2 GB shared memory) also shows up as ROCm
device 1. The Ollama service override pins Ollama to the R9700 with
`ROCR_VISIBLE_DEVICES` (see [Getting Started](#getting-started)).

The stack previously ran on a mini PC (Geekom GT1 Mega, Core Ultra 9 185H, 32 GB RAM)
with the R9700 as an external GPU in a Razer Core X V2 (Thunderbolt). That eGPU setup
failed in November 2026; the card works fine in the PCIe slot. The gpu profile values
are sized for the new host; the cpu profile still matches a 32 GB machine without GPU.

> The repository only contains **templates** (`*.example`). The real configuration
> with passwords and keys is created locally from them and is excluded by `.gitignore`.

## Table of Contents

- [Introduction](#introduction)
  - [Hardware](#hardware)
- [Architecture](#architecture)
- [Repository Layout](#repository-layout)
- [Building Blocks](#building-blocks)
  - [Ollama (host, not a container)](#ollama-host-not-a-container)
  - [open-webui](#open-webui)
  - [postgres](#postgres)
  - [redis](#redis)
  - [docling](#docling)
  - [searxng](#searxng)
  - [open-terminal](#open-terminal)
  - [Shared settings: network, volumes, logging](#shared-settings-network-volumes-logging)
- [Getting Started](#getting-started)
- [GPU vs. CPU-only](#gpu-vs-cpu-only)
- [First Tests](#first-tests)
  - [Chat](#chat)
  - [Open Terminal](#open-terminal-1)
  - [Agent](#agent)
  - [Platform](#platform)
- [Configuration Notes](#configuration-notes)
- [Operations](#operations)
- [Backup & Restore](#backup--restore)
- [Troubleshooting](#troubleshooting)

## Architecture

![Open WebUI setup: Open WebUI orchestrates Ollama (on the host, using the GPU), postgres/pgvector, Docling, Redis, SearXNG and Open Terminal](OpenWebUI_Setup_v0.34.png)

| Service         | Container             | Port      | Purpose                              |
|-----------------|-----------------------|-----------|--------------------------------------|
| `open-webui`    | `open-webui`          | 3000      | Web UI and API                       |
| `postgres`      | `open-webui-postgres` | 5432 (internal, SQL) | Main DB and vector DB (pgvector) |
| `redis`         | `open-webui-redis`    | 6379 (internal, RESP) | App state, token revocation, WebSockets |
| `docling`       | `open-webui-docling`  | 5001      | Document conversion / OCR (+ UI)     |
| `searxng`       | `open-webui-searxng`  | 8081      | Private metasearch for web search    |
| `open-terminal` | `open-terminal`       | 8000      | Sandboxed shell for the model        |
| Ollama (host)   | –                     | 11434     | LLM inference and embeddings         |

"Internal" ports are only reachable inside the Docker network `openwebui-net` and are
not published on the host. All other ports are published on the host.

## Repository Layout

| File                                   | In repo | Description |
|----------------------------------------|:-------:|-------------|
| `docker-compose.yml.example`           | yes     | Compose template for **both** GPU and CPU-only, profile via `.env` |
| `.env.example`                         | yes     | Template for secrets and the hardware profile |
| `templates/searxng/settings.yml.example` | yes   | SearXNG template (without `secret_key`), copied to `searxng/settings.yml` |
| `backup.sh`                            | yes     | Backup and restore script for the whole stack (interactive / cron) |
| `docker-compose.yml`                   | **no**  | Local, real compose file |
| `docker-compose.yml.no_gpu`            | **no**  | Older local variant for CPU-only (superseded by `docker-compose.yml.example`) |
| `.env`, `searxng/settings.yml`         | **no**  | Local secrets |
| `*.sql`, `docker-compose.yml_<date>`   | **no**  | Backups |

## Building Blocks

### Ollama (host, not a container)

Ollama runs directly on the Ubuntu host so it can use the GPU (ROCm) without passing
the GPU into Docker. Open WebUI reaches it through `host.docker.internal:11434`
(mapped via `extra_hosts: host-gateway`).

Installation (see [ollama.com/download/linux](https://ollama.com/download/linux)):

```bash
curl -fsSL https://ollama.com/install.sh | sh
```

The script installs Ollama, creates the `ollama` user and the `ollama.service` systemd
unit, and starts the service. Check it with `systemctl status ollama` and
`ollama --version`.

Requirements on the host:

- Ollama must listen on all interfaces: `OLLAMA_HOST=0.0.0.0`. This and the other service
  settings are set in a systemd override, see [Getting Started](#getting-started).
- Pull the models used by the stack:
  ```bash
  ollama pull bge-m3              # embeddings (gpu profile)
  ollama pull qwen3-embedding:0.6b  # embeddings (cpu and minimal profile)
  ollama pull qwen3:1.7b          # task model (titles, tags, search queries)
  # plus your chat model(s), e.g. a gemma/qwen variant that fits your VRAM/RAM
  ```

### open-webui

Image: `ghcr.io/open-webui/open-webui:<version>` (pinned, currently `v0.13.5`).

The central application: the web UI, user management, chats, knowledge bases, and the
RAG pipeline. It waits for postgres, redis, docling, and searxng to be *healthy*
before it starts. Main settings:

| Area | Settings |
|------|----------|
| LLM backend | `OLLAMA_BASE_URL` → Ollama on the host |
| Database | `DATABASE_URL` → postgres |
| Vector DB | `VECTOR_DB=pgvector`, HNSW index, vector length 1024 (= embedding dimension) |
| Extraction | `CONTENT_EXTRACTION_ENGINE=docling`. `DOCLING_PARAMS`: OCR with Tesseract (`deu`, `eng`) only for scans (`force_ocr=false`), accurate table mode |
| Chunking | token splitter + Markdown header splitter, chunk size/overlap per profile |
| Retrieval | hybrid search (BM25 + vector), reranker `BAAI/bge-reranker-v2-m3` (runs on CPU inside the container), top-K and reranker top-K per profile |
| Embeddings | via Ollama (`bge-m3` or `qwen3-embedding:0.6b`) with batching |
| Agentic RAG | `ENABLE_KB_EXEC=true`: the model can grep/find/cat across knowledge base files |
| Web search | SearXNG, 3 results. "Fast mode" (`BYPASS_WEB_SEARCH_*=true`) passes snippets directly to the model |
| Redis | `REDIS_URL` (DB 0: app state and token revocation), WebSocket manager on DB 1 |
| Task model | `qwen3:1.7b` for titles/tags/search queries. Follow-up and autocomplete are off |

Data volume: `openwebui_v2_data` → `/app/backend/data` (uploads, cache, reranker model).

### postgres

Image: `pgvector/pgvector:pg17`: PostgreSQL 17 with the
[pgvector](https://github.com/pgvector/pgvector) extension.

Postgres serves as **both** the main Open WebUI database (users, chats, settings) and the
vector store for knowledge-base embeddings, so one database covers everything. Open WebUI
creates the extension automatically (`PGVECTOR_CREATE_EXTENSION=true`).

Tuning: stock Postgres is configured for minimal hardware (128 MB `shared_buffers`).
The `command:` raises `shared_buffers`, `effective_cache_size`, `maintenance_work_mem`
(speeds up HNSW index builds when re-indexing) and `work_mem`, enables parallel workers,
sets `random_page_cost`/`effective_io_concurrency` for NVMe storage, and disables JIT
(it does not help short OLTP/vector queries). `shm_size: 1g` is needed for
parallel queries. The port is not published; Postgres is only reachable inside the
Docker network.

Data volume: `openwebui_v2_postgres_data`.

### redis

Image: `redis:7-alpine`.

Open WebUI uses Redis for shared app state, **JWT token revocation** (without `REDIS_URL`,
a logout does not invalidate the token), and as the WebSocket manager.

- `--maxmemory-policy noeviction`: Redis holds state, not a cache. An `allkeys-*`
  policy could evict revocation entries and "revive" logged-out tokens.
- `--maxclients 10000 --timeout 1800`: prevents the slow buildup of idle
  connections ("max number of clients reached"). Open WebUI checks pooled connections
  every 60 s (`REDIS_HEALTH_CHECK_INTERVAL`).
- Persistence: AOF (`--appendonly yes`) plus RDB snapshots (`--save 30 1`).

Data volume: `openwebui_v2_redis_data`.

### docling

Image: `quay.io/docling-project/docling-serve:latest`.

[Docling](https://github.com/docling-project/docling) converts uploaded documents
(PDF, Office, images) to structured Markdown, including tables and OCR for scanned
pages. It replaces Apache Tika, which was removed.

- `mem_limit` (20 GB gpu, 12 GB cpu, 4 GB minimal) protects the host from OOM on large OCR jobs.
- 3 conversion workers × 5 threads on the 9950X (cpu profile: 2 × 6, minimal: 1 × 2), set through
  `DOCLING_SERVE_ENG_LOC_NUM_WORKERS` and `OMP_NUM_THREADS`/`MKL_NUM_THREADS`, so that
  cores remain for Postgres, the reranker, and (cpu profile) Ollama.
- `UVICORN_WORKERS` **must stay at 1**: there is no shared task state between workers,
  so more workers cause "Task Not Found"/404 errors.
- `DOCLING_SERVE_MAX_SYNC_WAIT=3600`: allows long conversions of big documents.
- Port 5001 is only published for the Docling web UI (`DOCLING_SERVE_ENABLE_UI`) and
  can be removed if you don't use it.

### searxng

Image: `searxng/searxng:latest`.

A private [SearXNG](https://github.com/searxng/searxng) metasearch engine that Open
WebUI queries for web search via `http://searxng:8080/search?q=<query>`.
Configuration lives in `./searxng/settings.yml` (mounted to `/etc/searxng`):

- Only a curated set of engines is active (bing, qwant, brave, mojeek, duckduckgo,
  wikipedia, startpage). Google is disabled because it often answers with captchas.
- The **JSON format must be enabled**, otherwise Open WebUI gets HTTP 403.
- The rate limiter is off: only Open WebUI queries it, and the limiter would block its
  parallel requests as a bot.
- Engines that hit rate limits are suspended for 600 s.
- The container runs with all capabilities dropped except `CHOWN`, `SETGID`, `SETUID`.

The UI is available at `http://<host>:8081`. Set `SEARXNG_BASE_URL` to your host IP for
correct links.

### open-terminal

Image: `ghcr.io/open-webui/open-terminal`.

A sandboxed shell that Open WebUI can give to the model as a tool, for example to
run code or install packages with apt/pip/npm.

- **No Docker socket is mounted**: commands run isolated inside the container, with no
  access to the host or other containers. Internet access is available.
- Limited to 4 GB RAM. The home directory persists in `openwebui_v2_terminal_data`.
- Secured by `OPEN_TERMINAL_API_KEY`. The same key must be entered in Open WebUI under
  *Admin → Settings → Integrations → Open Terminal*.
- API docs: `http://<host>:8000/docs`.

### Shared settings: network, volumes, logging

- **Network**: all services share the bridge network `openwebui-net` and reach each other
  by service name (`postgres`, `redis`, `docling`, ...).
- **Volumes**: `openwebui_v2_data`, `openwebui_v2_postgres_data`,
  `openwebui_v2_redis_data`, `openwebui_v2_terminal_data` (named Docker volumes).
- **Logging**: a shared `x-logging` anchor limits each container to 3 × 10 MB of JSON logs.
- **Health checks**: every service has one, and `open-webui` only starts when its
  dependencies are healthy.

## Getting Started

1. Install Ollama on the host and pull the models (see [Ollama](#ollama-host-not-a-container)).
   Then configure the service with a systemd override:
   ```bash
   sudo EDITOR=vim systemctl edit ollama   # writes /etc/systemd/system/ollama.service.d/override.conf
   ```
   **gpu** profile (R9700 host):
   ```ini
   [Service]
   Environment="OLLAMA_HOST=0.0.0.0:11434"
   Environment="OLLAMA_CONTEXT_LENGTH=32768"
   Environment="OLLAMA_KEEP_ALIVE=30m"
   Environment="OLLAMA_MAX_LOADED_MODELS=4"
   # Use only the R9700 (ROCm UUID); the iGPU (gfx1036) stays out
   Environment="ROCR_VISIBLE_DEVICES=GPU-4dadd47eb3d3a30d"
   # Vulkan off: otherwise Ollama skips ROCm or uses the iGPU
   Environment="OLLAMA_VULKAN=0"
   # Disable cloud models (=1). Leave it off while *:cloud models are in use
   #Environment="OLLAMA_NO_CLOUD=1"
   # Flash Attention + quantized KV cache (half the VRAM for the context)
   Environment="OLLAMA_FLASH_ATTENTION=1"
   Environment="OLLAMA_KV_CACHE_TYPE=q8_0"
   ```
   The UUID is specific to the card. Look up your own with
   `rocminfo | grep -o 'GPU-[0-9a-f]*'`.

   **cpu** and **minimal** profiles: use the same file, but leave out
   `ROCR_VISIBLE_DEVICES` and `OLLAMA_VULKAN` (there is no GPU) and change these values:

   | Variable | gpu | cpu | minimal | Why |
   |----------|-----|-----|---------|-----|
   | `OLLAMA_CONTEXT_LENGTH` | 32768 | 16384 | 4096 | the KV cache lives in RAM without a GPU. 16k still fits 6 × 1000-token RAG chunks plus the chat; the minimal profile is sized for a 4k context |
   | `OLLAMA_MAX_LOADED_MODELS` | 4 | 3 | 2 | cpu: chat + task + embedding model. minimal: `qwen3:1.7b` (chat and task) + embedding model |
   | `ROCR_VISIBLE_DEVICES` / `OLLAMA_VULKAN` | set | – | – | GPU only |

   `OLLAMA_HOST`, `OLLAMA_KEEP_ALIVE`, `OLLAMA_FLASH_ATTENTION` and
   `OLLAMA_KV_CACHE_TYPE` stay the same in all profiles (on CPU, the q8_0 KV cache halves
   the RAM for the context). `systemctl edit` reloads systemd; restart Ollama and check:
   ```bash
   sudo systemctl restart ollama
   systemctl show ollama -p Environment
   ollama ps                    # PROCESSOR column: "100% GPU" on the gpu profile
   ```
2. Clone the repository and create the local configuration from the templates:
   ```bash
   git clone https://github.com/stephan96/my-open-webui.git
   cd my-open-webui
   cp docker-compose.yml.example docker-compose.yml
   cp .env.example .env
   mkdir -p searxng
   cp templates/searxng/settings.yml.example searxng/settings.yml
   ```
   Compose derives the volume names from the folder name. Pass a different folder name
   to `git clone` if you want other volume names.
3. Replace every `change-me` with a random value (`openssl rand -hex 32`). The SearXNG
   secret goes into both `.env` (`SEARXNG_SECRET`) and `searxng/settings.yml`
   (`secret_key`). Hex values are also safe in the Postgres connection URLs.
   ```bash
   for key in POSTGRES_PASSWORD WEBUI_SECRET_KEY OPEN_TERMINAL_API_KEY; do
     sed -i "s/^${key}=change-me$/${key}=$(openssl rand -hex 32)/" .env
   done
   SEARXNG_SECRET=$(openssl rand -hex 32)
   sed -i "s/^SEARXNG_SECRET=change-me$/SEARXNG_SECRET=${SEARXNG_SECRET}/" .env
   sed -i "s/secret_key: \"change-me\"/secret_key: \"${SEARXNG_SECRET}\"/" searxng/settings.yml
   grep -n change-me .env searxng/settings.yml   # no output = all replaced
   ```
   Then edit `.env`: choose the hardware profile and set `SEARXNG_BASE_URL`.

   > The SearXNG container takes ownership of `searxng/` (UID 977) on its first start.
   > After that, editing `searxng/settings.yml` needs `sudo`. That's why the template is
   > kept in `templates/` and not in `searxng/`: git couldn't write there either.
4. Check and start:
   ```bash
   docker compose config     # shows the rendered configuration
   docker compose up -d
   docker compose ps         # all services should become "healthy"
   ```
5. Open `http://<host>:3000`. The first account you register becomes the admin.
6. Enter the Open Terminal key under *Admin → Settings → Integrations*.

## GPU vs. CPU-only

Ollama runs on the host in all setups, so the containers are the same. Only the
resource tuning differs:

| Setting | gpu | cpu | minimal | Why |
|---------|-----|-----|---------|-----|
| Postgres `shared_buffers` / `effective_cache_size` | 3GB / 24GB | 2GB / 6GB | 256MB / 1GB | with a GPU, models live in VRAM and RAM is free (64 GB host) |
| Postgres `maintenance_work_mem` / `work_mem` | 2GB / 48MB | 1GB / 32MB | 256MB / 16MB | same |
| Docling `mem_limit` / workers × threads | 20g / 3 × 5 | 12g / 2 × 6 | 4g / 1 × 2 | CPU and RAM are free with a GPU |
| Docling `table_mode` | accurate | accurate | fast | accurate table detection is the most CPU-heavy part |
| `CHUNK_SIZE` / `CHUNK_OVERLAP` | 600 / 80 | 1000 / 100 | 500 / 50 | smaller chunks keep config stanzas focused |
| `RAG_TOP_K` / `RAG_TOP_K_RERANKER` | 20 / 10 | 6 / 6 | 4 / – | big models allow more context; ~8B models need less, 1–2B models with 4k context even less |
| Hybrid search + reranker | on | on | off | without hybrid search the reranker (~1–2 GB RAM) is not loaded |
| `RAG_EMBEDDING_MODEL` / batch | bge-m3 / 64 | qwen3-embedding:0.6b / 32 | qwen3-embedding:0.6b / 16 | stronger vs. lighter embeddings |
| Title and tag generation | on | off | off | saves Ollama load on CPU |

In the compose template, all of these are variables. Keep **exactly
one** of the three blocks in `.env` active (the gpu values are also the defaults in the
compose file). Then recreate the containers with `docker compose up -d`.

The **minimal** profile is for demos only, e.g. a VM with 4 vCPU, 8 GB RAM and
~40 GB disk (the images alone are several GB), with Ollama CPU-only in the same VM.
Use a tiny chat model such as `qwen3:1.7b` and keep `TASK_MODEL` on the same model,
so that only one chat model has to stay loaded. Expect slow answers and basic RAG
quality.

> **Switching profiles changes the embedding model.** Re-index all knowledge bases
> afterwards: vectors from different models are not comparable, even though both
> have 1024 dimensions.

## First Tests

Short checks that show what you can do with the stack once it is running.

- **Chat**: the model answers, possibly with retrieved context (web search, documents).
- **Open Terminal**: the model does one clear task in the sandbox.
- **Agent**: the model plans several steps and reacts to the results.
- **Platform**: what the stack does around the chat.

### Chat

#### Chat with a Local Model

To be completed.

#### Web Search with SearXNG

To be completed.

#### Chat with a Document (RAG with Docling)

To be completed.

#### Knowledge Base: Ask Questions across Several Documents

To be completed.

#### OCR of a Scanned PDF with Docling

To be completed.

### Open Terminal

#### Hello World in Python

The model writes a Python script in the Open Terminal sandbox and runs it there.

Requirements: the Open Terminal key is entered (step 6 of
[Getting Started](#getting-started)) and the chat uses a model that supports tool calling
(here `qwen3.6:35b-a3b`).

Prompt in a new chat:

```text
Create a hello world python script and run it in open terminal.
```

The model creates `/home/user/hello.py`, runs it with `python3 /home/user/hello.py`
and shows the output `Hello, World!`:

![Open WebUI chat: the model creates /home/user/hello.py in Open Terminal and runs it, output "Hello, World!"](docs/images/first-test-open-terminal-hello-world.png)

Check on the host that the file really exists in the sandbox (the home directory is the
`openwebui_v2_terminal_data` volume, so the file survives a restart):

<pre>
stephan@llm-srv1 ~ $ docker exec open-terminal ls -la /home/user/
total 96
drwx------ 8 user user  4096 Dec 11 09:00 .
drwxr-xr-x 1 root root  4096 Nov 29 14:57 ..
-rw------- 1 user user     0 Dec 11 09:00 .ICEauthority
-rw------- 1 user user   235 Jul  5 10:35 .bash_history
-rw-r--r-- 1 user user   220 May  9  2026 .bash_logout
-rw-r--r-- 1 user user  3526 May  9  2026 .bashrc
drwxr-xr-x 4 user user  4096 Dec 11 09:00 .cache
drwx------ 5 user user  4096 Dec 11 09:00 .config
drwx------ 3 user user  4096 Dec 11 09:00 .dbus
drwx------ 3 user user  4096 Dec 11 09:00 .gnupg
-rw-r--r-- 1 user user 12288 Jul  5 10:19 .hello.py.swp
drwxr-xr-x 5 user user  4096 Dec 11 09:00 .local
-rw-r--r-- 1 user user   807 May  9  2026 .profile
-rw------- 1 user user   944 Jul  5 10:19 .viminfo
drwxr-xr-x 2 user user  4096 Dec 11 09:00 Desktop
-rw-r--r-- 1 user user  1363 Sep 28 13:51 config_vrp1.txt
-rw-r--r-- 1 user user  2131 Sep 28 11:35 config_vrp_isis_ipv6.cfg
-rw-r--r-- 1 user user  1428 Sep 28 13:51 config_xrd1.txt
-rw-r--r-- 1 user user  1428 Sep 28 13:51 config_xrd2.txt
-rw-r--r-- 1 user user  3879 Sep 28 11:35 config_xrd_isis_ipv6.cfg
<mark>-rwxr-xr-x 1 user user    23 Dec 11 09:00 hello.py</mark>
-rw-r--r-- 1 user user    21 Sep  7 10:45 hello2.py
-rw-r--r-- 1 user user   535 Sep 19 19:36 vrp1_config_draft.txt
</pre>

The new `hello.py` (highlighted) is 23 bytes, `print("Hello, World!")` plus a newline.
The other files are from earlier sessions.

#### Install a Package and Analyze a File

To be completed.

#### Create a Chart and Download It

To be completed.

### Agent

#### Write, Run and Fix a Script

To be completed.

#### Research and Write a Report

To be completed.

#### Use the Browser in the Sandbox

To be completed.

#### Review a Router Config

To be completed.

#### Build Your Own Agent in Workspace → Models

To be completed.

#### Connect an External Tool Server (OpenAPI/MCP): wirehand

To be completed.

### Platform

#### Task Model: Automatic Chat Titles and Tags

To be completed.

#### Several Users at Once (Redis)

To be completed.

## Configuration Notes

- **PersistentConfig**: Open WebUI stores many settings (RAG, web search, task model, ...)
  in the database on first start. Later changes in the compose file then **do not take
  effect automatically**. Change them in *Admin → Settings*, or set
  `ENABLE_PERSISTENT_CONFIG: "false"` for compose-driven operation.
- **Passwords in URLs**: `POSTGRES_PASSWORD` is embedded in `DATABASE_URL` and
  `PGVECTOR_DB_URL`. Avoid `@ : / ? # %` or URL-encode them.
- **Image versions**: `open-webui` is pinned. Read the release notes before raising the
  version. `docling`, `searxng`, and `open-terminal` use `latest`.

## Operations

```bash
# Logs
docker compose logs -f open-webui

# Update images and restart
docker compose pull && docker compose up -d

```

## Backup & Restore

`backup.sh` backs up the whole stack while it is running, and restores it into the
original folder or a new one ([Restore](#restore)):

| Component  | What                                                         | File |
|------------|--------------------------------------------------------------|------|
| `db`       | PostgreSQL dump (`pg_dump -Fc`, consistent while running, verified with `pg_restore -l`) | `postgres.dump` |
| `data`     | Open WebUI volume (uploads, cache, reranker model)           | `openwebui_data.tar.zst` |
| `redis`    | Redis volume, after a synchronous `SAVE`                     | `redis_data.tar.zst` |
| `terminal` | Open Terminal home volume                                    | `terminal_data.tar.zst` |
| `config`   | Stack folder incl. `.env`, compose files, `searxng/settings.yml` (without `*.sql` and `.git`) | `config.tar.zst` |

The raw Postgres volume is not copied; the dump is the consistent backup of it.
Every run creates `stack_<YYYY-MM-DD_HHMMSS>/` in the target directory (default
`~/backup/openwebui-backup`) with a `MANIFEST.txt` (image versions, sizes, restore
commands) and `SHA256SUMS`. Backups contain secrets, so files are created with mode 600.

**Interactive mode** (the default on a terminal): a menu to toggle components, change the
target, retention, and the stop option, followed by a confirmation.

```bash
./backup.sh
```

**Unattended mode** (the default without a terminal): no questions. It also logs to
`<target>/backup.log`, uses a lock so two runs can't overlap, and returns a non-zero
exit code on failure.

```bash
./backup.sh --unattended                      # everything, keep 14 backups
./backup.sh -u --keep 30 --dir /mnt/nas/owui  # other target / retention
./backup.sh -u --skip data                    # without the large data volume
./backup.sh -u --only db,config
./backup.sh -u --stop   # stop open-webui + open-terminal for a fully consistent DB + uploads pair
```

Cron example (daily at 03:30, `crontab -e`):

```cron
30 3 * * * /home/stephan/docker/open-webui-claude/backup.sh --unattended
```

Retention (`--keep N`, default 14, `0` = keep all) only deletes directories named
`stack_*` that the script created. Failed runs stay as `stack_*.incomplete` and are
cleaned up by the next successful run.

If postgres is not running (e.g. the stack is stopped), the dump is created through a
temporary postgres container on the data volume.

### Restore

```bash
./backup.sh --list                 # available backups
./backup.sh --restore              # interactive: pick backup, components, target
```

The interactive restore asks for the backup (newest first), the components, and the
target:

- **Original folder** (from `MANIFEST.txt`). The current stack is backed up first into
  `<backup-dir>/pre-restore/` (the last 5 are kept). Then it is stopped with
  `docker compose down` (volumes are kept), the volumes are wiped and refilled, and the
  database is restored.
- **New folder / location**, on this host or another one. The config is unpacked into
  the new folder and gets its **own volumes**, because Compose derives the volume names
  from the folder name (`<folder>_openwebui_v2_data`, ...). If volumes with that name
  already contain data (the same folder name as an existing stack), the script asks for
  a different project name and writes it as `COMPOSE_PROJECT_NAME` into the target `.env`.

Before anything is changed, the plan is shown and must be confirmed by typing `restore`.
Unattended restores need `--yes`:

```bash
# Newest backup back into the original folder, then start the stack
./backup.sh --restore -u -y --start

# Specific backup into a new folder with its own project name
./backup.sh --restore stack_2026-10-21_114553 -u -y \
    --target /srv/open-webui-copy --project-name owui-copy

# Only the database
./backup.sh --restore -u -y --only db
```

How the restore works:

- Checksums (`SHA256SUMS`) are verified first. A damaged backup is rejected before
  anything is changed.
- Config and volumes are extracted as root in a helper container (the local redis image),
  so ownership is kept (e.g. `searxng/` belongs to the SearXNG container user). Config
  files are overwritten; files that are not in the backup stay in place.
- The database is restored with `pg_restore --exit-on-error` into a **fresh** postgres
  volume through a temporary postgres container (not Compose). This also works while
  another stack with the same container names is running.
- **Running a copy next to the original:** the compose file has fixed `container_name`
  entries and host ports. A restored copy can't start while the original runs, so the
  script reports the conflict and doesn't start it. Stop the original, or change
  `container_name` and ports in the copy's `docker-compose.yml`.
- In a new location, also check `SEARXNG_BASE_URL` and the URLs/ports you use to reach
  Open WebUI.

Keep copies of the backups off this machine (NAS, external disk). A backup on the
same disk does not protect against disk failure.

## Troubleshooting

| Symptom | Cause / fix |
|---------|-------------|
| Open WebUI cannot reach Ollama | Set `OLLAMA_HOST=0.0.0.0` on the host and restart Ollama. Check the firewall for port 11434 from the Docker bridge |
| Web search returns HTTP 403 | `json` is missing under `search.formats` in `searxng/settings.yml` |
| Web search returns no results | An engine is suspended (captcha/rate limit). Check `docker compose logs searxng` |
| Docling "Task Not Found" / 404 | `UVICORN_WORKERS` of docling is not 1 |
| Docling container restarts on large PDFs | `mem_limit` reached. Raise it, or use `"table_mode": "fast"` in `DOCLING_PARAMS` |
| Redis "max number of clients reached" | Make sure `--maxclients`/`--timeout` and `REDIS_HEALTH_CHECK_INTERVAL` are set |
| Compose changes have no effect | PersistentConfig, see [Configuration Notes](#configuration-notes) |
| Poor RAG results after model change | Re-index the knowledge bases |
