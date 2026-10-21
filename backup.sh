#!/usr/bin/env bash
# Backup and restore script for the Open WebUI stack.
#
# Components (each can be selected):
#   db        PostgreSQL dump (pg_dump custom format, consistent while running)
#   data      Open WebUI data volume (uploads, cache, reranker model)
#   redis     Redis data volume (after a synchronous SAVE)
#   terminal  Open Terminal home volume
#   config    Stack folder: compose files, .env, searxng/settings.yml, ...
#             (without *.sql dumps and .git)
#
# The raw Postgres volume is NOT copied - the dump is the consistent backup.
#
# Actions:
#   backup (default)   creates <backup-dir>/stack_<YYYY-MM-DD_HHMMSS>/ with
#                      MANIFEST.txt and SHA256SUMS; retention via --keep
#   --restore [BACKUP] restores a backup into the original folder or into a new
#                      folder/location (--target). Original: stack is stopped and
#                      a safety backup is taken first. New location: gets its own
#                      volumes (project name = folder name or --project-name).
#   --list             lists the available backups
#
# Modes:
#   interactive  (default on a terminal) shows the plan, lets you choose
#                options and asks for confirmation
#   unattended   (default without a terminal, e.g. cron) no questions, logs to
#                <backup-dir>/backup.log or restore.log, non-zero exit on failure.
#                An unattended restore additionally requires --yes.
#
# Cron example (daily backup at 03:30):
#   30 3 * * * /home/stephan/docker/open-webui-claude/backup.sh --unattended

set -Eeuo pipefail
umask 077   # backups contain secrets (.env, DB)
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
STACK_DIR="$SCRIPT_DIR"
BACKUP_DIR="${BACKUP_DIR:-$HOME/backup/openwebui-backup}"
KEEP="${KEEP:-14}"
COMPONENTS_ALL=(db data redis terminal config)
COMPONENTS=("${COMPONENTS_ALL[@]}")
STOP_WEBUI=false
MODE=""
ACTION=backup

# Restore options
RESTORE_FROM=""
RESTORE_TARGET=""
RESTORE_PROJECT=""
RESTORE_START=""          # "" = ask (interactive) / no (unattended)
SAFETY_BACKUP=true
ASSUME_YES=false
FORCE=false

# Component -> backup file
declare -A FILE_OF=(
  [db]=postgres.dump
  [data]=openwebui_data.tar.zst
  [redis]=redis_data.tar.zst
  [terminal]=terminal_data.tar.zst
  [config]=config.tar.zst
)
# Component -> "<service> <mount target>" of its volume in the compose file
declare -A MOUNT_OF=(
  [db]="postgres /var/lib/postgresql/data"
  [data]="open-webui /app/backend/data"
  [redis]="redis /data"
  [terminal]="open-terminal /home/user"
)

usage() {
  cat <<EOF
Usage: $(basename "$0") [options]                    backup (default)
       $(basename "$0") --restore [BACKUP] [options]  restore
       $(basename "$0") --list                        list backups

Modes:
  -i, --interactive      Ask before doing anything (default on a terminal)
  -u, --unattended       No questions, for cron (default without a terminal)

Common options:
  -d, --dir DIR          Backup directory            (default: $BACKUP_DIR)
  -o, --only LIST        Only these components, comma-separated
  -s, --skip LIST        Skip these components, comma-separated

Backup options:
  -k, --keep N           Keep the N newest complete backups, 0 = keep all (default: $KEEP)
      --stack DIR        Stack folder to back up      (default: $SCRIPT_DIR)
      --stop             Stop open-webui + open-terminal during the backup
                         (consistent DB + uploads; ~1-2 min downtime)

Restore options:
  BACKUP                 Backup folder (path or stack_... name), default: newest
  -t, --target DIR       Restore into DIR            (default: original folder from MANIFEST)
  -p, --project-name N   Compose project name for the target (sets COMPOSE_PROJECT_NAME
                         in the target .env) - gives a restored copy its own volumes
      --start / --no-start
                         Start the stack after the restore (unattended default: no)
      --no-safety-backup Don't back up the existing target stack before overwriting it
  -y, --yes              Confirm the restore (required in unattended mode)
      --force            Allow overwriting non-empty volumes in a NEW location

Components: ${COMPONENTS_ALL[*]}
Environment: BACKUP_DIR, KEEP can also be set as variables.
EOF
}

# --- Output -----------------------------------------------------------------
log()  { printf '%s  %s\n' "$(date '+%F %T')" "$*"; }
warn() { log "WARNING: $*" >&2; }
die()  { log "ERROR: $*" >&2; exit 1; }

