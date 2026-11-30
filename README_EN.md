# media-nfs-watcher
[![](https://badgen.net/badge/icon/github?icon=github&label)](https://github.com/dgongut/media-nfs-watcher)
[![](https://badgen.net/badge/icon/docker?icon=docker&label)](https://hub.docker.com/r/dgongut/media-nfs-watcher)
[![Docker Pulls](https://badgen.net/docker/pulls/dgongut/media-nfs-watcher?icon=docker&label=pulls)](https://hub.docker.com/r/dgongut/media-nfs-watcher/)
[![Docker Image Size](https://badgen.net/docker/size/dgongut/media-nfs-watcher?icon=docker&label=image%20size)](https://hub.docker.com/r/dgongut/media-nfs-watcher/)
![Github stars](https://badgen.net/github/stars/dgongut/media-nfs-watcher?icon=github&label=stars)
![Github last-commit](https://img.shields.io/github/last-commit/dgongut/media-nfs-watcher)
![Github license](https://badgen.net/github/license/dgongut/media-nfs-watcher)

<h3 align="center">
  <a href="./README.md">ReadMe en Español</a>
  <span> | </span>
  ReadMe in English
</h3>

> Make **Plex**, **Jellyfin** or **Emby** notice at once what you add to your library when it lives on an NFS or SMB mount.

> [!NOTE]
> This project used to be called `plex-nfs-watcher`. Since 3.2.0 it also talks to Jellyfin and Emby, and the image is `dgongut/media-nfs-watcher`. Coming from the old one, change the `image:` line; the variables are the same.

## The problem

All three servers detect new files through inotify, and inotify **does not work over network shares**. If your server reads the library over NFS, SMB or CIFS from a NAS, automatic scanning does nothing: new files sit there until the next scheduled scan or a manual one.

## The solution

A tiny container (Alpine + bash) that runs **on the machine that owns the disks**, where inotify does work. When something changes, it asks the server, through its API, to scan **just that folder**. It speaks to Plex, Jellyfin and Emby; you pick with one variable.

```
   NAS (disks)                        Plex, Jellyfin or Emby server
┌──────────────────────┐                  ┌────────────────────────┐
│ /volume1/media       │ ◄──── NFS ────── │ /media                 │
│        │ inotify     │                  │                        │
│ media-nfs-watcher ───┼── "scan      ───►│ API :32400 / :8096     │
│                      │   /media/Movie"  │                        │
└──────────────────────┘                  └────────────────────────┘
```

- **Partial scans**: it refreshes the folder of the affected movie or show instead of the whole library.
- **No paths to write by hand**: libraries and their folders come from the API, and it notices when you change them.
- **Adds, deletes, moves and hardlinks** (Sonarr and Radarr imports).
- **Batches events**: a whole season copied generates one scan, not fifty.
- **Nothing is lost when the server is down**: scans stay queued and are retried.
- **Tells you when it is not working and why**, through the Docker healthcheck.
- **Read-only**: volumes can be mounted `:ro`.

## Which server it talks to

| `SERVER` | Variables | Behaviour |
|---|---|---|
| `auto` *(default)* | — | The server whose token is set: `PLEX_TOKEN`, `JF_TOKEN` or `EMBY_TOKEN`. With more than one it asks you to choose instead of guessing. |
| `plex` | `PLEX_TOKEN`, `PLEX_URL` | Plex Media Server. |
| `jellyfin` | `JF_TOKEN`, `JF_URL` | Jellyfin (10.8 and newer). |
| `emby` | `EMBY_TOKEN`, `EMBY_URL` | Emby Server (tested with 4.10). |

An existing Plex setup needs no changes: `PLEX_TOKEN` and `PLEX_URL` are the same variables as before.

## 🚀 Getting started

You need Docker on the Linux machine that physically holds the disks (your NAS) and network access from there to the server.

### 1. Copy this `docker-compose.yaml`

```yaml
services:
  media-nfs-watcher:
    image: dgongut/media-nfs-watcher:latest   # or build: . to build it yourself
    container_name: media-nfs-watcher
    restart: unless-stopped
    environment:
      - TZ=Europe/Madrid
      - SERVER=plex
      - PLEX_TOKEN=
      - PLEX_URL=http://192.168.1.10:32400
      - PREFIXES=/media=/volume1/media
      #- IGNORE=*/incomplete/*;*/To sort/*
      #- SECTIONS=1,2
    volumes:
      - /volume1/media:/volume1/media:ro
```

For Jellyfin, change three lines (Emby takes the same ones, as `SERVER=emby`, `EMBY_TOKEN` and `EMBY_URL`):

```yaml
      - SERVER=jellyfin
      - JF_TOKEN=
      - JF_URL=http://192.168.1.10:8096
      - PREFIXES=/Videos=/volume1/Biblioteca
    volumes:
      - /volume1/Biblioteca:/volume1/Biblioteca:ro
```

### 2. Fill in three things

- **The token**:
  - Plex: your server token. [How to find it](https://support.plex.tv/articles/204059436-finding-an-authentication-token-x-plex-token/).
  - Jellyfin: *Dashboard → API Keys → +*. It is not your user password.
  - Emby: *Settings → API Keys → New API Key*.
- **The URL**: the server address as seen from the NAS (`PLEX_URL`, `JF_URL` or `EMBY_URL`).
- **`PREFIXES` and `volumes`**: server and NAS see the same files under different paths, so tell it the equivalence as `SERVER_PATH=LOCAL_PATH`. Look up the folder of each library in the server settings and translate it to the real path on the NAS. Mount those same folders in `volumes`; `:ro` is enough.

With several folders, separate them with `;` and mount them all:

```yaml
      - PREFIXES=/media=/volume1/media;/ssd=/volume3/ssd
    volumes:
      - /volume1/media:/volume1/media:ro
      - /volume3/ssd:/volume3/ssd:ro
```

### 3. Start it

```bash
docker compose up -d
docker logs -f media-nfs-watcher
```

You should see `media-nfs-watcher 3.2.0 (plex) -> http://…`, the watched folders and `status: healthy`. Drop a file into the library and you will see the event and the `OK` of the scan.

The image is published for `amd64`, `arm64`, `arm/v7`, `ppc64le` and `s390x`. To build it yourself, clone the repository and replace `image:` with `build: .`.

## How each server is asked to scan

Emby takes the same calls as Jellyfin (Jellyfin started as a fork of Emby), authenticating with `X-Emby-Token` alone.

| | Plex | Jellyfin |
|---|---|---|
| Libraries | `GET /library/sections` | `GET /Library/VirtualFolders` |
| Auth | `X-Plex-Token` | `Authorization: MediaBrowser Token="…"` (+ `X-Emby-Token` for old releases) |
| Partial scan | `GET /library/sections/{id}/refresh?path=…` | `POST /Items/{itemId}/Refresh?Recursive=true` |
| `SECTIONS` | section ids: `1,4` | ids or names: `TV Shows,Movies` |

**Plex** takes a path directly, so the watcher hands it the folder of the title.

**Jellyfin and Emby** have neither a "scan this path" endpoint nor a "give me the item of this path" one. The watcher lists the items of the library and refreshes the one whose `Path` matches **exactly** the folder of the change (the show or album folder, right under the library). It goes by path and not by name, because an item is called whatever its metadata says: the folder `Money Heist (2017)` can hold "La casa de papel". When nothing matches it refreshes the whole library item: that happens with a show the server does not know yet and with movie folders, whose item points at the video file rather than the folder.

Three things measured against a real Jellyfin 12.4:

- `POST /Library/Media/Updated` (the "official" way to report paths) answers `204` and triggers **no** scan at all. That is why it is not used.
- Refreshing a show item with `Recursive=true` indexed a new episode in about 2 seconds.
- When a delete or a move leaves a library folder **empty**, Jellyfin logs `Library folder /Videos/X is inaccessible or empty, skipping` and does **not** remove the item that pointed at the file. Neither the watcher refresh nor a full "Scan media library" clears it: it has to be removed by hand (`DELETE /Items/{id}` or from the UI).

## ⚙️ Variables

| Variable | Default | What it does |
|---|---|---|
| `SERVER` | `auto` | `auto`, `plex`, `jellyfin` or `emby`. |
| `PLEX_TOKEN` | *(required for Plex)* | Plex token. |
| `PLEX_URL` | `http://127.0.0.1:32400` | Plex address. `PLEX_HOST` and `PLEX_PORT` work too. |
| `JF_TOKEN` | *(required for Jellyfin)* | Jellyfin API key (also `JELLYFIN_API_KEY`). |
| `JF_URL` | `http://127.0.0.1:8096` | Jellyfin address. `JF_HOST`, `JF_PORT`, `JELLYFIN_URL`, `JELLYFIN_HOST` and `JELLYFIN_PORT` work too. |
| `EMBY_TOKEN` | *(required for Emby)* | Emby API key (also `EMBY_API_KEY`). |
| `EMBY_URL` | `http://127.0.0.1:8096` | Emby address. `EMBY_HOST` and `EMBY_PORT` work too. |
| `PREFIXES` | *(empty)* | `SERVER_PATH=LOCAL_PATH` pairs separated by `;`. Without it, paths are assumed identical on both sides. |
| `SECTIONS` | *(all)* | Libraries to watch, comma separated: Plex section ids (`1,4`) or Jellyfin and Emby ids/names (`TV Shows,Movies`). |
| `IGNORE` | *(empty)* | Patterns to ignore, `;` separated, matched against the full path: `*/incomplete/*;*/To sort/*`. |
| `EXTENSIONS` | video, audio and subtitles | Extensions that trigger a scan. New folders and deletions always do. |
| `DEBOUNCE` | `20` | Seconds to wait after an add, to batch copies. |
| `DELETE_DEBOUNCE` | `5` | Same after a delete. |
| `COOLDOWN` | `60` | Minimum seconds between two scans of the same folder. |
| `REDISCOVER` | `600` | How often the libraries are re-read from the server. |
| `TZ` | `UTC` | Log timezone. |

Synology and QNAP metadata folders and recycle bins (`@eaDir`, `#recycle`, `@Recycle`, `#snapshot`, `.@__thumb`), half-finished downloads (`.part`, `.!qB`, `.tmp`, `.crdownload`) and **any hidden file or folder** inside the library are ignored out of the box. Both servers skip hidden paths already, and some clients probe libraries with them: dropbot writes and deletes a `.NNN.write-test.dropbot-part` every few seconds, and without this rule every deletion requested a scan.

## 🩺 Is it working?

The container **does not crash or restart in a loop when something is wrong**: it stays up, marked `unhealthy`, keeps retrying, and goes back to `healthy` on its own once fixed.

```bash
docker ps --filter name=media-nfs-watcher
docker exec media-nfs-watcher watch.sh --health
```

| Message | What is happening |
|---|---|
| `ok` | All good. |
| `set PLEX_TOKEN (plex), JF_TOKEN (jellyfin) or EMBY_TOKEN (emby)` | No token: it does not know who to talk to. |
| `more than one of PLEX_TOKEN, JF_TOKEN and EMBY_TOKEN is set: choose with SERVER=…` | Several are set; pick one. |
| `SERVER=plex but PLEX_TOKEN is not set` (or `jellyfin` / `JF_TOKEN`, `emby` / `EMBY_TOKEN`) | A server is chosen but its token is missing. |
| `cannot reach plex/jellyfin/emby at …` | Server down or wrong URL. Retried every minute. |
| `plex rejected PLEX_TOKEN (http 401)` (or `jellyfin` / `JF_TOKEN`, `emby` / `EMBY_TOKEN`) | Invalid token. |
| `library folders not found in this container: …` | Missing `PREFIXES` entry or volume. The message says which path it expected. The other libraries keep being watched. |
| `plex is not accepting scan requests …` | The server answers with an error. Requests stay queued and are retried. |
| `inotifywait is not running: … upper limit on inotify watches …` | Raise the inotify limit (see below). |
| `setting up inotify watches …` | Starting up; large libraries take a while. |
| `main loop stalled …` | The process hung. Restart the container. |

Docker alone does not notify an `unhealthy` state: use something that watches it, such as [Uptime Kuma](https://github.com/louislam/uptime-kuma) or [Docker-Controller-Bot](https://github.com/dgongut/docker-controller-bot).

## 📈 inotify limit

inotify spends one *watch* per folder. If your library has more folders than the system limit, the container will say so in its state. Count them:

```bash
find /volume1/media -type d | wc -l
```

Then raise the limit on the host (not in the container) as root:

```bash
sysctl -w fs.inotify.max_user_watches=524288
```

That change is lost on reboot. On regular Linux add it to `/etc/sysctl.conf`; on Synology create a boot-up triggered task (*Control Panel → Task Scheduler → Triggered Task → Boot-up*, as root) with the same command.

## ❓ FAQ

**Can I run it on the server machine?** It would not help: there the library is a network mount and inotify sees nothing. It has to run where the disks are. Measured: a file created on the NAS produced **no** event on the NFS client in 20 seconds.

**What if the server and the disks are on the same machine?** Then you do not need this; the server already notices. The exception is a server in Docker with a mount that does not propagate events.

**Does Jellyfin not have "real time monitoring" already?** It does, and it uses inotify: over NFS or SMB it receives nothing, exactly like Plex.

**Can I watch several servers at once?** One container per server, same volume mounted, different `SERVER` in each. That is cleaner than two backends in one process, and `SECTIONS` lets you split libraries.

**Does it modify my library?** No. It only reads (the volume can be `:ro`) and calls the API to request scans. In Jellyfin the refresh uses `MetadataRefreshMode=Default` and never replaces metadata or images.

**A big file triggers two scans.** On purpose: one when it appears and one when it finishes copying. The first one is needed because hardlinks emit nothing else.

## License

[MIT](./LICENSE)
