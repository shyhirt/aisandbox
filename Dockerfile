FROM ubuntu:26.04

ENV DEBIAN_FRONTEND=noninteractive
ENV PIP_BREAK_SYSTEM_PACKAGES=1

# --- Versions (change them here, not all over the file) ---
ARG GO_VERSION=1.22.5
ARG KAFKA_VERSION=4.3.1
ARG KAFKA_SCALA=2.13
ARG VALKEY_VERSION=8.0.1
ARG NODE_MAJOR=22
# Name of the in-container user (set by setup.sh; defaults to dev).
# Baked into an ENV below so entrypoint.sh can reuse it at runtime.
ARG SANDBOX_USER=dev
# Host user's UID/GID (Linux: check with `id -u`/`id -g`). The match is critical
# on Linux: it's what makes files in the bind-mounted /workspace yours.
# On macOS (Docker Desktop, virtiofs) ownership is mapped automatically —
# leave the default 1000 (the native 501/20 isn't needed, and GID 20 is taken
# by the `dialout` group in Ubuntu).
ARG HOST_UID=1000
ARG HOST_GID=1000
# Architecture: BuildKit substitutes it automatically (amd64 on x86, arm64 on
# Apple Silicon). The names match the Go/NATS/MinIO release suffixes — no map needed.
ARG TARGETARCH