ask_yes_no() {  # ask_yes_no "question" default(y|n)
  local answer hint="[y/N]"
  [[ $2 == y ]] && hint="[Y/n]"
  read -r -p "$1 $hint " answer
  answer="${answer:-$2}"
  [[ ${answer,,} == y* ]]
}

has_component() { [[ " ${COMPONENTS[*]} " == *" $1 "* ]]; }

remove_component() {
  local c out=()
  for c in "${COMPONENTS[@]}"; do [[ $c == "$1" ]] || out+=("$c"); done
  COMPONENTS=("${out[@]}")
}

validate_list() {
  local c
  for c in ${1//,/ }; do
    [[ " ${COMPONENTS_ALL[*]} " == *" $c "* ]] || die "Unknown component: $c"
  done
}

# --- Arguments --------------------------------------------------------------
while [[ $# -gt 0 ]]; do
  case "$1" in
    -i|--interactive) MODE=interactive ;;
    -u|--unattended)  MODE=unattended ;;
    -d|--dir)         BACKUP_DIR="${2:?--dir needs a value}"; shift ;;
    -k|--keep)        KEEP="${2:?--keep needs a value}"; shift ;;
    -o|--only)        validate_list "${2:?--only needs a value}"; read -ra COMPONENTS <<<"${2//,/ }"; shift ;;
    -s|--skip)        validate_list "${2:?--skip needs a value}"
                      for c in ${2//,/ }; do remove_component "$c"; done; shift ;;
    --stack)          STACK_DIR="$(realpath -m "${2:?--stack needs a value}")"; shift ;;
    --stop)           STOP_WEBUI=true ;;
    --restore)        ACTION=restore
                      if [[ $# -gt 1 && $2 != -* ]]; then RESTORE_FROM="$2"; shift; fi ;;
    --list)           ACTION=list ;;
    -t|--target)      RESTORE_TARGET="$(realpath -m "${2:?--target needs a value}")"; shift ;;
    -p|--project-name) RESTORE_PROJECT="${2:?--project-name needs a value}"; shift ;;
    --start)          RESTORE_START=yes ;;
    --no-start)       RESTORE_START=no ;;
    --no-safety-backup) SAFETY_BACKUP=false ;;
    -y|--yes)         ASSUME_YES=true ;;
    --force)          FORCE=true ;;
    -h|--help)        usage; exit 0 ;;
    *)                usage >&2; exit 2 ;;
  esac
  shift
done

if [[ -z $MODE ]]; then
  [[ -t 0 && -t 1 ]] && MODE=interactive || MODE=unattended
