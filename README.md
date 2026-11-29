# plex-nfs-watcher
[![](https://badgen.net/badge/icon/github?icon=github&label)](https://github.com/dgongut/plex-nfs-watcher)
[![](https://badgen.net/badge/icon/docker?icon=docker&label)](https://hub.docker.com/r/dgongut/plex-nfs-watcher)
[![Docker Pulls](https://badgen.net/docker/pulls/dgongut/plex-nfs-watcher?icon=docker&label=pulls)](https://hub.docker.com/r/dgongut/plex-nfs-watcher/)
[![Docker Image Size](https://badgen.net/docker/size/dgongut/plex-nfs-watcher?icon=docker&label=image%20size)](https://hub.docker.com/r/dgongut/plex-nfs-watcher/)
![Github stars](https://badgen.net/github/stars/dgongut/plex-nfs-watcher?icon=github&label=stars)
![Github last-commit](https://img.shields.io/github/last-commit/dgongut/plex-nfs-watcher)
![Github license](https://badgen.net/github/license/dgongut/plex-nfs-watcher)

<h3 align="center">
  ReadMe en Español
  <span> | </span>
  <a href="./README_EN.md">ReadMe in English</a>
</h3>

> Que Plex se entere al momento de lo que añades a tu biblioteca cuando la tiene montada por NFS o SMB.

## El problema

Plex detecta los ficheros nuevos con inotify, y inotify **no funciona sobre carpetas de red**. Si tu Plex lee la biblioteca por NFS, SMB o CIFS desde un NAS, la opción *"Examinar mi biblioteca automáticamente"* no hace nada: lo nuevo no aparece hasta el siguiente escaneo programado o hasta que le das a mano.

## La solución

`plex-nfs-watcher` es un contenedor diminuto (Alpine + bash) que se ejecuta **en la máquina que tiene los discos**, donde inotify sí funciona. Cuando algo cambia, le pide a Plex por su API que escanee **solo esa carpeta**.

```
   NAS (discos)                              Servidor Plex
┌──────────────────────┐                  ┌───────────────────┐
│ /volume1/media       │ ◄──── NFS ────── │ /media            │
│        │ inotify     │                  │                   │
│ plex-nfs-watcher ────┼── "escanea  ───► │ API :32400        │
│                      │   /media/Peli"   │                   │
└──────────────────────┘                  └───────────────────┘
```

- **Escaneos parciales**: refresca la carpeta de la película o serie afectada, nunca la biblioteca entera.
- **Sin rutas a mano**: lee las bibliotecas y sus carpetas de la API de Plex, y se entera solo si las cambias.
- **Altas, borrados, movimientos y hardlinks** (los imports de Sonarr y Radarr).
- **Agrupa eventos**: una temporada entera copiada genera un escaneo, no cincuenta.
- **No pierde nada si Plex se cae**: los escaneos se quedan en cola y se reintentan.
- **Te dice cuándo no funciona y por qué**, con el healthcheck de Docker.

## 🚀 Puesta en marcha

Necesitas Docker en la máquina Linux que tiene físicamente los discos (tu NAS) y que desde ahí se llegue por red a Plex.

### 1. Copia este `docker-compose.yaml`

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
      #- IGNORE=*/incompletos/*;*/Por ordenar/*
      #- SECTIONS=1,2
    volumes:
      - /volume1/media:/volume1/media:ro
```

### 2. Rellena tres cosas

- **`PLEX_TOKEN`**: el token de tu servidor. [Cómo encontrarlo](https://support.plex.tv/articles/204059436-finding-an-authentication-token-x-plex-token/).
- **`PLEX_URL`**: la dirección de Plex vista desde el NAS.
- **`PREFIXES` y `volumes`**: Plex y el NAS ven los mismos ficheros con rutas distintas, y hay que decirle la equivalencia como `RUTA_EN_PLEX=RUTA_EN_EL_NAS`. Mira en Plex qué carpeta tiene cada biblioteca (*Ajustes → Gestionar → Bibliotecas*) y tradúcela a la ruta real del NAS. Monta esas mismas carpetas en `volumes`; con solo lectura (`:ro`) basta.

Si tienes varias carpetas, sepáralas con `;` y monta todas:

```yaml
      - PREFIXES=/media=/volume1/media;/ssd=/volume3/ssd
    volumes:
      - /volume1/media:/volume1/media:ro
      - /volume3/ssd:/volume3/ssd:ro
```

### 3. Arranca

```bash
docker compose up -d
```

```bash
docker logs -f plex-nfs-watcher
```

Deberías ver las carpetas vigiladas y `status: healthy`. Copia un fichero a la biblioteca y verás el evento y el `OK` del escaneo.

La imagen está publicada para `amd64`, `arm64`, `arm/v7`, `ppc64le` y `s390x`. Si prefieres construirla tú, clona el repositorio y cambia la línea `image:` por `build: .`.

## ⚙️ Variables

| Variable | Por defecto | Qué hace |
|---|---|---|
| `PLEX_TOKEN` | *(obligatoria)* | Token de tu servidor Plex. |
| `PLEX_URL` | `http://127.0.0.1:32400` | Dirección de Plex. También valen `PLEX_HOST` y `PLEX_PORT` por separado. |
| `PREFIXES` | *(vacío)* | Equivalencias `RUTA_EN_PLEX=RUTA_AQUÍ` separadas por `;`. Sin ella se asume que las rutas son idénticas en ambos lados. |
| `SECTIONS` | *(todas)* | Ids de las bibliotecas a vigilar, separados por comas (`1,4`). Útil si Plex tiene alguna biblioteca que no está en este NAS. |
| `IGNORE` | *(vacío)* | Patrones a ignorar, separados por `;`, sobre la ruta completa: `*/incompletos/*;*/Por ordenar/*`. |
| `EXTENSIONS` | vídeo, audio y subtítulos | Extensiones que disparan un escaneo, separadas por espacios o comas. Las carpetas nuevas y los borrados lo disparan siempre. |
| `DEBOUNCE` | `20` | Segundos de espera tras un alta antes de escanear, para agrupar copias. |
| `DELETE_DEBOUNCE` | `5` | Lo mismo tras un borrado. |
| `COOLDOWN` | `60` | Mínimo de segundos entre dos escaneos de la misma carpeta. |
| `REDISCOVER` | `600` | Cada cuántos segundos relee las bibliotecas de Plex. |
| `TZ` | `UTC` | Zona horaria de los logs. |

Ya se ignoran sin configurar nada las carpetas de metadatos y papeleras de Synology y QNAP (`@eaDir`, `#recycle`, `@Recycle`, `#snapshot`, `.@__thumb`) y las descargas a medias (`.part`, `.!qB`, `.tmp`, `.crdownload`).

## 🩺 ¿Está funcionando?

El contenedor **no se cae ni se reinicia en bucle cuando algo va mal**: se queda arriba, marcado como `unhealthy`, reintentando, y vuelve a `healthy` solo cuando se arregla.

```bash
docker ps --filter name=plex-nfs-watcher
```

Para ver el motivo:

```bash
docker exec plex-nfs-watcher watch.sh --health
```

| Mensaje | Qué pasa |
|---|---|
| `ok` | Todo en orden. |
| `cannot reach Plex at ...` | Plex está apagado o `PLEX_URL` está mal. Reintenta cada minuto. |
| `Plex rejected PLEX_TOKEN (http 401)` | El token no es válido. |
| `library folders not found in this container: ...` | Falta una equivalencia en `PREFIXES` o un volumen en `compose.yaml`. El mensaje dice qué ruta esperaba. El resto de bibliotecas se siguen vigilando. |
| `Plex is not accepting scan requests ...` | Plex responde con error a los escaneos. Siguen en cola y se reintentan. |
| `inotifywait is not running: ... upper limit on inotify watches ...` | Hay que subir el límite de inotify (ver abajo). |
| `setting up inotify watches ...` | Está arrancando. En bibliotecas grandes tarda un poco. |
| `main loop stalled ...` | El proceso se ha quedado colgado. Reinicia el contenedor. |

Docker por sí solo no avisa de un `unhealthy`: usa algo que lo vigile, como [Uptime Kuma](https://github.com/louislam/uptime-kuma) o [Docker-Controller-Bot](https://github.com/dgongut/docker-controller-bot).

## 📈 Límite de inotify

inotify gasta un *watch* por carpeta. Si tu biblioteca tiene más carpetas que el límite del sistema, el contenedor te lo dirá en su estado. Cuenta cuántas tienes:

```bash
find /volume1/media -type d | wc -l
```

Y sube el límite en el host (no en el contenedor) como root:

```bash
sysctl -w fs.inotify.max_user_watches=524288
```

Ese cambio se pierde al reiniciar. En Linux normal, añádelo a `/etc/sysctl.conf`; en Synology, crea una tarea programada de arranque (*Panel de control → Programador de tareas → Tarea activada → Arranque*, como root) con ese mismo comando.

## ❓ Dudas frecuentes

**¿Puedo ejecutarlo en la máquina de Plex?** No serviría: ahí la biblioteca es una carpeta de red y inotify no ve nada. Tiene que estar donde están los discos.

**¿Y si Plex y los discos están en la misma máquina?** Entonces no lo necesitas, Plex ya los detecta. La excepción es Plex en Docker con la biblioteca en un montaje que no propaga eventos.

**¿Modifica algo de mi biblioteca?** No. Solo lee (el volumen puede ir en `:ro`) y llama a la API de Plex para pedir escaneos.

**Copio un fichero grande y escanea dos veces.** Es intencionado: uno al crearse y otro al terminar de copiarse. El primero hace falta porque los hardlinks no generan ningún otro evento.

## Licencia

[MIT](./LICENSE)
