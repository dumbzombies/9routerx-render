# 9RouterX for Render's free tier — the lightest possible image.
#
# No Go toolchain, no Bun, no frontend build: the upstream project publishes a
# static linux/amd64 binary per release, so this image is alpine + that binary.
# Build time is a single 54 MB download; there is nothing to compile.
FROM alpine:3.21

ARG VERSION=1.5.64
# sha256 of 9routerx-linux-amd64 from the same release's SHA256SUMS.txt
ARG SHA256=0396682a6deb4132e84e3544b30a9184bb2277531d2415198d68acd2b2575cb0

RUN apk add --no-cache ca-certificates curl sqlite \
 && curl -fsSL --retry 3 -o /usr/local/bin/9routerx \
      "https://github.com/yanstd888/9routerx/releases/download/v${VERSION}/9routerx-linux-amd64" \
 && echo "${SHA256}  /usr/local/bin/9routerx" | sha256sum -c - \
 && chmod 0755 /usr/local/bin/9routerx

RUN 9routerx --version || true

COPY start.sh /usr/local/bin/start.sh
RUN chmod 0755 /usr/local/bin/start.sh

# Render routes to $PORT (10000 by default) and expects a 0.0.0.0 bind.
ENV PORT=10000 \
    HOST=0.0.0.0 \
    DATA_DIR=/tmp/9routerx \
    GOMEMLIMIT=380MiB \
    GOGC=40 \
    NO_INSTALL_CA=1 \
    AUTO_UPDATE=false \
    LOG_LEVEL=warn

EXPOSE 10000
CMD ["/bin/sh", "/usr/local/bin/start.sh"]