fi
[[ $KEEP =~ ^[0-9]+$ ]] || die "--keep must be a number"
[[ ${#COMPONENTS[@]} -gt 0 ]] || die "No components selected"
if [[ -n $RESTORE_PROJECT && ! $RESTORE_PROJECT =~ ^[a-z0-9][a-z0-9_-]*$ ]]; then
  die "--project-name: only lowercase letters, digits, '_' and '-' allowed"
fi

# --- Docker / compose helpers -----------------------------------------------
compose() { docker compose --project-directory "$STACK_DIR" "$@"; }

# Rendered compose config (JSON) of a stack folder; optional explicit project name
compose_json() {  # compose_json <dir> [project]
  local args=(--project-directory "$1")
  [[ -n ${2:-} ]] && args+=(-p "$2")
  docker compose "${args[@]}" config --format json 2>/dev/null
}

# Real docker volume name of a component, from the rendered compose JSON
volume_of() {  # volume_of <json> <component>
  local svc target
  read -r svc target <<<"${MOUNT_OF[$2]}"
  jq -r --arg s "$svc" --arg t "$target" \
    '. as $r | .services[$s].volumes[]? | select(.type == "volume" and .target == $t)
     | $r.volumes[.source].name // empty' <<<"$1" | head -1
}

# Throwaway helper image with busybox tar; the stack's redis image is local already
helper_image() {  # helper_image <json>
  jq -r '.services.redis.image // "redis:7-alpine"' <<<"$1"
}

volume_exists()   { docker volume inspect "$1" >/dev/null 2>&1; }
volume_nonempty() { # volume_nonempty <volume> <helper-image>
  volume_exists "$1" || return 1
  [[ -n "$(docker run --rm --network none -v "$1":/v:ro "$2" ls -A /v)" ]]
}

# Temporary postgres on a stack's data volume, independent of compose: works
# when the stack is stopped and when its fixed container names are in use by
# another (e.g. the original) stack. Sets TMP_PG, PG_USER, PG_DB.
TMP_PG=""
start_temp_postgres() {  # start_temp_postgres <json> <volume> [postgres -c args...]
  local json="$1" vol="$2" image pass i
  shift 2
  image="$(jq -r .services.postgres.image <<<"$json")"
  PG_USER="$(jq -r '.services.postgres.environment.POSTGRES_USER // "postgres"' <<<"$json")"
  pass="$(jq -r '.services.postgres.environment.POSTGRES_PASSWORD // empty' <<<"$json")"
  PG_DB="$(jq -r '.services.postgres.environment.POSTGRES_DB // empty' <<<"$json")"
  PG_DB="${PG_DB:-$PG_USER}"
  [[ -n $pass ]] || die "POSTGRES_PASSWORD missing in the compose config / .env"

  TMP_PG="owui-tmp-pg-$$"
  log "Starting temporary postgres ($image) on $vol"
  docker run -d --name "$TMP_PG" --network none --shm-size 1g \
    -e POSTGRES_USER="$PG_USER" -e POSTGRES_PASSWORD="$pass" -e POSTGRES_DB="$PG_DB" \
    -v "$vol":/var/lib/postgresql/data "$image" postgres "$@" >/dev/null

  # TCP check: a fresh volume's init phase only listens on the unix socket, so
  # this waits until initialization is really finished
  for ((i = 0; i < 120; i++)); do
    docker exec "$TMP_PG" pg_isready -q -h 127.0.0.1 -U "$PG_USER" -d "$PG_DB" && return 0
    sleep 2
  done
  die "Temporary postgres did not become ready (docker logs $TMP_PG)"
}

stop_temp_postgres() {
  [[ -n $TMP_PG ]] || return 0
  log "Stopping temporary postgres"
  docker stop "$TMP_PG" >/dev/null
  docker rm "$TMP_PG" >/dev/null
  TMP_PG=""
}

stack_has_config() { [[ -f $1/docker-compose.yml || -f $1/compose.yml || -f $1/compose.yaml || -f $1/docker-compose.yaml ]]; }

list_backups() {
  shopt -s nullglob
  local d
  for d in "$BACKUP_DIR"/stack_*; do
    [[ $d == *.incomplete || ! -f $d/MANIFEST.txt ]] || echo "$d"
  done | sort -r
}

manifest_value() { sed -n "s/^$2: *//p" "$1/MANIFEST.txt" | head -1; }

# --- Lock + logging ---------------------------------------------------------
setup_run() {  # setup_run <logname>
  mkdir -p "$BACKUP_DIR"
  if [[ $MODE == unattended ]]; then
    exec > >(tee -a "$BACKUP_DIR/$1") 2>&1
  fi
  # Only one backup/restore at a time (cron + manual run)
  exec 9>"$BACKUP_DIR/.backup.lock"
  flock -n 9 || die "Another backup/restore is already running (lock: $BACKUP_DIR/.backup.lock)"

  command -v docker >/dev/null || die "docker not found"
  docker info >/dev/null 2>&1 || die "Docker daemon not reachable (is the user in the docker group?)"
  command -v zstd >/dev/null || die "zstd not found (sudo apt install zstd)"
  command -v jq >/dev/null || die "jq not found (sudo apt install jq)"
  trap 'log "Error in line $LINENO: $BASH_COMMAND" >&2' ERR
}

# =============================================================================
# Backup
# =============================================================================
backup_menu() {
  local choice i c
  while true; do
    echo
    echo "Open WebUI stack backup"
    echo "  Stack:   $STACK_DIR"
    echo "  Target:  $BACKUP_DIR"
    echo "  Keep:    $KEEP newest complete backups $([[ $KEEP == 0 ]] && echo '(keep all)')"
    echo "  Stop open-webui/open-terminal during backup: $STOP_WEBUI"
    echo
    echo "  Components:"
    for i in "${!COMPONENTS_ALL[@]}"; do
      c="${COMPONENTS_ALL[$i]}"
      printf '    %d) [%s] %s\n' $((i + 1)) "$(has_component "$c" && echo x || echo ' ')" "$c"
    done
    echo
    echo "  1-${#COMPONENTS_ALL[@]} toggle component | d) change target | k) change keep"
    echo "  s) toggle stop | r) run backup | q) quit"
    read -r -p "> " choice
    case "$choice" in
      [1-9])
        c="${COMPONENTS_ALL[$((choice - 1))]:-}"
        [[ -n $c ]] || continue
        if has_component "$c"; then remove_component "$c"; else COMPONENTS+=("$c"); fi ;;
      d) read -r -p "Target directory: " -e -i "$BACKUP_DIR" BACKUP_DIR ;;
      k) read -r -p "Keep N newest (0 = all): " -e -i "$KEEP" KEEP
         [[ $KEEP =~ ^[0-9]+$ ]] || { echo "Not a number."; KEEP=14; } ;;
      s) $STOP_WEBUI && STOP_WEBUI=false || STOP_WEBUI=true ;;
      r) [[ ${#COMPONENTS[@]} -gt 0 ]] || { echo "Select at least one component."; continue; }
         ask_yes_no "Start backup of: ${COMPONENTS[*]}?" y && return 0 ;;
      q) echo "Aborted."; exit 0 ;;
    esac
  done
}

# Tar a named volume read-only through a throwaway container.
backup_volume() {  # backup_volume <volume> <output-file> <helper-image>
  volume_exists "$1" || die "Volume $1 not found"
  log "Volume $1 -> $(basename "$2")"
  docker run --rm --network none -v "$1":/src:ro "$3" tar -C /src -cf - . \
    | zstd -q -T0 -6 -o "$2"
  zstd -q -t "$2"
}

# Runs in a subshell: uses STACK_DIR, BACKUP_DIR, KEEP, COMPONENTS, STOP_WEBUI
do_backup() {
  local json project helper stamp target s d c

  json="$(compose_json "$STACK_DIR")" \
    || die "Could not read compose config in $STACK_DIR (docker-compose.yml / .env missing?)"
  project="$(jq -r .name <<<"$json")"
  helper="$(helper_image "$json")"

  mkdir -p "$BACKUP_DIR"
  stamp="$(date +%F_%H%M%S)"
  target="$BACKUP_DIR/stack_$stamp"
  work="$target.incomplete"   # global: the EXIT trap needs it after the function returned
  mkdir -p "$work"

  STOPPED=()
  trap 'rc=$?
        [[ -z $TMP_PG ]] || docker rm -f "$TMP_PG" >/dev/null 2>&1 || true
        if [[ ${#STOPPED[@]} -gt 0 ]]; then
          log "Restarting ${STOPPED[*]} ..."
          compose start "${STOPPED[@]}" >/dev/null || warn "Restart failed - check: docker compose ps"
        fi
        [[ $rc -eq 0 ]] || log "Backup FAILED (exit $rc). Partial data left in ${work:-?}"' EXIT

  log "=== Backup start: ${COMPONENTS[*]} of $STACK_DIR -> $target ($MODE)"

  if $STOP_WEBUI; then
    for s in open-webui open-terminal; do
      [[ -z "$(compose ps -q --status running "$s" 2>/dev/null)" ]] || STOPPED+=("$s")
    done
    if [[ ${#STOPPED[@]} -gt 0 ]]; then
      log "Stopping ${STOPPED[*]} ..."
      compose stop "${STOPPED[@]}" >/dev/null
    fi
  fi

  if has_component db; then
    if [[ -n "$(compose ps -q --status running postgres 2>/dev/null)" ]]; then
      log "PostgreSQL dump -> ${FILE_OF[db]}"
      compose exec -T postgres sh -c 'pg_dump -U "$POSTGRES_USER" -d "$POSTGRES_DB" -Fc -Z 6' \
        > "$work/${FILE_OF[db]}"
      # Verify: the archive's table of contents must be readable
      compose exec -T postgres pg_restore -l < "$work/${FILE_OF[db]}" > /dev/null \
        || die "Dump verification failed"
    else
      # Stack (or just postgres) is stopped -> dump via a temporary container
      d="$(volume_of "$json" db)"
      volume_nonempty "$d" "$helper" || die "Postgres volume $d missing or empty - nothing to dump"
      start_temp_postgres "$json" "$d"
      log "PostgreSQL dump -> ${FILE_OF[db]}"
      docker exec "$TMP_PG" pg_dump -U "$PG_USER" -d "$PG_DB" -Fc -Z 6 > "$work/${FILE_OF[db]}"
      docker exec -i "$TMP_PG" pg_restore -l < "$work/${FILE_OF[db]}" > /dev/null \
        || die "Dump verification failed"
      stop_temp_postgres
    fi
  fi

  if has_component redis && [[ -n "$(compose ps -q --status running redis 2>/dev/null)" ]]; then
    log "Redis SAVE"
    compose exec -T redis redis-cli SAVE > /dev/null || warn "Redis SAVE failed - backing up files as they are"
  fi

  for c in data redis terminal; do
    has_component "$c" || continue
    backup_volume "$(volume_of "$json" "$c")" "$work/${FILE_OF[$c]}" "$helper"
  done

  if has_component config; then
    log "Stack config -> ${FILE_OF[config]}"
    tar -C "$STACK_DIR" --exclude='./.git' --exclude='*.sql' --exclude='*.sql.*' -cf - . \
      | zstd -q -T0 -6 -o "$work/${FILE_OF[config]}"
    zstd -q -t "$work/${FILE_OF[config]}"
  fi

  # Restart early - manifest and retention don't need the services stopped
  if [[ ${#STOPPED[@]} -gt 0 ]]; then
    log "Restarting ${STOPPED[*]} ..."
    compose start "${STOPPED[@]}" >/dev/null
    STOPPED=()
  fi

  {
    echo "Open WebUI stack backup"
    echo "Created: $(date '+%F %T %z')"
    echo "Host: $(hostname)"
    echo "Stack dir: $STACK_DIR"
    echo "Project: $project"
    echo "Components: ${COMPONENTS[*]}"
    echo "Mode: $MODE (services stopped: $STOP_WEBUI)"
    echo
    echo "Images:"
    compose images 2>/dev/null | sed 's/^/  /' || true
    echo
    echo "Files:"
    (cd "$work" && du -h -- * | sed 's/^/  /')
    cat <<EOF

Restore with the backup script (interactive, asks for the target):
  $SCRIPT_DIR/backup.sh --restore $target
Restore into a new folder:
  backup.sh --restore $target --target /path/to/new-folder
EOF
  } > "$work/MANIFEST.txt"

  (cd "$work" && sha256sum -- * > SHA256SUMS)
  mv "$work" "$target"
  log "Backup complete: $target ($(du -sh "$target" | cut -f1))"

  # Retention - only directories created by this script (stack_*) are touched
  shopt -s nullglob
  for d in "$BACKUP_DIR"/stack_*.incomplete; do
    log "Removing leftover incomplete backup $(basename "$d")"
    rm -rf -- "$d"
  done
  if [[ $KEEP -gt 0 ]]; then
    local complete
    mapfile -t complete < <(printf '%s\n' "$BACKUP_DIR"/stack_* | grep -v '\.incomplete$' | sort -r)
    for d in "${complete[@]:$KEEP}"; do
      log "Retention: removing $(basename "$d")"
      rm -rf -- "$d"
    done
  fi

  log "=== Backup finished"
}

# =============================================================================
# Restore
# =============================================================================
TMP_DIR=""
RESTORE_STARTED=false
restore_cleanup() {
  local rc=$?
  [[ -z $TMP_PG ]] || docker rm -f "$TMP_PG" >/dev/null 2>&1 || true
  [[ -z $TMP_DIR ]] || rm -rf -- "$TMP_DIR"
  if [[ $rc -ne 0 ]] && $RESTORE_STARTED; then
    log "Restore FAILED (exit $rc) - the target may be partially restored."
  fi
}

resolve_backup() {  # resolve_backup <arg> -> path of the backup folder
  local b
  if [[ -z $1 ]]; then
    b="$(list_backups | head -1)"
    [[ -n $b ]] || die "No backups found in $BACKUP_DIR"
  elif [[ -d $1 ]]; then
    b="$(realpath "$1")"
  elif [[ -d $BACKUP_DIR/$1 ]]; then
    b="$BACKUP_DIR/$1"
  else
    die "Backup not found: $1"
  fi
  [[ -f $b/MANIFEST.txt && -f $b/SHA256SUMS ]] || die "$b is not a complete backup (MANIFEST.txt/SHA256SUMS missing)"
  echo "$b"
}

pick_backup_interactive() {
  local backups i choice
  mapfile -t backups < <(list_backups)
  [[ ${#backups[@]} -gt 0 ]] || die "No backups found in $BACKUP_DIR"
  echo
  echo "Available backups in $BACKUP_DIR:"
  for i in "${!backups[@]}"; do
    printf '  %2d) %s  %6s  [%s]\n' $((i + 1)) "$(basename "${backups[$i]}")" \
      "$(du -sh "${backups[$i]}" | cut -f1)" "$(manifest_value "${backups[$i]}" Components)"
  done
  read -r -p "Backup to restore [1]: " choice
  choice="${choice:-1}"
  [[ $choice =~ ^[0-9]+$ && $choice -ge 1 && $choice -le ${#backups[@]} ]] || die "Invalid choice"
  RESTORE_FROM="${backups[$((choice - 1))]}"
}

# Compose JSON of the target. Project name: --project-name if given, else what
# compose derives itself (COMPOSE_PROJECT_NAME in .env, name:, folder name).
render_target_json() {  # render_target_json <config-dir> -> json (uses RESTORE_PROJECT)
  compose_json "$1" "$RESTORE_PROJECT" || die "Could not render compose config from $1"
}

set_env_var() {  # set_env_var <file> <key> <value>
  if [[ -f $1 ]] && grep -q "^$2=" "$1"; then
    sed -i "s|^$2=.*|$2=$3|" "$1"
  elif [[ -s $1 ]]; then
    printf '\n%s=%s\n' "$2" "$3" >> "$1"
  else
    printf '%s=%s\n' "$2" "$3" > "$1"
  fi
}

wipe_and_extract() {  # wipe_and_extract <volume> <archive> <helper> <project> <volume-key>
  if ! volume_exists "$1"; then
    # Labels make compose treat the volume as its own (no "external" warning)
    docker volume create --label "com.docker.compose.project=$4" \
      --label "com.docker.compose.volume=$5" "$1" >/dev/null
  fi
  log "Volume $1 <- $(basename "$2")"
  docker run --rm --network none -v "$1":/dst "$3" \
    sh -c 'find /dst -mindepth 1 -maxdepth 1 -exec rm -rf {} +'
  zstd -dc "$2" | docker run --rm -i --network none -v "$1":/dst "$3" \
    tar --numeric-owner -C /dst -xf -
}

volume_key() {  # volume_key <json> <component> -> compose volume key
  local svc target
  read -r svc target <<<"${MOUNT_OF[$2]}"
  jq -r --arg s "$svc" --arg t "$target" \
    '.services[$s].volumes[]? | select(.type == "volume" and .target == $t) | .source' <<<"$1" | head -1
}

restore_db() {  # restore_db <json> <dump> <helper>
  local json="$1" dump="$2" helper="$3" vol key
  vol="$(volume_of "$json" db)"
  key="$(volume_key "$json" db)"
  jq -e '.services.postgres.environment.POSTGRES_PASSWORD // empty' <<<"$json" >/dev/null \
    || die "POSTGRES_PASSWORD missing in the target compose config / .env"

  # Fresh, empty data directory -> the image initializes user/db from the env
  if ! volume_exists "$vol"; then
    docker volume create --label "com.docker.compose.project=$(jq -r .name <<<"$json")" \
      --label "com.docker.compose.volume=$key" "$vol" >/dev/null
  fi
  log "Volume $vol: wiping for a fresh database"
  docker run --rm --network none -v "$vol":/dst "$helper" \
    sh -c 'find /dst -mindepth 1 -maxdepth 1 -exec rm -rf {} +'

  start_temp_postgres "$json" "$vol" -c maintenance_work_mem=1GB -c max_wal_size=4GB
  log "pg_restore ${FILE_OF[db]} -> database $PG_DB (this can take a while)"
  docker exec -i "$TMP_PG" pg_restore -U "$PG_USER" -d "$PG_DB" --no-owner --exit-on-error < "$dump"
  docker exec "$TMP_PG" psql -U "$PG_USER" -d "$PG_DB" -qtAc 'ANALYZE' >/dev/null
  stop_temp_postgres
}

do_restore() {
  local src orig_dir target new_location cfg_dir json project helper c vol
  local avail=() nonempty=() conflicts=() name owner

  trap restore_cleanup EXIT

  # --- Which backup ---
  if [[ $MODE == interactive && -z $RESTORE_FROM ]]; then
    pick_backup_interactive
  fi
  src="$(resolve_backup "$RESTORE_FROM")"
  orig_dir="$(manifest_value "$src" 'Stack dir')"

  log "Verifying checksums of $(basename "$src") ..."
  (cd "$src" && sha256sum --quiet -c SHA256SUMS) || die "Checksum verification failed - backup is damaged"

  for c in "${COMPONENTS[@]}"; do
    if [[ -f $src/${FILE_OF[$c]} ]]; then avail+=("$c")
    else log "Component $c not in this backup - skipped"; fi
  done
  COMPONENTS=("${avail[@]}")
  [[ ${#COMPONENTS[@]} -gt 0 ]] || die "None of the selected components is in this backup"

  if [[ $MODE == interactive ]] && ! ask_yes_no "Restore all of: ${COMPONENTS[*]}?" y; then
    avail=("${COMPONENTS[@]}")
    COMPONENTS=()
    for c in "${avail[@]}"; do
      if ask_yes_no "  restore $c?" y; then COMPONENTS+=("$c"); fi
    done
    [[ ${#COMPONENTS[@]} -gt 0 ]] || { echo "Nothing selected. Aborted."; exit 0; }
  fi

  # --- Where to ---
  if [[ -z $RESTORE_TARGET && $MODE == interactive ]]; then
    echo
    echo "Restore target:"
    echo "  1) original folder: $orig_dir"
    echo "  2) new folder / location"
    read -r -p "> [1]: " c
    if [[ ${c:-1} == 2 ]]; then
      read -r -p "New folder (absolute path): " -e RESTORE_TARGET
      [[ -n $RESTORE_TARGET ]] || die "No folder given"
      RESTORE_TARGET="$(realpath -m "$RESTORE_TARGET")"
    fi
  fi
  target="${RESTORE_TARGET:-$orig_dir}"
  [[ -n $target ]] || die "Original folder unknown (MANIFEST) - use --target"
  new_location=true
  [[ $target == "$orig_dir" ]] && new_location=false

  if ! has_component config && ! stack_has_config "$target"; then
    die "$target has no compose file and 'config' is not restored - nothing to restore volumes into"
  fi

  # --- Render the target config (from the backup if config is restored) ---
  TMP_DIR="$(mktemp -d)"
  if has_component config; then
    # Same folder name as the target, so compose derives the same project name
    cfg_dir="$TMP_DIR/$(basename "$target")"
    mkdir -p "$cfg_dir"
    zstd -dc "$src/${FILE_OF[config]}" | tar -C "$cfg_dir" -xf - 2>/dev/null
  else
    cfg_dir="$target"
  fi
  json="$(render_target_json "$cfg_dir")"
  project="$(jq -r .name <<<"$json")"
  helper="$(helper_image "$json")"

  for c in db data redis terminal; do
    has_component "$c" || continue
    vol="$(volume_of "$json" "$c")"
    [[ -n $vol ]] || die "No volume for component $c in the target compose config"
    if volume_nonempty "$vol" "$helper"; then nonempty+=("$vol"); fi
  done

  # A new location whose volumes already contain data probably shares the
  # project name with an existing stack (same folder name) -> don't clobber it
  if $new_location && [[ ${#nonempty[@]} -gt 0 ]] && ! $FORCE; then
    if [[ $MODE == interactive ]]; then
      echo
      echo "WARNING: project '$project' already has volumes with data:"
      printf '  %s\n' "${nonempty[@]}"
      echo "They probably belong to an existing stack with the same folder name."
      read -r -p "Project name for the new location (empty = overwrite them): " RESTORE_PROJECT
      if [[ -n $RESTORE_PROJECT ]]; then
        [[ $RESTORE_PROJECT =~ ^[a-z0-9][a-z0-9_-]*$ ]] || die "Invalid project name"
        json="$(render_target_json "$cfg_dir")"
        project="$(jq -r .name <<<"$json")"
        nonempty=()
        for c in db data redis terminal; do
          has_component "$c" || continue
          vol="$(volume_of "$json" "$c")"
          if volume_nonempty "$vol" "$helper"; then nonempty+=("$vol"); fi
        done
      fi
    else
      die "Volumes of project '$project' already contain data (${nonempty[*]}). Use --project-name or --force."
    fi
  fi

  # Fixed container_name entries that are used by ANOTHER project block the start
  while read -r name; do
    [[ -n $name ]] || continue
    owner="$(docker inspect --format '{{index .Config.Labels "com.docker.compose.project"}}' "$name" 2>/dev/null || true)"
    if [[ -n $owner && $owner != "$project" ]] || { [[ -z $owner ]] && docker inspect "$name" >/dev/null 2>&1; }; then
      conflicts+=("$name")
    fi
  done < <(jq -r '.services[].container_name // empty' <<<"$json")

  local do_safety=false
  if $SAFETY_BACKUP && stack_has_config "$target" && { [[ ${#nonempty[@]} -gt 0 ]] || has_component config; }; then
    do_safety=true
  fi

  # --- Summary + confirmation ---
  echo
  echo "Restore plan"
  echo "  Backup:      $src"
  echo "  Created:     $(manifest_value "$src" Created)"
  echo "  Components:  ${COMPONENTS[*]}"
  echo "  Target:      $target $($new_location && echo '(NEW location)' || echo '(original folder)')"
  echo "  Project:     $project"
  [[ ${#nonempty[@]} -eq 0 ]] || echo "  OVERWRITES:  ${nonempty[*]}"
  if has_component config && stack_has_config "$target"; then
    echo "  OVERWRITES:  config files in $target"
  fi
  echo "  Safety backup of the current target first: $do_safety"
  [[ ${#conflicts[@]} -eq 0 ]] || echo "  NOTE:        container names in use by another stack: ${conflicts[*]}
               -> the restored stack cannot be started while that stack runs
                  (stop it, or change container_name/ports in $target/docker-compose.yml)"
  echo

  if [[ $MODE == interactive ]]; then
    local answer
    read -r -p "Type 'restore' to continue: " answer
    [[ $answer == restore ]] || { echo "Aborted."; exit 0; }
  elif ! $ASSUME_YES; then
    die "Unattended restore needs --yes"
  fi

  log "=== Restore start: $(basename "$src") -> $target (project $project, $MODE)"

  # --- Safety backup of the existing target (while it still runs) ---
  if $do_safety; then
    log "Safety backup of the current stack in $target"
    compose_json "$target" >/dev/null \
      || die "Cannot read current config in $target for the safety backup (use --no-safety-backup)"
    ( STACK_DIR="$target"; BACKUP_DIR="$BACKUP_DIR/pre-restore"; KEEP=5
      COMPONENTS=("${COMPONENTS_ALL[@]}"); STOP_WEBUI=false; do_backup ) \
      || die "Safety backup failed - nothing was changed (fix it or use --no-safety-backup)"
  fi
  RESTORE_STARTED=true

  # --- Stop the target stack (keeps volumes) ---
  if stack_has_config "$target" \
     && [[ -n "$(docker compose --project-directory "$target" ps -aq 2>/dev/null)" ]]; then
    log "Stopping the stack in $target (docker compose down, volumes are kept)"
    docker compose --project-directory "$target" down >/dev/null
  fi

  # --- Config ---
  if has_component config; then
    mkdir -p "$target"
    local excludes=()
    # Never overwrite the script that is running right now
    [[ $target == "$SCRIPT_DIR" ]] && excludes=(--exclude ./backup.sh)
    log "Config -> $target"
    # As root in a helper container: keeps ownership (e.g. searxng/ owned by the
    # searxng container user) and can write into such folders
    zstd -dc "$src/${FILE_OF[config]}" | docker run --rm -i --network none \
      -v "$target":/dst "$helper" tar --numeric-owner "${excludes[@]}" -C /dst -xf -
  fi
  if [[ -n $RESTORE_PROJECT ]]; then
    log "Setting COMPOSE_PROJECT_NAME=$RESTORE_PROJECT in $target/.env"
    if [[ -f $target/.env && ! -w $target/.env ]]; then die "$target/.env is not writable"; fi
    set_env_var "$target/.env" COMPOSE_PROJECT_NAME "$RESTORE_PROJECT"
  fi
  # From here on the real target folder is the reference
  json="$(render_target_json "$target")"

  # --- Volumes ---
  for c in data redis terminal; do
    has_component "$c" || continue
    wipe_and_extract "$(volume_of "$json" "$c")" "$src/${FILE_OF[$c]}" "$helper" \
      "$project" "$(volume_key "$json" "$c")"
  done

  # --- Database ---
  if has_component db; then
    restore_db "$json" "$src/${FILE_OF[db]}" "$helper"
  fi

  log "=== Restore finished: $target"

  # --- Start ---
  if [[ -z $RESTORE_START && $MODE == interactive ]]; then
    if [[ ${#conflicts[@]} -gt 0 ]]; then
      RESTORE_START=no
    elif ask_yes_no "Start the stack in $target now?" y; then
      RESTORE_START=yes
    fi
  fi
  if [[ $RESTORE_START == yes ]]; then
    if [[ ${#conflicts[@]} -gt 0 ]]; then
      warn "Not starting: container names in use by another stack (${conflicts[*]})"
    else
      log "Starting the stack (docker compose up -d)"
      docker compose --project-directory "$target" up -d
    fi
  else
    log "Start it with: cd $target && docker compose up -d"
  fi
  if $new_location; then
    log "Note: re-check ports, SEARXNG_BASE_URL and WEBUI_URL for the new location."
  fi
}

# =============================================================================
# Main
# =============================================================================
case "$ACTION" in
  list)
    mapfile -t backups < <(list_backups)
    [[ ${#backups[@]} -gt 0 ]] || { echo "No backups in $BACKUP_DIR"; exit 0; }
    for b in "${backups[@]}"; do
      printf '%s  %6s  [%s]  from %s\n' "$(basename "$b")" "$(du -sh "$b" | cut -f1)" \
        "$(manifest_value "$b" Components)" "$(manifest_value "$b" 'Stack dir')"
    done
    ;;
  backup)
    [[ $MODE == interactive ]] && backup_menu
    setup_run backup.log
    ( do_backup )
    ;;
  restore)
    setup_run restore.log
    do_restore
    ;;
esac
