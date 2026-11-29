#!/usr/bin/env bash
# plex-nfs-watcher — trigger Plex partial library scans from inotify events.
#
# Plex only notices new media on local disks through inotify. On NFS/SMB/CIFS
# mounts (or bind-mounted remote shares inside Docker) inotify never fires, so
# new files sit there until the next scheduled scan. This watcher runs on the
# machine that owns the disks and asks Plex to refresh just the changed path.
#
# Design notes:
#   * never die on a problem a restart cannot fix: stay up, keep the queue,
#     keep retrying, and report the reason through the Docker healthcheck
#     (`watch.sh --health`), so `docker ps` shows "unhealthy" and
#     `docker inspect` shows why;
#   * partial scans only (refresh?path=...), never a full library scan unless
#     the kernel tells us events were dropped (OVERFLOW);
#   * libraries and their paths are read from the Plex API, not hardcoded.
#
# Licensed MIT.

set -uo pipefail

VERSION="3.1"

STATUS=/tmp/plex-nfs-watcher.status
STALE_AFTER=90   # seconds without a heartbeat before --health reports a stall

# ------------------------------------------------------------- healthcheck ---
# The main loop writes "<epoch>\n<state>" to $STATUS; state is "ok" or the
# reason it is not. Docker stores this output, so the reason is visible in
# `docker inspect` and in anything that reads container health.

if [ "${1:-}" = "--health" ]; then
  if [ ! -r "$STATUS" ]; then echo "starting: no status written yet"; exit 1; fi
  { IFS= read -r stamp; IFS= read -r state; } < "$STATUS"
  case "${stamp:-}" in ''|*[!0-9]*) echo "status file is corrupt"; exit 1 ;; esac
  printf -v now_s '%(%s)T' -1
  if [ $(( now_s - stamp )) -gt "$STALE_AFTER" ]; then
    echo "main loop stalled: no heartbeat for $(( now_s - stamp ))s"
    exit 1
  fi
  echo "${state:-unknown}"
  [ "${state:-}" = "ok" ]
  exit
fi

log() { printf '%(%F %T)T %s\n' -1 "$*"; }
err() { printf '%(%F %T)T ERROR %s\n' -1 "$*" >&2; }
now() { printf -v NOW '%(%s)T' -1; }
# sleep that a SIGTERM can interrupt (bash only runs traps between commands)
nap() { sleep "$1" & wait $! 2>/dev/null; }

trim() {
  local s="$1"
  s="${s#"${s%%[![:space:]]*}"}"
  s="${s%"${s##*[![:space:]]}"}"
  printf '%s' "$s"
}

# ------------------------------------------------------------------ status ---

declare -A PROBLEM=()   # start|config|plex|inotify|scan -> human reason
LAST_STATE=""
LAST_BEAT=0

problem() { PROBLEM["$1"]="$2"; }
solved()  { unset "PROBLEM[$1]"; }

# Write the status file when the state changes, and every 15s as a heartbeat.
beat() {
  local state="" k
  for k in start config plex inotify scan; do
    [ -n "${PROBLEM[$k]:-}" ] && state+="${state:+; }${PROBLEM[$k]}"
  done
  [ -n "$state" ] || state="ok"
  now
  if [ "$state" != "$LAST_STATE" ]; then
    case "$state" in
      ok) log "status: healthy" ;;
      starting) ;;
      *) err "status: unhealthy: ${state}" ;;
    esac
    LAST_STATE="$state"
  elif [ $(( NOW - LAST_BEAT )) -lt 15 ]; then
    return 0
  fi
  LAST_BEAT=$NOW
  printf '%s\n%s\n' "$NOW" "$state" > "${STATUS}.tmp" && mv "${STATUS}.tmp" "$STATUS"
}

# A configuration error that only recreating the container can fix: stay up
# and unhealthy with the reason, instead of restarting in a loop.
hold() {
  solved start
  problem config "$1"
  while :; do beat; nap 10; done
}

