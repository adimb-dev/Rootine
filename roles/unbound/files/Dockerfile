FROM alpine:3.19

RUN apk add --no-cache unbound ca-certificates \
    && unbound-anchor -a /etc/unbound/root.key; true \
    && chown -R unbound:unbound /etc/unbound \
    && rm -rf /var/cache/apk/*

EXPOSE 53/udp 53/tcp

HEALTHCHECK --interval=30s --timeout=5s --start-period=10s --retries=3 \
    CMD pgrep unbound || exit 1

ENTRYPOINT ["unbound", "-d", "-c", "/etc/unbound/unbound.conf"]