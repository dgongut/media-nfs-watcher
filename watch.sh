#!/usr/bin/env bash
# media-nfs-watcher — trigger Plex, Jellyfin or Emby library scans from inotify events.
#
# Plex and Jellyfin only notice new media on local disks through inotify. On
# NFS/SMB/CIFS mounts (or bind-mounted remote shares inside Docker) inotify
# never fires, so new files sit there until the next scheduled scan. This
# watcher runs on the machine that owns the disks and asks the media server to
# refresh just the changed path.
#
# The servers speak different APIs, so the script picks a backend:
#   SERVER=plex | jellyfin | emby   with SERVER_URL and SERVER_TOKEN
# Emby and Jellyfin share the API family. The older per-server variables
# (PLEX_TOKEN, JF_TOKEN, EMBY_TOKEN and their URLs) keep working, and with
# them SERVER may be left out.
#
# Design notes:
#   * never die on a problem a restart cannot fix: stay up, keep the queue,
#     keep retrying, and report the reason through the Docker healthcheck
#     (`watch.sh --health`), so `docker ps` shows "unhealthy" and
#     `docker inspect` shows why;
#   * partial scans (one folder, one show) whenever the server can take one;
#     Plex always can, Jellyfin needs the library item for a folder it does
#     not know yet. Everything is rescanned only when the kernel tells us
#     events were dropped (OVERFLOW);
#   * libraries and their paths are read from the server API, not hardcoded.
#
# Licensed MIT.

set -uo pipefail

VERSION="3.4.0"

STATUS=/tmp/media-nfs-watcher.status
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

declare -A PROBLEM=()   # start|config|server|inotify|scan -> human reason
LAST_STATE=""
LAST_BEAT=0

problem() { PROBLEM["$1"]="$2"; }
solved()  { unset "PROBLEM[$1]"; }

# Write the status file when the state changes, and every 15s as a heartbeat.
beat() {
  local state="" k
  for k in start config server inotify scan; do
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

SERVER="${SERVER:-auto}"
SERVER="${SERVER,,}"

# One server at a time, so one pair of variables: SERVER_URL and SERVER_TOKEN.
# The names from before the watcher spoke to three servers (PLEX_*, JF_* /
# JELLYFIN_*, EMBY_*) still work, and with them SERVER can stay unset: the
# name of the token says which server it is.
SERVER_TOKEN="${SERVER_TOKEN:-}"
PLEX_TOKEN="${PLEX_TOKEN:-}"
JF_TOKEN="${JF_TOKEN:-${JELLYFIN_TOKEN:-${JELLYFIN_API_KEY:-}}}"
EMBY_TOKEN="${EMBY_TOKEN:-${EMBY_API_KEY:-}}"

case "$SERVER" in
  plex|jellyfin|emby) BACKEND="$SERVER" ;;
  auto)
    [ -z "$SERVER_TOKEN" ] || hold "SERVER_TOKEN is set but SERVER is not: use SERVER=plex, SERVER=jellyfin or SERVER=emby"
    case "${PLEX_TOKEN:+p}${JF_TOKEN:+j}${EMBY_TOKEN:+e}" in
      p) BACKEND=plex ;;
      j) BACKEND=jellyfin ;;
      e) BACKEND=emby ;;
      '') hold "set SERVER (plex, jellyfin or emby), SERVER_URL and SERVER_TOKEN" ;;
      *) hold "more than one of PLEX_TOKEN, JF_TOKEN and EMBY_TOKEN is set: choose with SERVER=plex, SERVER=jellyfin or SERVER=emby" ;;
    esac ;;
  *) hold "SERVER='${SERVER}' is not valid: use plex, jellyfin or emby" ;;
esac

case "$BACKEND" in
  plex)
    TOKEN="$PLEX_TOKEN"; TOKEN_NAME=PLEX_TOKEN; DEFAULT_PORT=32400
    OLD_URL="${PLEX_URL:-}"; OLD_HOST="${PLEX_HOST:-}"; OLD_PORT="${PLEX_PORT:-}" ;;
  jellyfin)
    TOKEN="$JF_TOKEN"; TOKEN_NAME=JF_TOKEN; DEFAULT_PORT=8096
    OLD_URL="${JF_URL:-${JELLYFIN_URL:-}}"; OLD_HOST="${JF_HOST:-${JELLYFIN_HOST:-}}"; OLD_PORT="${JF_PORT:-${JELLYFIN_PORT:-}}" ;;
  emby)
    TOKEN="$EMBY_TOKEN"; TOKEN_NAME=EMBY_TOKEN; DEFAULT_PORT=8096
    OLD_URL="${EMBY_URL:-}"; OLD_HOST="${EMBY_HOST:-}"; OLD_PORT="${EMBY_PORT:-}" ;;