INO_PID=""
stop_inotify() {
  [ -n "$INO_PID" ] || return 0
  kill "$INO_PID" 2>/dev/null
  wait "$INO_PID" 2>/dev/null
  INO_PID=""
}

trap 'log "stopping"; stop_inotify; exit 0' TERM INT

# ---------------------------------------------------------------- settings ---

PLEX_HOST="${PLEX_HOST:-127.0.0.1}"
PLEX_PORT="${PLEX_PORT:-32400}"
PLEX_URL="${PLEX_URL:-http://${PLEX_HOST}:${PLEX_PORT}}"
PLEX_URL="${PLEX_URL%/}"
PLEX_TOKEN="${PLEX_TOKEN:-}"

DEBOUNCE="${DEBOUNCE:-20}"               # wait after an add before scanning
DELETE_DEBOUNCE="${DELETE_DEBOUNCE:-5}"  # wait after a delete before scanning
COOLDOWN="${COOLDOWN:-60}"               # min seconds between scans of one path
REDISCOVER="${REDISCOVER:-600}"          # seconds between library re-reads
RETRY_EVERY=60                           # re-read / retry pace while unhealthy

# Path translation, because Plex and this container see the same media through
# different mount points: "PLEX_PATH=LOCAL_PATH;PLEX_PATH2=LOCAL_PATH2".
# Example: "/ssd=/volume3/BIBLIOTECA SSD;/media=/volume1/BIBLIOTECA"
# A Plex path that matches no entry is used as is.
PREFIXES="${PREFIXES:-}"

# Only watch these library section ids ("1,4"). Empty = every library.
SECTIONS="${SECTIONS:-}"
SECTIONS="${SECTIONS//[[:space:]]/}"

# Extra glob patterns to ignore, matched against the full local path:
# "*/incomplete/*;*/To sort/*"
IGNORE="${IGNORE:-}"

# File extensions that trigger a scan (folders and deletions always do).
EXTENSIONS="${EXTENSIONS:-mkv mk3d mp4 avi m4v mov ts m2ts mts wmv mpg mpeg iso img vob flv webm ogm rmvb 3gp strm srt sub idx ass ssa vtt smi mp3 flac m4a m4b ogg opus wav aac wma aiff ape dsf}"

log "plex-nfs-watcher ${VERSION} -> ${PLEX_URL} (adds ${DEBOUNCE}s, deletes ${DELETE_DEBOUNCE}s, cooldown ${COOLDOWN}s)"
problem start "starting"
beat

[ -n "$PLEX_TOKEN" ] || hold "PLEX_TOKEN is not set (see .env-example)"

for v in DEBOUNCE DELETE_DEBOUNCE COOLDOWN REDISCOVER; do
  case "${!v}" in ''|*[!0-9]*) hold "${v}='${!v}' must be a whole number of seconds" ;; esac
done

declare -a EXT_LIST=()
read -r -a EXT_LIST <<< "${EXTENSIONS//,/ }"
EXT_LIST=("${EXT_LIST[@]#.}")
[ "${#EXT_LIST[@]}" -gt 0 ] || hold "EXTENSIONS is empty"
EXTS_RE="$(IFS='|'; printf '%s' "${EXT_LIST[*],,}")"
EXTS_RE="\\.(${EXTS_RE})\$"

declare -a IGNORE_PATTERNS=()
if [ -n "$IGNORE" ]; then
  declare -a raw_patterns=()
  IFS=';' read -r -a raw_patterns <<< "$IGNORE"
  for pat in "${raw_patterns[@]}"; do
    pat="$(trim "$pat")"
    [ -n "$pat" ] && IGNORE_PATTERNS+=("$pat")
  done
fi

# ------------------------------------------------------------------ helpers ---

