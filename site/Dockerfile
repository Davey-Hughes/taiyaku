FROM rust:1.101-alpine AS builder

WORKDIR /work
COPY . .

# The cache mounts are not part of the image, so the binary is copied out of target/ in
# the same step.
RUN --mount=type=cache,target=/usr/local/cargo/registry \
    --mount=type=cache,target=/usr/local/cargo/git \
    --mount=type=cache,target=/work/target \
    cargo build --release --locked && \
    cp target/release/taiyaku-site /taiyaku-site

FROM alpine:latest AS runner

# `apk upgrade` first, so a rebuild ships Alpine's security fixes before alpine:latest is
# republished with them.
RUN apk upgrade --no-cache && \
    apk add --no-cache curl && \
    adduser -S -D -H site

COPY --from=builder /taiyaku-site /usr/local/bin/taiyaku-site

USER site
ENV SITE_ADDR=0.0.0.0:8080
EXPOSE 8080

HEALTHCHECK --interval=30s --timeout=5s --start-period=10s --retries=3 \
  CMD curl -f http://localhost:8080/healthz || exit 1

CMD ["taiyaku-site"]
