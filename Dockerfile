ARG BASE_IMAGE=alpine:3.22
FROM ${BASE_IMAGE}
ARG BASE_IMAGE

ARG VERSION=3.4.0

LABEL org.opencontainers.image.title="media-nfs-watcher" \
      org.opencontainers.image.version="${VERSION}" \
      org.opencontainers.image.description="Triggers Plex, Jellyfin or Emby library scans from inotify events, for libraries on NFS where the server's own watcher never fires." \
      org.opencontainers.image.url="https://hub.docker.com/r/dgongut/media-nfs-watcher" \
      org.opencontainers.image.source="https://github.com/dgongut/media-nfs-watcher" \
      org.opencontainers.image.licenses="MIT" \
      org.opencontainers.image.authors="dgongut" \
      org.opencontainers.image.base.name="${BASE_IMAGE}"

RUN apk add --no-cache bash inotify-tools curl jq tzdata

COPY watch.sh /usr/local/bin/watch.sh
# The label and the version the script logs must be the same one.
RUN chmod 0755 /usr/local/bin/watch.sh && \
    grep -qx "VERSION=\"${VERSION}\"" /usr/local/bin/watch.sh

# "unhealthy" means it is not doing its job; the reason is in
# `docker inspect --format '{{json .State.Health}}' media-nfs-watcher`
HEALTHCHECK --interval=30s --timeout=10s --start-period=2m --retries=2 \
    CMD ["/usr/local/bin/watch.sh", "--health"]

ENTRYPOINT ["/usr/local/bin/watch.sh"]