ignore() {
  local pat
  case "$1" in
    # NAS metadata, snapshots and recycle bins (Synology, QNAP, generic)
    */@eaDir|*/@eaDir/*|*/\#snapshot*|*/.@__thumb*|*/@tmp/*|*@[Rr]ecycle*|*/\#recycle*|*/.Trash-*|*/lost+found/*) return 0 ;;
    # downloads in progress
    *.part|*.!qB|*.tmp|*.crdownload|*~) return 0 ;;
  esac
  for pat in "${IGNORE_PATTERNS[@]}"; do
    # shellcheck disable=SC2254  # the pattern is meant to be a glob
    case "$1" in $pat) return 0 ;; esac
  done
  return 1
}

# Parse PREFIXES into PREFIX_MAP ("length|plex|local"), longest Plex prefix
# first so that /media/EXTRA wins over /media.
declare -a PREFIX_MAP=()

parse_prefixes() {
  local item plex local_path
  local -a items=()
  [ -n "$PREFIXES" ] || return 0
  IFS=';' read -r -a items <<< "$PREFIXES"
  for item in "${items[@]}"; do
    item="$(trim "$item")"
    [ -n "$item" ] || continue
    plex="${item%%=*}"
    local_path="${item#*=}"
    if [ "$plex" = "$item" ] || [ -z "$local_path" ]; then
      hold "PREFIXES entry '${item}' is not of the form PLEX_PATH=LOCAL_PATH"
    fi
    case "$plex" in /*) ;; *) hold "PREFIXES: '${plex}' must be an absolute path" ;; esac
    case "$local_path" in /*) ;; *) hold "PREFIXES: '${local_path}' must be an absolute path" ;; esac
    plex="${plex%/}"; local_path="${local_path%/}"
    PREFIX_MAP+=("${#plex}|${plex}|${local_path}")
  done
  if [ "${#PREFIX_MAP[@]}" -gt 1 ]; then
    mapfile -t PREFIX_MAP < <(printf '%s\n' "${PREFIX_MAP[@]}" | sort -t'|' -k1,1nr)
  fi
}

# Plex path -> local path, in LOCAL. Identity when no prefix matches.
plex_to_local() {
  local plex="$1" row rest pre nas
  for row in "${PREFIX_MAP[@]}"; do
    rest="${row#*|}"; pre="${rest%%|*}"; nas="${rest#*|}"
    case "$plex" in
      "$pre"|"$pre"/*) LOCAL="${nas}${plex#"$pre"}"; return 0 ;;
    esac
  done
  LOCAL="$plex"
}

# Read the libraries from Plex into ROOTS ("local_root|plex_root|section").
# Never exits: records what is wrong in PROBLEM and keeps the previous ROOTS
# when Plex cannot be asked. Sets CHANGED=1 when the set of paths changed.
declare -a ROOTS=()
SIGNATURE="-"
CHANGED=0

discover() {
  local out rc code json key plex title n=0 missing="" new_sig
  local -a NEW=()

  out=$(curl -s --max-time 30 -H "Accept: application/json" \
      -H "X-Plex-Token: ${PLEX_TOKEN}" -w '\n%{http_code}' \
      "${PLEX_URL}/library/sections" 2>/dev/null); rc=$?
  code="${out##*$'\n'}"; json="${out%$'\n'*}"
  if [ "$rc" -ne 0 ] || [ "$code" = "000" ]; then
    problem plex "cannot reach Plex at ${PLEX_URL} (curl exit ${rc})"; return 1
  elif [ "$code" = "401" ]; then
    problem plex "Plex rejected PLEX_TOKEN (http 401)"; return 1
  elif [ "$code" != "200" ]; then
    problem plex "Plex answered http ${code} to /library/sections"; return 1
  elif ! jq -e '.MediaContainer' >/dev/null 2>&1 <<< "$json"; then
    problem plex "unexpected answer from ${PLEX_URL}/library/sections (is it a Plex server?)"; return 1
  fi
  solved plex

  while IFS=$'\t' read -r key plex title; do
    [ -n "$key" ] && [ -n "$plex" ] || continue
    if [ -n "$SECTIONS" ]; then
      case ",${SECTIONS}," in *",${key},"*) ;; *) continue ;; esac
    fi
    plex="${plex%/}"
    plex_to_local "$plex"
    if [ ! -d "$LOCAL" ]; then
      missing+="${missing:+, }'${title}' (section ${key}): Plex path '${plex}' should be '${LOCAL}' here"
      continue
    fi
    NEW+=("${LOCAL}|${plex}|${key}")
    n=$((n + 1))
  done < <(jq -r '.MediaContainer.Directory[]? | .key as $k | .title as $t | .Location[]? | [$k, .path, $t] | @tsv' <<< "$json")

  if [ -n "$missing" ]; then
    problem config "library folders not found in this container: ${missing}. Check PREFIXES and the volumes"
  elif [ "$n" -eq 0 ]; then
    problem config "Plex reports no library to watch${SECTIONS:+ (SECTIONS=${SECTIONS})}"
  else
    solved config
  fi

  new_sig=$(printf '%s\n' "${NEW[@]}" | sort)
  if [ "$new_sig" != "$SIGNATURE" ]; then
    ROOTS=("${NEW[@]}")
    SIGNATURE="$new_sig"
    CHANGED=1
    log "watching ${n} library path(s)"
    for key in "${ROOTS[@]}"; do log "  ${key%%|*}"; done
  fi
  return 0
}

# Local path -> DESTS ("section|plex_path"), pointing at the folder directly
# under the library root so Plex rescans one show/film instead of the whole
# section. A path can belong to several libraries: all of them are returned.
declare -a DESTS=()

local_to_plex() {
  local p="$1" row r plex sec d rel rest
  DESTS=()
  for row in "${ROOTS[@]}"; do
    r="${row%%|*}"; rest="${row#*|}"; plex="${rest%|*}"; sec="${rest##*|}"
    case "$p" in
      "$r"|"$r"/*)
        d="$p"
        [ -d "$d" ] || d="${d%/*}"
        # after a delete, climb to the closest folder that still exists
        while [ ! -d "$d" ] && [ "$d" != "$r" ] && [ -n "$d" ]; do d="${d%/*}"; done
        rel="${d#"$r"}"; rel="${rel#/}"; rel="${rel%%/*}"
        if [ -n "$rel" ]; then DESTS+=("${sec}|${plex}/${rel}")
        else DESTS+=("${sec}|${plex}"); fi ;;
    esac
  done
  [ "${#DESTS[@]}" -gt 0 ]
}

FIFO=/tmp/plex-nfs-watcher.fifo
RETRIES=/tmp/plex-nfs-watcher.retries
SCAN_OK=/tmp/plex-nfs-watcher.scan-ok
SCAN_ERR=/tmp/plex-nfs-watcher.scan-err
INO_ERR=/tmp/plex-nfs-watcher.inotify-err

# Ask Plex for a partial scan of one path. Runs in the background. Three
# attempts; if all fail the request is appended to $RETRIES and requeued by
# the main loop, so nothing is lost while Plex is down.
trigger() {
  local sec="$1" path="$2" code attempt
  for attempt in 1 2 3; do
    code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 30 -G \
        "${PLEX_URL}/library/sections/${sec}/refresh" \
        --data-urlencode "path=${path}" -H "X-Plex-Token: ${PLEX_TOKEN}" 2>/dev/null)
    if [ "$code" = "200" ]; then
      log "OK   sec=${sec} path=${path}"
      : > "$SCAN_OK"
      return 0
    fi
    err "scan failed (attempt ${attempt}/3) sec=${sec} path=${path} http=${code:-no_response}"
    [ "$attempt" -lt 3 ] && sleep $(( attempt * 5 ))
  done
  printf 'http %s\n' "${code:-no_response}" > "$SCAN_ERR"
  printf '%s|%s\n' "$sec" "$path" >> "$RETRIES"
  return 1
}

declare -A DUE=() LAST=() INODE=()

# The kernel dropped events (fs.inotify.max_queued_events): rescan every root.
scan_all() {
  local row rest
  now
  for row in "${ROOTS[@]}"; do
    rest="${row#*|}"
    DUE["${rest##*|}|${rest%|*}"]=$(( NOW + 5 ))
  done
  log "OVERFLOW: the kernel dropped events, queued all ${#ROOTS[@]} roots for a scan (in 5s)"
}

# Pick up what the background triggers reported: a success clears the scan
# problem, failures are requeued and reported.
collect_scan_results() {
  local line tmp n=0
  if [ -e "$SCAN_OK" ]; then rm -f "$SCAN_OK"; solved scan; fi
  [ -s "$RETRIES" ] || return 0
  tmp="${RETRIES}.proc"
  mv "$RETRIES" "$tmp" 2>/dev/null || return 0
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    DUE["$line"]=$(( NOW + RETRY_EVERY ))
    n=$((n + 1))
    log "retry scheduled ${line} (in ${RETRY_EVERY}s)"
  done < "$tmp"
  rm -f "$tmp"
  [ "$n" -gt 0 ] && problem scan "Plex is not accepting scan requests (last answer: $(head -1 "$SCAN_ERR" 2>/dev/null)); queued scans are retried every ${RETRY_EVERY}s"
}

fire_due() {
  local k sec path delay
  for k in "${!DUE[@]}"; do
    [ "$NOW" -ge "${DUE[$k]}" ] || continue
    sec="${k%%|*}"; path="${k#*|}"
    if [ $(( NOW - ${LAST[$k]:-0} )) -lt "$COOLDOWN" ]; then
      # inside the cooldown we postpone instead of dropping the event
      delay=$(( ${LAST[$k]} + COOLDOWN - NOW ))
      DUE[$k]=$(( NOW + delay ))
      log "cooldown: postponing ${k} ${delay}s"
      continue
    fi
    LAST[$k]=$NOW
    unset 'DUE[$k]'
    trigger "$sec" "$path" &
  done
}

# Forget queued scans of libraries that no longer exist in Plex.
purge_due() {
  local k row known
  for k in "${!DUE[@]}"; do
    known=0
    for row in "${ROOTS[@]}"; do
      [ "${row##*|}" = "${k%%|*}" ] && { known=1; break; }
    done
    [ "$known" = "1" ] || unset 'DUE[$k]'
  done
}

# ----------------------------------------------------------------- inotify ---

# inotify watches inodes: if a volume is unmounted and mounted again, the
# watches point to dead inodes while the process keeps running happily and
# receives nothing. Compare inodes once a minute and restart if they moved.
save_inodes() {
  local row r
  INODE=()
  for row in "${ROOTS[@]}"; do
    r="${row%%|*}"
    INODE["$r"]=$(stat -c %i "$r" 2>/dev/null || echo 0)
  done
}

inodes_moved() {
  local r cur
  for r in "${!INODE[@]}"; do
    cur=$(stat -c %i "$r" 2>/dev/null || echo 0)
    if [ "$cur" = "0" ] || [ "$cur" != "${INODE[$r]}" ]; then
      log "path ${r} is no longer the same inode (${INODE[$r]} -> ${cur})"
      return 0
    fi
  done
  return 1
}

INO_STARTED=0
INO_READY=0

start_inotify() {
  local -a dirs=()
  local row
  stop_inotify
  now; INO_STARTED=$NOW; INO_READY=0
  : > "$INO_ERR"
  [ "${#ROOTS[@]}" -gt 0 ] || return 0
  for row in "${ROOTS[@]}"; do dirs+=("${row%%|*}"); done
  mapfile -t dirs < <(printf '%s\n' "${dirs[@]}" | sort -u)
  log "setting up inotify watches on ${#dirs[@]} path(s)"
  # Not --quiet: "Watches established." on stderr tells us when it is ready.
  # `create` is needed for files too: hardlinks (Sonarr/Radarr imports) emit
  # nothing else.
  inotifywait -m -r -e close_write,create,delete,moved_from,moved_to \
      --format '%e|%w%f' "${dirs[@]}" > "$FIFO" 2>"$INO_ERR" &
  INO_PID=$!
  save_inodes
}

# Keep inotifywait running and reflect its state in PROBLEM.
supervise_inotify() {
  local msg
  if [ "${#ROOTS[@]}" -eq 0 ]; then
    solved inotify   # nothing to watch: the config/plex problem says why
    return 0
  fi
  if [ -n "$INO_PID" ] && kill -0 "$INO_PID" 2>/dev/null; then
    if [ "$INO_READY" = "0" ]; then
      if grep -q 'Watches established' "$INO_ERR" 2>/dev/null; then
        INO_READY=1
        solved inotify
        log "inotify watches established"
      else
        problem inotify "setting up inotify watches (large libraries take a while)"
      fi
    fi
    return 0
  fi
  msg=$(grep -v -e '^Setting up watches' -e '^Watches established' "$INO_ERR" 2>/dev/null | tail -1)
  case "$msg" in
    *"upper limit on inotify watches"*) msg+=" Raise fs.inotify.max_user_watches on the host." ;;
  esac
  problem inotify "inotifywait is not running: ${msg:-no error output}"
  if [ $(( NOW - INO_STARTED )) -ge 30 ]; then
    log "restarting inotifywait"
    start_inotify
  fi
}

# ------------------------------------------------------------------- start ---

parse_prefixes
[ "${#PREFIX_MAP[@]}" -gt 0 ] || log "no PREFIXES set: library paths are expected to be identical in Plex and in this container"

rm -f "$FIFO" "$RETRIES" "$SCAN_OK" "$SCAN_ERR"
mkfifo "$FIFO" || hold "cannot create ${FIFO}"
: > "$RETRIES"
exec 3<> "$FIFO"

LAST_DISCOVERY=0
LAST_INODE_CHECK=0
solved start

while :; do
  if IFS= read -r -t 2 -u 3 line; then
    ev="${line%%|*}"; path="${line#*|}"
    if [[ "$ev" == *Q_OVERFLOW* ]]; then
      scan_all
    elif ! ignore "$path"; then
      base="${path##*/}"; action=add; ok=0
      case "$ev" in
        *DELETE*|*MOVED_FROM*) ok=1; action=delete ;;
        # A folder appearing at once (the downloader renaming it into place)
        # emits no events for the files inside: scan the folder itself.
        *ISDIR*) ok=1 ;;
        *) [[ "${base,,}" =~ $EXTS_RE ]] && ok=1 ;;
      esac
      if [ "$ok" = "1" ] && local_to_plex "$path"; then
        if [ "$action" = "delete" ]; then wait_for="$DELETE_DEBOUNCE"; else wait_for="$DEBOUNCE"; fi
        now
        for dest in "${DESTS[@]}"; do
          DUE["$dest"]=$(( NOW + wait_for ))
          log "ev ${ev} ${path}  ->  queued ${dest} (in ${wait_for}s)"
        done
      fi
    fi
  fi

  now

  # Re-read the libraries: every REDISCOVER seconds when all is well, every
  # RETRY_EVERY while Plex or the configuration is failing.
  interval="$REDISCOVER"
  if [ -n "${PROBLEM[plex]:-}" ] || [ -n "${PROBLEM[config]:-}" ]; then interval="$RETRY_EVERY"; fi
  if [ $(( NOW - LAST_DISCOVERY )) -ge "$interval" ]; then
    LAST_DISCOVERY=$NOW
    CHANGED=0
    discover
    if [ "$CHANGED" = "1" ]; then
      purge_due
      start_inotify
    fi
    now
  fi

  if [ $(( NOW - LAST_INODE_CHECK )) -ge 60 ]; then
    LAST_INODE_CHECK=$NOW
    if [ -n "$INO_PID" ] && inodes_moved; then
      log "restarting inotifywait to watch the new inodes"
      start_inotify
    fi
  fi

  supervise_inotify
  fire_due
  collect_scan_results
  beat
done
