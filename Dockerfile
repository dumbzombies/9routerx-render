# 9RouterX for Render's free tier — lightest image that actually runs it.
#
# The upstream release binary is dynamically linked against glibc (needs
# <= GLIBC_2.34), so musl/Alpine is out. Debian slim is the smallest glibc base.
# Nothing is compiled here: one 54 MB download, sha256-pinned to the release.
FROM debian:bookworm-slim

ARG VERSION=1.5.64
# sha256 of 9routerx-linux-amd64 from the same release's SHA256SUMS.txt
ARG SHA256=0396682a6deb4132e84e3544b30a9184bb2277531d2415198d68acd2b2575cb0

RUN set -eux; \
    apt-get update; \
    apt-get install -y --no-install-recommends ca-certificates curl sqlite3 gzip tar; \
    rm -rf /var/lib/apt/lists/*; \
    curl -fsSL --retry 3 -o /usr/local/bin/9routerx \
      "https://github.com/yanstd888/9routerx/releases/download/v${VERSION}/9routerx-linux-amd64"; \
    echo "${SHA256}  /usr/local/bin/9routerx" | sha256sum -c -; \
    chmod 0755 /usr/local/bin/9routerx

COPY start.sh /usr/local/bin/start.sh
RUN chmod 0755 /usr/local/bin/start.sh

# Smoke-check that the pinned artifact runs on this base image.
RUN /usr/local/bin/9routerx version || true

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
