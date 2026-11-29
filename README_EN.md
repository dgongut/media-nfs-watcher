# plex-nfs-watcher
[![](https://badgen.net/badge/icon/github?icon=github&label)](https://github.com/dgongut/plex-nfs-watcher)
[![](https://badgen.net/badge/icon/docker?icon=docker&label)](https://hub.docker.com/r/dgongut/plex-nfs-watcher)
[![Docker Pulls](https://badgen.net/docker/pulls/dgongut/plex-nfs-watcher?icon=docker&label=pulls)](https://hub.docker.com/r/dgongut/plex-nfs-watcher/)
[![Docker Image Size](https://badgen.net/docker/size/dgongut/plex-nfs-watcher?icon=docker&label=image%20size)](https://hub.docker.com/r/dgongut/plex-nfs-watcher/)
![Github stars](https://badgen.net/github/stars/dgongut/plex-nfs-watcher?icon=github&label=stars)
![Github last-commit](https://img.shields.io/github/last-commit/dgongut/plex-nfs-watcher)
![Github license](https://badgen.net/github/license/dgongut/plex-nfs-watcher)

<h3 align="center">
  <a href="./README.md">ReadMe en Español</a>
  <span> | </span>
  ReadMe in English
</h3>

> Make Plex notice new media right away when its library lives on an NFS or SMB share.

## The problem

Plex detects new files through inotify, and inotify **does not work on network shares**. If your Plex reads its library over NFS, SMB or CIFS from a NAS, *"Scan my library automatically"* does nothing: new media only shows up on the next scheduled scan, or when you trigger one by hand.

## The solution

`plex-nfs-watcher` is a tiny container (Alpine + bash) that runs **on the machine that owns the disks**, where inotify does work. When something changes, it asks Plex through its API to scan **just that folder**.

```
   NAS (disks)                               Plex server
┌──────────────────────┐                  ┌───────────────────┐
│ /volume1/media       │ ◄──── NFS ────── │ /media            │
│        │ inotify     │                  │                   │
│ plex-nfs-watcher ────┼──── "scan   ───► │ API :32400        │
│                      │   /media/Film"   │                   │
└──────────────────────┘                  └───────────────────┘
```

- **Partial scans**: it refreshes the folder of the affected film or show, never the whole library.
- **No hardcoded paths**: libraries and their folders are read from the Plex API, and changes are picked up on their own.
- **Adds, deletes, moves and hardlinks** (Sonarr and Radarr imports).
- **Events are grouped**: a whole season copied over means one scan, not fifty.
- **Nothing is lost while Plex is down**: scans stay queued and are retried.
- **It tells you when it is not working, and why**, through the Docker healthcheck.

## 🚀 Getting started

You need Docker on the Linux machine that physically holds the disks (your NAS), and network access from there to Plex.

### 1. Copy this `docker-compose.yaml`

```yaml
services:
  plex-nfs-watcher:
    image: dgongut/plex-nfs-watcher:latest
    container_name: plex-nfs-watcher
    restart: unless-stopped
    environment:
      - TZ=Europe/Madrid
      - PLEX_TOKEN=
      - PLEX_URL=http://192.168.1.10:32400
      - PREFIXES=/media=/volume1/media
      #- IGNORE=*/incomplete/*;*/To sort/*
      #- SECTIONS=1,2
    volumes:
      - /volume1/media:/volume1/media:ro
```

### 2. Fill in three things

- **`PLEX_TOKEN`**: your server token. [How to find it](https://support.plex.tv/articles/204059436-finding-an-authentication-token-x-plex-token/).
- **`PLEX_URL`**: the address of Plex as seen from the NAS.
- **`PREFIXES` and `volumes`**: Plex and the NAS see the same files under different paths, and the watcher needs the mapping as `PATH_IN_PLEX=PATH_ON_THE_NAS`. Check which folder each library uses in Plex (*Settings → Manage → Libraries*) and translate it to the real path on the NAS. Mount those same folders under `volumes`; read-only (`:ro`) is enough.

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
```

```bash
docker logs -f plex-nfs-watcher
```

You should see the watched folders and `status: healthy`. Copy a file into the library and you will see the event and the `OK` of the scan.

The image is published for `amd64`, `arm64`, `arm/v7`, `ppc64le` and `s390x`. To build it yourself, clone the repository and replace the `image:` line with `build: .`.

## ⚙️ Variables

| Variable | Default | What it does |
|---|---|---|
| `PLEX_TOKEN` | *(required)* | Your Plex server token. |
| `PLEX_URL` | `http://127.0.0.1:32400` | Where Plex is. `PLEX_HOST` and `PLEX_PORT` also work. |
| `PREFIXES` | *(empty)* | `PLEX_PATH=PATH_HERE` mappings separated by `;`. Without it, paths are assumed identical on both sides. |
| `SECTIONS` | *(all)* | Comma-separated ids of the libraries to watch (`1,4`). Useful when Plex has a library that is not on this NAS. |
| `IGNORE` | *(empty)* | Patterns to ignore, separated by `;`, matched against the full path: `*/incomplete/*;*/To sort/*`. |
| `EXTENSIONS` | video, audio and subtitles | Extensions that trigger a scan, separated by spaces or commas. New folders and deletions always trigger one. |
| `DEBOUNCE` | `20` | Seconds to wait after an add before scanning, to group copies. |
| `DELETE_DEBOUNCE` | `5` | Same, after a delete. |
| `COOLDOWN` | `60` | Minimum seconds between two scans of the same folder. |
| `REDISCOVER` | `600` | How often, in seconds, libraries are re-read from Plex. |
| `TZ` | `UTC` | Time zone of the logs. |

Synology and QNAP metadata folders and recycle bins (`@eaDir`, `#recycle`, `@Recycle`, `#snapshot`, `.@__thumb`) and unfinished downloads (`.part`, `.!qB`, `.tmp`, `.crdownload`) are ignored out of the box.

## 🩺 Is it working?

The container **does not die or restart in a loop when something is wrong**: it stays up, marked `unhealthy`, retrying, and goes back to `healthy` on its own once the cause is fixed.

```bash
docker ps --filter name=plex-nfs-watcher
```

To see the reason:

```bash
docker exec plex-nfs-watcher watch.sh --health
```

| Message | What is going on |
|---|---|
| `ok` | All good. |
| `cannot reach Plex at ...` | Plex is down or `PLEX_URL` is wrong. Retried every minute. |
| `Plex rejected PLEX_TOKEN (http 401)` | The token is not valid. |
| `library folders not found in this container: ...` | A `PREFIXES` mapping or a volume in `compose.yaml` is missing. The message says which path was expected. The other libraries are still watched. |
| `Plex is not accepting scan requests ...` | Plex answers scans with an error. They stay queued and are retried. |
| `inotifywait is not running: ... upper limit on inotify watches ...` | The inotify limit must be raised (see below). |
| `setting up inotify watches ...` | Starting up. Large libraries take a while. |
| `main loop stalled ...` | The process is hung. Restart the container. |

Docker does not alert on `unhealthy` by itself: use something that watches it, such as [Uptime Kuma](https://github.com/louislam/uptime-kuma) or [Docker-Controller-Bot](https://github.com/dgongut/docker-controller-bot).

## 📈 inotify limit

inotify uses one watch per folder. If your library has more folders than the system limit, the container says so in its status. Count yours:

```bash
find /volume1/media -type d | wc -l
```

And raise the limit on the host (not in the container) as root:

```bash
sysctl -w fs.inotify.max_user_watches=524288
```

That change is lost on reboot. On regular Linux, add it to `/etc/sysctl.conf`; on Synology, create a boot-up triggered task (*Control Panel → Task Scheduler → Triggered Task → Boot-up*, as root) running that same command.

## ❓ FAQ

**Can I run it on the Plex machine?** It would be useless there: the library is a network share and inotify sees nothing. It has to run where the disks are.

**What if Plex and the disks are on the same machine?** Then you do not need it, Plex already detects changes. The exception is Plex in Docker with the library on a mount that does not propagate events.

**Does it change anything in my library?** No. It only reads (the volume can be `:ro`) and calls the Plex API to request scans.

**Copying a large file triggers two scans.** That is intended: one when the file is created and one when the copy finishes. The first is needed because hardlinks emit no other event.

## License

[MIT](./LICENSE)