# 1. Base system software, databases and FFmpeg (+ zstd to unpack Ollama)
RUN apt-get update && apt-get install -y \
    curl wget git build-essential sudo nano jq unzip zstd \
    net-tools iputils-ping openjdk-21-jre-headless \
    python3 python3-pip python3-venv \
    postgresql postgresql-contrib pgcli \
    mysql-server mycli \
    nginx etcd-server etcd-client \
    protobuf-compiler ffmpeg \
    && rm -rf /var/lib/apt/lists/*

# 1b. The sandbox user (${SANDBOX_USER}) with the host's UID/GID.
#     Ubuntu 24.04+ base images already ship a user `ubuntu` with UID 1000 —
#     we remove it to free the UID. Passwordless sudo: services and apt-get
#     inside the container stay available even after privileges are dropped.
RUN userdel -r ubuntu 2>/dev/null || true \
    && groupadd -g ${HOST_GID} ${SANDBOX_USER} \
    && useradd -m -u ${HOST_UID} -g ${HOST_GID} -s /bin/bash ${SANDBOX_USER} \
    && echo "${SANDBOX_USER} ALL=(ALL) NOPASSWD:ALL" > /etc/sudoers.d/${SANDBOX_USER} \
    && chmod 0440 /etc/sudoers.d/${SANDBOX_USER}
# Persist the chosen name for entrypoint.sh (runs as root, then drops to it).
ENV SANDBOX_USER=${SANDBOX_USER}

# 2. Install Node.js (LTS) — the nodesource script is multi-arch
RUN curl -fsSL https://deb.nodesource.com/setup_${NODE_MAJOR}.x | bash - \
    && apt-get install -y nodejs \
    && rm -rf /var/lib/apt/lists/*

# 3. Install Golang (linux-amd64 / linux-arm64 by TARGETARCH)
RUN wget https://go.dev/dl/go${GO_VERSION}.linux-${TARGETARCH}.tar.gz \
    && tar -C /usr/local -xzf go${GO_VERSION}.linux-${TARGETARCH}.tar.gz \
    && rm go${GO_VERSION}.linux-${TARGETARCH}.tar.gz
ENV PATH=$PATH:/usr/local/go/bin

# 4. Install Go tools (Protobuf, Linter, Hot-reload).
#    GOBIN=/usr/local/bin: the default /root/go/bin lives under /root (0700),
#    the sandbox user can't reach it — this way the binaries are world-readable
#    and already on PATH.
RUN GOBIN=/usr/local/bin go install google.golang.org/protobuf/cmd/protoc-gen-go@latest \
    && GOBIN=/usr/local/bin go install google.golang.org/grpc/cmd/protoc-gen-go-grpc@latest \
    && GOBIN=/usr/local/bin go install github.com/golangci/golangci-lint/cmd/golangci-lint@latest \
    && GOBIN=/usr/local/bin go install github.com/air-verse/air@latest \
    && rm -rf /root/go /root/.cache/go-build

# 5. Install NATS Server (releases include linux-amd64 and linux-arm64)
RUN curl -s https://api.github.com/repos/nats-io/nats-server/releases/latest \
    | jq -r --arg a "linux-${TARGETARCH}.tar.gz" '.assets[] | select(.name | endswith($a)) | .browser_download_url' \
    | head -n 1 | xargs wget -O nats.tar.gz \
    && tar -xzf nats.tar.gz \
    && mv nats-server-*-linux-${TARGETARCH}/nats-server /usr/local/bin/ \
    && rm -rf nats.tar.gz nats-server-*

# 6. Install Valkey (build from source — architecture-agnostic)
RUN wget https://github.com/valkey-io/valkey/archive/refs/tags/${VALKEY_VERSION}.tar.gz -O valkey.tar.gz \
    && tar -xzf valkey.tar.gz \
    && cd valkey-* \
    && make \
    && make install \
    && cd .. \
    && rm -rf valkey* \
    && mkdir -p /var/lib/valkey

# 7. Install Apache Kafka (KRaft mode, JVM — multi-arch out of the box)
RUN wget https://downloads.apache.org/kafka/${KAFKA_VERSION}/kafka_${KAFKA_SCALA}-${KAFKA_VERSION}.tgz \
    && tar -xzf kafka_${KAFKA_SCALA}-${KAFKA_VERSION}.tgz -C /opt \
    && mv /opt/kafka_${KAFKA_SCALA}-${KAFKA_VERSION} /opt/kafka \
    && rm kafka_${KAFKA_SCALA}-${KAFKA_VERSION}.tgz

# 8. Install Ollama (install.sh detects arm64/amd64 itself)
RUN curl -fsSL https://ollama.com/install.sh | sh

# 9. Install Playwright + Chromium (with its own system dependencies).
#    We do NOT install chromium-browser via apt: on Ubuntu that's a snap shim
#    which doesn't work inside a container. Playwright installs a working
#    Chromium itself (it has an arm64 Chromium build for Ubuntu).
#    PLAYWRIGHT_BROWSERS_PATH: the default /root/.cache/ms-playwright is not
#    reachable by the sandbox user — put the browsers in a shared /opt and open
#    them for reading. The ENV persists in the image, so the runtime looks there too.
ENV PLAYWRIGHT_BROWSERS_PATH=/opt/pw-browsers
RUN pip install playwright \
    && playwright install chromium --with-deps \
    && chmod -R a+rX /opt/pw-browsers

# 10. Install AI tools and agents
RUN npm install -g @anthropic-ai/claude-code
# NOTE: the packages below are questionable — verify them on PyPI, otherwise
# the whole RUN fails.
# RUN pip install agy openclaw hermes-agent

# 11. Install MinIO and the mc client (linux-amd64 / linux-arm64 by TARGETARCH)
RUN wget https://dl.min.io/server/minio/release/linux-${TARGETARCH}/minio -O /usr/local/bin/minio \
    && chmod +x /usr/local/bin/minio \
    && wget https://dl.min.io/client/mc/release/linux-${TARGETARCH}/mc -O /usr/local/bin/mc \
    && chmod +x /usr/local/bin/mc

# 12. Global screenshot script (via Playwright Chromium)
COPY <<-"EOF" /usr/local/bin/capture.py
import argparse
from playwright.sync_api import sync_playwright

def take_screenshot(url, output_path, width, height):
    with sync_playwright() as p:
        browser = p.chromium.launch(args=["--no-sandbox", "--disable-setuid-sandbox"])
        context = browser.new_context(viewport={"width": width, "height": height})
        page = context.new_page()
        page.goto(url)
        page.wait_for_timeout(2000)
        page.screenshot(path=output_path, full_page=True)
        browser.close()
        print(f"Screenshot {width}x{height} saved: {output_path}")

if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("url")
    parser.add_argument("--out", default="design.png")
    parser.add_argument("--w", type=int, default=1280)
    parser.add_argument("--h", type=int, default=720)
    args = parser.parse_args()
    take_screenshot(args.url, args.out, args.w, args.h)
EOF

RUN chmod +x /usr/local/bin/capture.py

WORKDIR /workspace

COPY entrypoint.sh /entrypoint.sh
RUN chmod +x /entrypoint.sh

ENTRYPOINT ["/entrypoint.sh"]