esac
if [ -n "$SERVER_TOKEN" ]; then TOKEN="$SERVER_TOKEN"; TOKEN_NAME=SERVER_TOKEN; fi
[ -n "$TOKEN" ] || hold "SERVER=${BACKEND} but SERVER_TOKEN is not set"

SERVER_HOST="${SERVER_HOST:-${OLD_HOST:-127.0.0.1}}"
SERVER_PORT="${SERVER_PORT:-${OLD_PORT:-${DEFAULT_PORT}}}"
URL="${SERVER_URL:-${OLD_URL:-http://${SERVER_HOST}:${SERVER_PORT}}}"
URL="${URL%/}"

# Every server is asked for JSON, through different auth headers. Emby and
# Jellyfin share the API used here (Jellyfin is a fork of Emby).
case "$BACKEND" in
  plex)
    AUTH=(-H "Accept: application/json" -H "X-Plex-Token: ${TOKEN}")
    LIBRARIES_ENDPOINT=/library/sections ;;
  emby)
    AUTH=(-H "Accept: application/json" -H "X-Emby-Token: ${TOKEN}")
    LIBRARIES_ENDPOINT=/Library/VirtualFolders ;;
  jellyfin)
    # Older Jellyfin releases only know X-Emby-Token and 12.x rejects it
    # without Authorization; sending both keeps one image working from 10.8.
    AUTH=(-H "Accept: application/json"
          -H "Authorization: MediaBrowser Token=\"${TOKEN}\""
          -H "X-Emby-Token: ${TOKEN}")
    LIBRARIES_ENDPOINT=/Library/VirtualFolders ;;
esac

DEBOUNCE="${DEBOUNCE:-20}"               # wait after an add before scanning
DELETE_DEBOUNCE="${DELETE_DEBOUNCE:-5}"  # wait after a delete before scanning
COOLDOWN="${COOLDOWN:-60}"               # min seconds between scans of one path
MOVE_GAP="${MOVE_GAP:-30}"               # head start of an add scan over a delete scan
MOVE_HOLD_MAX=900                        # a delete scan never waits longer than this
REDISCOVER="${REDISCOVER:-600}"          # seconds between library re-reads
RETRY_EVERY=60                           # re-read / retry pace while unhealthy

# Path translation, because the server and this container see the same media
# through different mount points: "SERVER_PATH=LOCAL_PATH;SERVER_PATH2=LOCAL".
# Examples: "/ssd=/volume3/BIBLIOTECA SSD;/media=/volume1/BIBLIOTECA"  (Plex)
#           "/Videos=/volume1/Biblioteca"                             (Jellyfin)
# A server path that matches no entry is used as is.
PREFIXES="${PREFIXES:-}"

# Only watch these libraries: ids or names, comma separated. Empty = all.
# Plex uses section ids ("1,4"); Jellyfin accepts ids or names ("TV Shows").
# Names are compared without case; spaces inside a name are kept.
SECTIONS="${SECTIONS:-}"

# Extra glob patterns to ignore, matched against the full local path:
# "*/incomplete/*;*/To sort/*"
IGNORE="${IGNORE:-}"

# File extensions that trigger a scan (folders and deletions always do).
EXTENSIONS="${EXTENSIONS:-mkv mk3d mp4 avi m4v mov ts m2ts mts wmv mpg mpeg iso img vob flv webm ogm rmvb 3gp strm srt sub idx ass ssa vtt smi mp3 flac m4a m4b ogg opus wav aac wma aiff ape dsf}"

log "media-nfs-watcher ${VERSION} (${BACKEND}) -> ${URL} (adds ${DEBOUNCE}s, deletes ${DELETE_DEBOUNCE}s, cooldown ${COOLDOWN}s)"
problem start "starting"
beat

for v in DEBOUNCE DELETE_DEBOUNCE COOLDOWN MOVE_GAP REDISCOVER; do
  case "${!v}" in ''|*[!0-9]*) hold "${v}='${!v}' must be a whole number of seconds" ;; esac
done

