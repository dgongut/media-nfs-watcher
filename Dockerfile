FROM alpine:3.22

RUN apk add --no-cache bash inotify-tools curl jq tzdata

COPY watch.sh /usr/local/bin/watch.sh
RUN chmod 0755 /usr/local/bin/watch.sh

# "unhealthy" means it is not doing its job; the reason is in
# `docker inspect --format '{{json .State.Health}}' media-nfs-watcher`
HEALTHCHECK --interval=30s --timeout=10s --start-period=2m --retries=2 \
    CMD ["/usr/local/bin/watch.sh", "--health"]

ENTRYPOINT ["/usr/local/bin/watch.sh"]
