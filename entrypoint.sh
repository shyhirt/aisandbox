#!/bin/bash
echo "🚀 Starting background services..."

# Name of the unprivileged user to drop to. Comes from the image ENV (set at
# build time from the SANDBOX_USER build-arg); the default keeps this script
# working even if run against an older image.
SANDBOX_USER="${SANDBOX_USER:-dev}"

# Services start as root (they need chowns and system users), and at the very
# end the shell is dropped to ${SANDBOX_USER} — so that everything Claude Code /
# air / codegen creates in /workspace is owned by that user, not root:root on
# the bind mount.

# 1. PostgreSQL (has init.d — starts via service)
service postgresql start

# 1b. MySQL — direct start: Ubuntu's mysql-server ships only a systemd unit,
#     and in a container without systemd `service mysql start` fails on systemctl.
mkdir -p /var/run/mysqld
chown -R mysql:mysql /var/run/mysqld /var/lib/mysql
if [ ! -d /var/lib/mysql/mysql ]; then
    echo "🔧 Initializing MySQL data dir..."
    # --initialize requires an empty dir: clean up leftovers from prior attempts
    find /var/lib/mysql -mindepth 1 -maxdepth 1 -exec rm -rf {} +
    mysqld --initialize-insecure --user=mysql --datadir=/var/lib/mysql
fi
mysqld_safe --user=mysql > /var/log/mysqld.log 2>&1 &
# wait for the socket to come up
for i in $(seq 1 30); do
    mysqladmin ping --silent 2>/dev/null && break
    sleep 1
done
echo "✅ MySQL ready"

# 2. Valkey (start the daemon)
valkey-server --daemonize yes

# 3. Nginx
service nginx start

# 4. NATS Server (JetStream enabled)
nats-server -js -p 4222 > /var/log/nats.log 2>&1 &

# 5. etcd
etcd --data-dir=/var/lib/etcd-data > /var/log/etcd.log 2>&1 &

# 6. Kafka (KRaft mode)
#    In 4.x the config lives directly at config/server.properties, there is no
#    config/kraft/ directory.
KAFKA_CONFIG=/opt/kafka/config/server.properties
KAFKA_LOG_DIR=$(grep -E '^log.dirs=' "$KAFKA_CONFIG" | cut -d= -f2-)
KAFKA_LOG_DIR=${KAFKA_LOG_DIR:-/tmp/kraft-combined-logs}
if [ ! -f "${KAFKA_LOG_DIR}/meta.properties" ]; then
    KAFKA_CLUSTER_ID=$(/opt/kafka/bin/kafka-storage.sh random-uuid)
    /opt/kafka/bin/kafka-storage.sh format --standalone \
        -t "$KAFKA_CLUSTER_ID" \
        -c "$KAFKA_CONFIG"
fi
/opt/kafka/bin/kafka-server-start.sh -daemon "$KAFKA_CONFIG"

# 7. MinIO
mkdir -p /var/lib/minio/data
export MINIO_ROOT_USER=admin
export MINIO_ROOT_PASSWORD=adminadmin
minio server /var/lib/minio/data --address ":9000" --console-address ":9001" > /var/log/minio.log 2>&1 &

# 8. Initialize the AI instructions (in English)
AI_RULES_FILE="/workspace/.ai_instructions.md"
if [ ! -f "$AI_RULES_FILE" ]; then
    echo "📄 Generating AI instructions in $AI_RULES_FILE..."
    cat << 'EOF' > "$AI_RULES_FILE"
# System Instructions for AI Agent
You are operating within an isolated All-in-One Docker development container (OS: Ubuntu 26.04). You run as a regular user (`__SANDBOX_USER__`) with passwordless sudo: install any required packages via `sudo apt-get`, `sudo npm -g`, or `pip`. Do NOT run project code, builds, or codegen via sudo — generated files must stay owned by `__SANDBOX_USER__`.
## 🏗 Available Infrastructure (Localhost)
- PostgreSQL (5432), MySQL (3306), Valkey/Redis (6379)
- Kafka (9092), NATS (4222), etcd (2379)
- MinIO (9000, Web UI: 9001, credentials: admin/adminadmin)
- Runtimes: Go 1.22+, Node.js 22+, Python 3
## 👁 Visual UI and Responsive Testing
If your task involves frontend, UI, or layout changes, you **MUST** visually verify the results of your work. Do not guess how the code renders—look at it!
**Commands for screenshot verification:**
- Desktop: `python3 /usr/local/bin/capture.py http://localhost:<PORT> --w 1920 --h 1080 --out desktop.png`
- Mobile: `python3 /usr/local/bin/capture.py http://localhost:<PORT> --w 390 --h 844 --out mobile.png`
**Workflow:**
1. Ensure the local dev server is running.
2. Generate screenshots for both desktop and mobile resolutions.
3. Analyze the generated `desktop.png` and `mobile.png` files using your Vision capabilities.
4. Verify that elements are aligned correctly, text is readable, and mobile navigation (e.g., hamburger menus) collapses properly.
5. If you detect any visual bugs, fix the code and take new screenshots to confirm the fix.
EOF
    # Heredoc is quoted (no shell expansion) — substitute the real user name now.
    sed -i "s/__SANDBOX_USER__/${SANDBOX_USER}/g" "$AI_RULES_FILE"
fi
# The file was created by root before privileges are dropped — hand it to the workspace owner
chown "${SANDBOX_USER}:${SANDBOX_USER}" "$AI_RULES_FILE" 2>/dev/null

# 9. Ollama — models on the shared /var/lib volume, so they aren't re-downloaded
export OLLAMA_MODELS=/var/lib/ollama/models
mkdir -p "$OLLAMA_MODELS"
ollama serve > /var/log/ollama.log 2>&1 &

echo "✅ All services started! Localhost is ready to work."
echo "----------------------------------------------------"
echo "Postgres: localhost:5432 | MySQL: localhost:3306"
echo "Valkey:   localhost:6379 | NATS:  localhost:4222"
echo "Kafka:    localhost:9092 | etcd:  localhost:2379"
echo "MinIO:    localhost:9000 | Web UI: localhost:9001"
echo "----------------------------------------------------"

# Interactive shell — as ${SANDBOX_USER} (PID 1 via exec). setpriv from
# util-linux, unlike `su -`, doesn't spawn an intermediate process and doesn't
# reset the environment (OLLAMA_MODELS and other exports reach the shell).
# If /workspace is mounted under a different owner — warn, but don't fail.
if [ "$(stat -c %u /workspace 2>/dev/null)" != "$(id -u "${SANDBOX_USER}")" ]; then
    echo "⚠️  /workspace is not owned by ${SANDBOX_USER} — check the host UID (id -u)"
fi
export HOME="/home/${SANDBOX_USER}"
export USER="${SANDBOX_USER}"
export LOGNAME="${SANDBOX_USER}"
cd /workspace
exec setpriv --reuid="${SANDBOX_USER}" --regid="${SANDBOX_USER}" --init-groups /bin/bash