declare -a EXT_LIST=()
read -r -a EXT_LIST <<< "${EXTENSIONS//,/ }"
EXT_LIST=("${EXT_LIST[@]#.}")
[ "${#EXT_LIST[@]}" -gt 0 ] || hold "EXTENSIONS is empty"
EXTS_RE="$(IFS='|'; printf '%s' "${EXT_LIST[*],,}")"
EXTS_RE="\\.(${EXTS_RE})\$"

declare -a SECTION_LIST=()
if [ -n "$SECTIONS" ]; then
  declare -a raw_sections=()
  IFS=',' read -r -a raw_sections <<< "$SECTIONS"
  for sec in "${raw_sections[@]}"; do
    sec="$(trim "$sec")"
    [ -n "$sec" ] && SECTION_LIST+=("${sec,,}")
  done
fi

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
  local pat row r rel="$1" best=0
  case "$1" in
    # NAS metadata, snapshots and recycle bins (Synology, QNAP, generic)
    */@eaDir|*/@eaDir/*|*/\#snapshot*|*/.@__thumb*|*/@tmp/*|*@[Rr]ecycle*|*/\#recycle*|*/.Trash-*|*/lost+found/*) return 0 ;;
    # downloads in progress
    *.part|*.!qB|*.tmp|*.crdownload|*~) return 0 ;;
  esac
  # Hidden files and folders: both servers skip them, and download clients
  # probe the library with dotfiles (dropbot's .NNN.write-test.dropbot-part
  # made every deletion look like new media). Only below the library root: a
  # library that itself lives under a hidden folder is still watched.
  for row in "${ROOTS[@]}"; do
    r="${row%%|*}"
    case "$1" in
      "$r"/*) [ "${#r}" -gt "$best" ] && { best="${#r}"; rel="${1#"$r"}"; } ;;
    esac
  done
  case "$rel" in */.?*) return 0 ;; esac
  for pat in "${IGNORE_PATTERNS[@]}"; do
    # shellcheck disable=SC2254  # the pattern is meant to be a glob
    case "$1" in $pat) return 0 ;; esac
  done
  return 1
}

# Parse PREFIXES into PREFIX_MAP ("length|server|local"), longest server
# prefix first so that /media/EXTRA wins over /media.
declare -a PREFIX_MAP=()

