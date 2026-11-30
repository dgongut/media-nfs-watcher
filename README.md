# media-nfs-watcher
[![](https://badgen.net/badge/icon/github?icon=github&label)](https://github.com/dgongut/media-nfs-watcher)
[![](https://badgen.net/badge/icon/docker?icon=docker&label)](https://hub.docker.com/r/dgongut/media-nfs-watcher)
[![Docker Pulls](https://badgen.net/docker/pulls/dgongut/media-nfs-watcher?icon=docker&label=pulls)](https://hub.docker.com/r/dgongut/media-nfs-watcher/)
[![Docker Image Size](https://badgen.net/docker/size/dgongut/media-nfs-watcher?icon=docker&label=image%20size)](https://hub.docker.com/r/dgongut/media-nfs-watcher/)
![Github stars](https://badgen.net/github/stars/dgongut/media-nfs-watcher?icon=github&label=stars)
![Github last-commit](https://img.shields.io/github/last-commit/dgongut/media-nfs-watcher)
![Github license](https://badgen.net/github/license/dgongut/media-nfs-watcher)

<h3 align="center">
  ReadMe en Español
  <span> | </span>
  <a href="./README_EN.md">ReadMe in English</a>
</h3>

> Que **Plex**, **Jellyfin** o **Emby** se enteren al momento de lo que añades a tu biblioteca cuando la tienen montada por NFS o SMB.

> [!NOTE]
> Este proyecto se llamaba `plex-nfs-watcher`. Desde la 3.2.0 también habla con Jellyfin y Emby, y la imagen es `dgongut/media-nfs-watcher`. Si vienes de la anterior, cambia la línea `image:`; las variables son las mismas.

## El problema

Plex, Jellyfin y Emby detectan los ficheros nuevos con inotify, y inotify **no funciona sobre carpetas de red**. Si tu servidor lee la biblioteca por NFS, SMB o CIFS desde un NAS, la opción de escaneo automático no hace nada: lo nuevo no aparece hasta el siguiente escaneo programado o hasta que le das a mano.

## La solución

Un contenedor diminuto (Alpine + bash) que se ejecuta **en la máquina que tiene los discos**, donde inotify sí funciona. Cuando algo cambia, le pide al servidor por su API que escanee **solo esa carpeta**. Habla con Plex, Jellyfin y Emby; eliges con una variable.

```
   NAS (discos)                         Servidor Plex, Jellyfin o Emby
┌──────────────────────┐                  ┌────────────────────────┐
│ /volume1/media       │ ◄──── NFS ────── │ /media                 │
│        │ inotify     │                  │                        │
│ media-nfs-watcher ───┼── "escanea  ───► │ API :32400 / :8096     │
│                      │   /media/Peli"   │                        │
└──────────────────────┘                  └────────────────────────┘
```

- **Escaneos parciales**: refresca la carpeta de la película o la serie afectada en vez de la biblioteca entera.
- **Sin rutas a mano**: lee las bibliotecas y sus carpetas de la API, y se entera solo si las cambias.
- **Altas, borrados, movimientos y hardlinks** (los imports de Sonarr y Radarr).
- **Agrupa eventos**: una temporada entera copiada genera un escaneo, no cincuenta.
- **No pierde nada si el servidor se cae**: los escaneos se quedan en cola y se reintentan.
- **Te dice cuándo no funciona y por qué**, con el healthcheck de Docker.
- **Solo lee**: los volúmenes pueden ir en `:ro`.

## Qué servidor usa

| `SERVER` | Variables | Qué hace |
|---|---|---|
| `auto` *(por defecto)* | — | El servidor cuyo token esté puesto: `PLEX_TOKEN`, `JF_TOKEN` o `EMBY_TOKEN`. Con más de uno pide que elijas, para no adivinar. |
| `plex` | `PLEX_TOKEN`, `PLEX_URL` | Plex Media Server. |
| `jellyfin` | `JF_TOKEN`, `JF_URL` | Jellyfin (10.8 en adelante). |
| `emby` | `EMBY_TOKEN`, `EMBY_URL` | Emby Server (probado con 4.10). |

Si ya lo tenías montado con Plex, no cambias nada: `PLEX_TOKEN` y `PLEX_URL` siguen siendo las mismas variables.

## 🚀 Puesta en marcha

Necesitas Docker en la máquina Linux que tiene físicamente los discos (tu NAS) y que desde ahí se llegue por red al servidor.

### 1. Copia este `docker-compose.yaml`

```yaml
services:
  media-nfs-watcher:
    image: dgongut/media-nfs-watcher:latest   # o build: . si lo construyes tú
    container_name: media-nfs-watcher
    restart: unless-stopped
    environment:
      - TZ=Europe/Madrid
      - SERVER=plex
      - PLEX_TOKEN=
      - PLEX_URL=http://192.168.1.10:32400
      - PREFIXES=/media=/volume1/media
      #- IGNORE=*/incompletos/*;*/Por ordenar/*
      #- SECTIONS=1,2
    volumes:
      - /volume1/media:/volume1/media:ro
```

Para Jellyfin cambian tres líneas (con Emby son las mismas, con `SERVER=emby`, `EMBY_TOKEN` y `EMBY_URL`):

```yaml
      - SERVER=jellyfin
      - JF_TOKEN=
      - JF_URL=http://192.168.1.10:8096
      - PREFIXES=/Videos=/volume1/Biblioteca
    volumes:
      - /volume1/Biblioteca:/volume1/Biblioteca:ro
```

### 2. Rellena tres cosas

- **El token**:
  - Plex: el token de tu servidor. [Cómo encontrarlo](https://support.plex.tv/articles/204059436-finding-an-authentication-token-x-plex-token/).
  - Jellyfin: *Panel de administración → API Keys → +*. No es la contraseña de tu usuario.
  - Emby: *Ajustes → Claves de API → Nueva clave de API*.
- **La URL**: la dirección del servidor vista desde el NAS (`PLEX_URL`, `JF_URL` o `EMBY_URL`).
- **`PREFIXES` y `volumes`**: el servidor y el NAS ven los mismos ficheros con rutas distintas, y hay que decir la equivalencia como `RUTA_EN_EL_SERVIDOR=RUTA_EN_EL_NAS`. Mira qué carpeta tiene cada biblioteca en los ajustes del servidor y tradúcela a la ruta real del NAS. Monta esas mismas carpetas en `volumes`; con solo lectura (`:ro`) basta.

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
docker logs -f media-nfs-watcher
```

Deberías ver la línea `media-nfs-watcher 3.2.0 (plex) -> http://…`, las carpetas vigiladas y `status: healthy`. Copia un fichero a la biblioteca y verás el evento y el `OK` del escaneo.

La imagen está publicada para `amd64`, `arm64`, `arm/v7`, `ppc64le` y `s390x`. Si prefieres construirla tú, clona el repositorio y cambia la línea `image:` por `build: .`.

## Cómo escanea cada servidor

Plex tiene una API y Jellyfin otra, así que el escaneo parcial se pide de dos formas. Emby usa las mismas llamadas que Jellyfin (Jellyfin nació como fork de Emby), autenticándose solo con `X-Emby-Token`:

| | Plex | Jellyfin |
|---|---|---|
| Bibliotecas | `GET /library/sections` | `GET /Library/VirtualFolders` |
| Autenticación | `X-Plex-Token` | `Authorization: MediaBrowser Token="…"` (+ `X-Emby-Token`, para versiones antiguas) |
| Escaneo parcial | `GET /library/sections/{id}/refresh?path=…` | `POST /Items/{itemId}/Refresh?Recursive=true` |
| `SECTIONS` | ids de sección: `1,4` | ids o nombres: `Series,Mis películas` |

**Plex** acepta la ruta directamente, así que el watcher le pasa la carpeta del título.

**Jellyfin y Emby** no tienen un endpoint «escanea esta ruta» ni «dame el ítem de esta ruta». El watcher busca por la API de búsqueda el ítem cuyo `Path` coincide **exactamente** con la carpeta del cambio (la de la serie o el álbum, directamente bajo la biblioteca) y refresca ese ítem. La búsqueda es por nombre, así que prueba con el nombre de la carpeta y, si no hay suerte, sin lo que va entre paréntesis o corchetes (`Serie (2008) [tvdbid-1]` → `Serie`). Si no encuentra ninguno refresca el ítem de la biblioteca entera: pasa con una serie que el servidor todavía no conoce y con las carpetas de películas, cuyo ítem apunta al fichero de vídeo y no a la carpeta.

Tres detalles medidos en un Jellyfin 12.4 real:

- `POST /Library/Media/Updated` (la vía «oficial» de notificar rutas) responde `204` y **no** provoca ningún escaneo. Por eso no se usa.
- Refrescar el ítem de una serie con `Recursive=true` indexa un episodio nuevo en unos 2 segundos.
- Si un borrado o un movimiento deja **vacía** una carpeta de biblioteca, Jellyfin registra `Library folder /Videos/X is inaccessible or empty, skipping` y **no** elimina el ítem que apuntaba al fichero. No lo limpia ni el refresco del watcher ni un «Escanear la biblioteca» completo: hay que quitarlo a mano (`DELETE /Items/{id}` o desde la interfaz).

## ⚙️ Variables

| Variable | Por defecto | Qué hace |
|---|---|---|
| `SERVER` | `auto` | `auto`, `plex`, `jellyfin` o `emby`. |
| `PLEX_TOKEN` | *(obligatoria con Plex)* | Token de Plex. |
| `PLEX_URL` | `http://127.0.0.1:32400` | Dirección de Plex. También valen `PLEX_HOST` y `PLEX_PORT`. |
| `JF_TOKEN` | *(obligatoria con Jellyfin)* | Clave de API de Jellyfin (o `JELLYFIN_API_KEY`). |
| `JF_URL` | `http://127.0.0.1:8096` | Dirección de Jellyfin. También valen `JF_HOST`, `JF_PORT` y los alias `JELLYFIN_URL`, `JELLYFIN_HOST`, `JELLYFIN_PORT`. |
| `EMBY_TOKEN` | *(obligatoria con Emby)* | Clave de API de Emby (o `EMBY_API_KEY`). |
| `EMBY_URL` | `http://127.0.0.1:8096` | Dirección de Emby. También valen `EMBY_HOST` y `EMBY_PORT`. |
| `PREFIXES` | *(vacío)* | Equivalencias `RUTA_EN_EL_SERVIDOR=RUTA_AQUÍ` separadas por `;`. Sin ella se asume que las rutas son idénticas en ambos lados. |
| `SECTIONS` | *(todas)* | Bibliotecas a vigilar, separadas por comas: ids de Plex (`1,4`) o ids/nombres de Jellyfin y Emby (`Series,Mis películas`). |
| `IGNORE` | *(vacío)* | Patrones a ignorar, separados por `;`, sobre la ruta completa: `*/incompletos/*;*/Por ordenar/*`. |
| `EXTENSIONS` | vídeo, audio y subtítulos | Extensiones que disparan un escaneo, separadas por espacios o comas. Las carpetas nuevas y los borrados lo disparan siempre. |
| `DEBOUNCE` | `20` | Segundos de espera tras un alta antes de escanear, para agrupar copias. |
| `DELETE_DEBOUNCE` | `5` | Lo mismo tras un borrado. |
| `COOLDOWN` | `60` | Mínimo de segundos entre dos escaneos de la misma carpeta. |
| `REDISCOVER` | `600` | Cada cuántos segundos relee las bibliotecas del servidor. |
| `TZ` | `UTC` | Zona horaria de los logs. |

Ya se ignoran sin configurar nada las carpetas de metadatos y papeleras de Synology y QNAP (`@eaDir`, `#recycle`, `@Recycle`, `#snapshot`, `.@__thumb`), las descargas a medias (`.part`, `.!qB`, `.tmp`, `.crdownload`) y **cualquier fichero o carpeta oculto** dentro de la biblioteca. Los dos servidores ya los saltan, y hay clientes que escriben ahí sus pruebas: dropbot crea y borra un `.NNN.write-test.dropbot-part` cada pocos segundos, y sin esta regla cada borrado pedía un escaneo de la carpeta.

## 🩺 ¿Está funcionando?

El contenedor **no se cae ni se reinicia en bucle cuando algo va mal**: se queda arriba, marcado como `unhealthy`, reintentando, y vuelve a `healthy` solo cuando se arregla.

```bash
docker ps --filter name=media-nfs-watcher
docker exec media-nfs-watcher watch.sh --health
```

| Mensaje | Qué pasa |
|---|---|
| `ok` | Todo en orden. |
| `set PLEX_TOKEN (plex), JF_TOKEN (jellyfin) or EMBY_TOKEN (emby)` | No hay token: no sabe con quién hablar. |
| `more than one of PLEX_TOKEN, JF_TOKEN and EMBY_TOKEN is set: choose with SERVER=…` | Tienes varios puestos; elige uno. |
| `SERVER=plex but PLEX_TOKEN is not set` (o `jellyfin` / `JF_TOKEN`, `emby` / `EMBY_TOKEN`) | Has elegido servidor pero falta su token. |
| `cannot reach plex/jellyfin/emby at …` | El servidor está apagado o la URL está mal. Reintenta cada minuto. |
| `plex rejected PLEX_TOKEN (http 401)` (o `jellyfin` / `JF_TOKEN`, `emby` / `EMBY_TOKEN`) | Token no válido. |
| `library folders not found in this container: …` | Falta una equivalencia en `PREFIXES` o un volumen en `compose.yaml`. El mensaje dice qué ruta esperaba. El resto de bibliotecas se siguen vigilando. |
| `plex is not accepting scan requests …` | El servidor responde con error a los escaneos. Siguen en cola y se reintentan. |
| `inotifywait is not running: … upper limit on inotify watches …` | Hay que subir el límite de inotify (ver abajo). |
| `setting up inotify watches …` | Está arrancando. En bibliotecas grandes tarda un poco. |
| `main loop stalled …` | El proceso se ha quedado colgado. Reinicia el contenedor. |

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

**¿Puedo ejecutarlo en la máquina del servidor?** No serviría: ahí la biblioteca es una carpeta de red y inotify no ve nada. Tiene que estar donde están los discos. Medido: un fichero creado en el NAS no generó **ningún** evento en el cliente NFS en 20 segundos.

**¿Y si el servidor y los discos están en la misma máquina?** Entonces no lo necesitas, ya los detecta. La excepción es el servidor en Docker con la biblioteca en un montaje que no propaga eventos.

**¿Jellyfin no tiene ya «monitorización en tiempo real»?** Sí, pero usa inotify: sobre NFS o SMB no recibe nada, exactamente igual que Plex.

**¿Puedo vigilar varios servidores a la vez?** Un contenedor por servidor, con el mismo volumen montado y `SERVER` distinto en cada uno. Es más limpio que meter dos backends en un proceso, y `SECTIONS` permite repartir bibliotecas.

**¿Modifica algo de mi biblioteca?** No. Solo lee (el volumen puede ir en `:ro`) y llama a la API para pedir escaneos. En Jellyfin el refresco va con `MetadataRefreshMode=Default` y sin reemplazar metadatos ni imágenes.

**Copio un fichero grande y escanea dos veces.** Es intencionado: uno al crearse y otro al terminar de copiarse. El primero hace falta porque los hardlinks no generan ningún otro evento.

## Licencia

[MIT](./LICENSE)