parse_prefixes() {
  local item remote local_path
  local -a items=()
  [ -n "$PREFIXES" ] || return 0
  IFS=';' read -r -a items <<< "$PREFIXES"
  for item in "${items[@]}"; do
    item="$(trim "$item")"
    [ -n "$item" ] || continue
    remote="${item%%=*}"
    local_path="${item#*=}"
    if [ "$remote" = "$item" ] || [ -z "$local_path" ]; then
      hold "PREFIXES entry '${item}' is not of the form SERVER_PATH=LOCAL_PATH"
    fi
    case "$remote" in /*) ;; *) hold "PREFIXES: '${remote}' must be an absolute path" ;; esac
    case "$local_path" in /*) ;; *) hold "PREFIXES: '${local_path}' must be an absolute path" ;; esac
    remote="${remote%/}"; local_path="${local_path%/}"
    PREFIX_MAP+=("${#remote}|${remote}|${local_path}")
  done
  if [ "${#PREFIX_MAP[@]}" -gt 1 ]; then
    mapfile -t PREFIX_MAP < <(printf '%s\n' "${PREFIX_MAP[@]}" | sort -t'|' -k1,1nr)
  fi
}

# Server path -> local path, in LOCAL. Identity when no prefix matches.
remote_to_local() {
  local remote="$1" row rest pre nas
  for row in "${PREFIX_MAP[@]}"; do
    rest="${row#*|}"; pre="${rest%%|*}"; nas="${rest#*|}"
    case "$remote" in
      "$pre"|"$pre"/*) LOCAL="${nas}${remote#"$pre"}"; return 0 ;;
    esac
  done
  LOCAL="$remote"
}

# library_wanted ID TITLE -> 0 when the library must be watched (SECTIONS
# empty, or matching by id or by name).
library_wanted() {
  local want
  [ "${#SECTION_LIST[@]}" -gt 0 ] || return 0
  for want in "${SECTION_LIST[@]}"; do
    [ "$want" = "${1,,}" ] || [ "$want" = "${2,,}" ] && return 0
  done
  return 1
}

# Read the libraries from the server into ROOTS
# ("local_root|server_root|library"). Never exits: records what is wrong in
# PROBLEM and keeps the previous ROOTS when the server cannot be asked. Sets
# CHANGED=1 when the set of paths changed.
declare -a ROOTS=()
declare -A LIB_ROOT=()   # "library|server_root" -> 1 (a library can hold several)
SIGNATURE="-"
CHANGED=0

declare -a NEW=()
MISSING=""
COUNT=0

# One library folder: translate the server path, check that it exists in this
# container, keep it. Shared by both backends.
add_root() {
  local id="$1" remote="$2" title="$3"
  library_wanted "$id" "$title" || return 0
  remote="${remote%/}"
  remote_to_local "$remote"
  if [ ! -d "$LOCAL" ]; then
    MISSING+="${MISSING:+, }'${title}' (${id}): ${BACKEND} path '${remote}' should be '${LOCAL}' here"
    return 0
  fi
  NEW+=("${LOCAL}|${remote}|${id}")
  COUNT=$((COUNT + 1))
  return 0
}

# Shared HTTP plumbing. Body ends up in REPLY, http code in CODE.
api_get() {   # url
  local out rc
  out=$(curl -s --max-time 30 "${AUTH[@]}" -w '\n%{http_code}' "$1" 2>/dev/null); rc=$?
  CODE="${out##*$'\n'}"; REPLY="${out%$'\n'*}"
  [ "$rc" -eq 0 ] && [ "$CODE" != "000" ] && return 0
  CODE="000"
  return 1
}

discover() {
  local new_sig row rest key id title path

  NEW=(); MISSING=""; COUNT=0

  if ! api_get "${URL}${LIBRARIES_ENDPOINT}"; then
    problem server "cannot reach ${BACKEND} at ${URL} (no answer to ${LIBRARIES_ENDPOINT})"
    return 1
  fi
  case "$CODE" in
    200) ;;
    401|403) problem server "${BACKEND} rejected ${TOKEN_NAME} (http ${CODE})"; return 1 ;;
    *) problem server "${BACKEND} answered http ${CODE} to ${LIBRARIES_ENDPOINT}"; return 1 ;;
  esac

  if [ "$BACKEND" = "plex" ]; then
    if ! jq -e '.MediaContainer' >/dev/null 2>&1 <<< "$REPLY"; then
      problem server "unexpected answer from ${URL}${LIBRARIES_ENDPOINT} (is it a Plex server?)"; return 1
    fi
    # section key, title, folder. A section can hold several folders.
    while IFS=$'\t' read -r key path title; do
      [ -n "$key" ] && [ -n "$path" ] || continue
      add_root "$key" "$path" "$title"
    done < <(jq -r '.MediaContainer.Directory[]? | .key as $k | .title as $t | .Location[]? | [$k, .path, $t] | @tsv' <<< "$REPLY")
  else
    if ! jq -e 'type == "array"' >/dev/null 2>&1 <<< "$REPLY"; then
      problem server "unexpected answer from ${URL}${LIBRARIES_ENDPOINT} (is it a ${BACKEND^} server?)"; return 1
    fi
    while IFS=$'\t' read -r id path title; do
      [ -n "$id" ] && [ -n "$path" ] || continue
      add_root "$id" "$path" "$title"
    done < <(jq -r '.[]? | .ItemId as $i | .Name as $t | .Locations[]? | [$i, ., $t] | @tsv' <<< "$REPLY")
  fi
  solved server

  if [ -n "$MISSING" ]; then
    problem config "library folders not found in this container: ${MISSING}. Check PREFIXES and the volumes"
  elif [ "$COUNT" -eq 0 ]; then
    problem config "${BACKEND} reports no library to watch${SECTIONS:+ (SECTIONS=${SECTIONS})}"
  else
    solved config
  fi

  new_sig=$(printf '%s\n' "${NEW[@]}" | sort)
  if [ "$new_sig" != "$SIGNATURE" ]; then
    ROOTS=("${NEW[@]}")
    SIGNATURE="$new_sig"
    CHANGED=1
    LIB_ROOT=()
    log "watching ${COUNT} library path(s)"
    for row in "${ROOTS[@]}"; do
      rest="${row#*|}"; LIB_ROOT["${rest##*|}|${rest%|*}"]=1
      log "  ${row%%|*}  (library ${rest##*|})"
    done
  fi
  return 0
}

# Local path -> DESTS ("library|server_path"), pointing at the folder
# directly under the library root so the server rescans one show/film instead
# of the whole library. A path can belong to several libraries: all of them are
# returned.
declare -a DESTS=()

local_to_remote() {
  local p="$1" row r rest remote lib d rel
  DESTS=()
  for row in "${ROOTS[@]}"; do
    r="${row%%|*}"; rest="${row#*|}"; remote="${rest%|*}"; lib="${rest##*|}"
    case "$p" in
      "$r"|"$r"/*)
        d="$p"
        [ -d "$d" ] || d="${d%/*}"
        # after a delete, climb to the closest folder that still exists
        while [ ! -d "$d" ] && [ "$d" != "$r" ] && [ -n "$d" ]; do d="${d%/*}"; done
        rel="${d#"$r"}"; rel="${rel#/}"; rel="${rel%%/*}"
        if [ -n "$rel" ]; then DESTS+=("${lib}|${remote}/${rel}")
        else DESTS+=("${lib}|${remote}"); fi ;;
    esac
  done
  [ "${#DESTS[@]}" -gt 0 ]
}

FIFO=/tmp/media-nfs-watcher.fifo
RETRIES=/tmp/media-nfs-watcher.retries
SCAN_OK=/tmp/media-nfs-watcher.scan-ok
SCAN_ERR=/tmp/media-nfs-watcher.scan-err
INO_ERR=/tmp/media-nfs-watcher.inotify-err

# ---------------------------------------------------------------- jellyfin ---

# Jellyfin and Emby have no "refresh this path" endpoint and no "get item by
# path" either, so the folder under the library root (a show, an album) is
# resolved to an item: list the children of the library and match Path byte
# for byte. Not by name: the item is called whatever the metadata says
# ("Money Heist (2017)" can hold "La casa de papel"). Films, episodes and
# tracks are left out, their Path is a file and they would only make the
# answer huge. Some servers put the library folder itself between the library
# and its shows: then the search goes one level down. Prints the item id
# (empty when there is no match).
resolve_item() {
  local parent="$1" path="$2" hit _
  for _ in 1 2 3; do
    hit=$(curl -s --max-time 30 -G "${URL}/Items" "${AUTH[@]}" \
        --data-urlencode "ParentId=${parent}" \
        --data-urlencode "Fields=Path" \
        --data-urlencode "ExcludeItemTypes=Movie,Episode,Video,Audio" \
        --data-urlencode "EnableImages=false" \
        --data-urlencode "EnableUserData=false" \
        --data-urlencode "EnableTotalRecordCount=false" 2>/dev/null \
      | jq -r --arg p "$path" '
          first(.Items[]? | select(.Path == $p) | "=" + .Id)
          // first(.Items[]? | select(.Path != null) | select(.Path as $q | $p | startswith($q + "/")) | ">" + .Id)
          // empty' 2>/dev/null)
    case "$hit" in
      "="*) printf '%s' "${hit#=}"; return 0 ;;
      ">"*) parent="${hit#>}" ;;
      *) return 0 ;;
    esac
  done
}

# Ask for a rescan of one path. Runs in the background. Three attempts; if all
# fail the request is appended to $RETRIES and requeued by the main loop, so
# nothing is lost while the server is down.
trigger() {
  local lib="$1" path="$2" target="$1" scope="library" id code attempt

  # Jellyfin and Emby: refresh the item of the folder (the show); when it has none yet
  # (a new show, a film folder) or the change is in the library root, refresh
  # the library item, which is what discovers new folders.
  if [ "$BACKEND" != "plex" ] && [ -z "${LIB_ROOT["${lib}|${path}"]:-}" ]; then
    id=$(resolve_item "$lib" "$path")
    if [ -n "$id" ]; then target="$id"; scope="item"; fi
  fi

  for attempt in 1 2 3; do
    if [ "$BACKEND" = "plex" ]; then
      code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 60 -G "${AUTH[@]}" \
          "${URL}/library/sections/${lib}/refresh" \
          --data-urlencode "path=${path}" 2>/dev/null)
    else
      code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 60 -X POST "${AUTH[@]}" \
          -G "${URL}/Items/${target}/Refresh" \
          --data-urlencode "Recursive=true" \
          --data-urlencode "MetadataRefreshMode=Default" \
          --data-urlencode "ImageRefreshMode=Default" \
          --data-urlencode "ReplaceAllImages=false" \
          --data-urlencode "ReplaceAllMetadata=false" 2>/dev/null)
    fi
    case "$code" in
      200|202|204)
        log "OK   ${scope}=${target} path=${path}"
        : > "$SCAN_OK"
        return 0 ;;
    esac
    err "scan failed (attempt ${attempt}/3) ${scope}=${target} path=${path} http=${code:-no_response}"
    [ "$attempt" -lt 3 ] && sleep $(( attempt * 5 ))
  done
  printf 'http %s\n' "${code:-no_response}" > "$SCAN_ERR"
  printf '%s|%s\n' "$lib" "$path" >> "$RETRIES"
  return 1
}

# -------------------------------------------------------------------- queue ---

declare -A DUE=() LAST=() INODE=()
# A move is a delete in one folder and an add in another. If the old folder is
# scanned first the server drops the item and the file comes back as a new one
# (new "added" date, lost play state). So the scan of a delete waits until the
# adds of its library have been scanned and had MOVE_GAP seconds to finish:
# the server then finds the file in its new place while it still knows the old
# one, and just updates the path.
declare -A KIND=() HELD=() ADDED=()   # KIND/HELD by queue key, ADDED by library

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
  [ "$n" -gt 0 ] && problem scan "${BACKEND} is not accepting scan requests (last answer: $(head -1 "$SCAN_ERR" 2>/dev/null)); queued scans are retried every ${RETRY_EVERY}s"
}

fire_due() {
  local k lib path delay
  local -A adds=()
  for k in "${!DUE[@]}"; do
    [ "${KIND[$k]:-add}" = "delete" ] || adds["${k%%|*}"]=1
  done
  for k in "${!DUE[@]}"; do
    [ "$NOW" -ge "${DUE[$k]}" ] || continue
    lib="${k%%|*}"; path="${k#*|}"
    if [ "${KIND[$k]:-add}" = "delete" ] && [ $(( NOW - ${HELD[$k]:-$NOW} )) -lt "$MOVE_HOLD_MAX" ]; then
      if [ -n "${adds[$lib]:-}" ] || [ $(( NOW - ${ADDED[$lib]:-0} )) -lt "$MOVE_GAP" ]; then
        if [ -z "${HELD[$k]:-}" ]; then
          HELD[$k]=$NOW
          log "move: holding the delete scan of ${k} until the adds of library ${lib} are scanned"
        fi
        continue
      fi
    fi
    if [ $(( NOW - ${LAST[$k]:-0} )) -lt "$COOLDOWN" ]; then
      # inside the cooldown we postpone instead of dropping the event
      delay=$(( ${LAST[$k]} + COOLDOWN - NOW ))
      DUE[$k]=$(( NOW + delay ))
      log "cooldown: postponing ${k} ${delay}s"
      continue
    fi
    LAST[$k]=$NOW
    [ "${KIND[$k]:-add}" = "delete" ] || ADDED[$lib]=$NOW
    unset 'DUE[$k]' 'KIND[$k]' 'HELD[$k]'
    trigger "$lib" "$path" &
  done
}

# Forget queued scans of libraries that no longer exist in the server.
purge_due() {
  local k row known
  for k in "${!DUE[@]}"; do
    known=0
    for row in "${ROOTS[@]}"; do
      [ "${row##*|}" = "${k%%|*}" ] && { known=1; break; }
    done
    [ "$known" = "1" ] || unset 'DUE[$k]' 'KIND[$k]' 'HELD[$k]'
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
    solved inotify   # nothing to watch: the config/server problem says why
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
[ "${#PREFIX_MAP[@]}" -gt 0 ] || log "no PREFIXES set: library paths are expected to be identical in ${BACKEND} and in this container"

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
      if [ "$ok" = "1" ] && local_to_remote "$path"; then
        if [ "$action" = "delete" ]; then wait_for="$DELETE_DEBOUNCE"; else wait_for="$DEBOUNCE"; fi
        now
        for dest in "${DESTS[@]}"; do
          DUE["$dest"]=$(( NOW + wait_for ))
          # an add already queued for the same folder wins: one scan sees both
          if [ "$action" = "add" ]; then KIND["$dest"]=add
          elif [ "${KIND[$dest]:-}" != "add" ]; then KIND["$dest"]=delete; fi
          log "ev ${ev} ${path}  ->  queued ${dest%%|*} ${dest#*|} (in ${wait_for}s)"
        done
      fi
    fi
  fi

  now

  # Re-read the libraries: every REDISCOVER seconds when all is well, every
  # RETRY_EVERY while the server or the configuration is failing.
  interval="$REDISCOVER"
  if [ -n "${PROBLEM[server]:-}" ] || [ -n "${PROBLEM[config]:-}" ]; then interval="$RETRY_EVERY"; fi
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
