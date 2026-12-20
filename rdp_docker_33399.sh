#!/bin/bash
#
# rdp_docker_33399.sh
#
# Builds and starts an XFCE remote desktop (RDP on port 33399) with Google Chrome.
#
# Usage:
#   ./rdp_docker_33399.sh               # rebuild (fresh base image) and start
#   ./rdp_docker_33399.sh --no-cache    # same, but also re-download the latest Chrome
#
# After the first run, a plain "docker-compose down" / "docker-compose up -d"
# works on its own. The ubuntu user and its home directory are baked into the
# image, so there is no ownership problem (black screen) and no need to run
# this script a second time.

set -euo pipefail

# ---------------------------------------------------------------- variables --
DOCKER_DIR="${DOCKER_DIR:-/data/docker-remote-desktop_d}"
COMPOSE_FILE="$DOCKER_DIR/docker-compose.yml"
DOCKERFILE="$DOCKER_DIR/Dockerfile"
HOST_DOWNLOAD_DIR="$DOCKER_DIR/Downloads"
HOST_NAME="${HOSTNAME:-$(hostname)}"
CONTAINER_NAME="remote-desktop"

BUILD_ARGS=(--pull)
if [ "${1:-}" = "--no-cache" ]; then
	BUILD_ARGS+=(--no-cache)
fi

# ------------------------------------------------------------------- checks --
if ! docker info >/dev/null 2>&1; then
	echo "Error: Docker is not running or you don't have proper permissions" >&2
	exit 1
fi

# Support both "docker compose" (plugin) and "docker-compose" (standalone)
if docker compose version >/dev/null 2>&1; then
	DC=(docker compose)
elif command -v docker-compose >/dev/null 2>&1; then
	DC=(docker-compose)
else
	echo "Error: Docker Compose is not installed" >&2
	exit 1
fi

# -------------------------------------------------------------- directories --
mkdir -p "$DOCKER_DIR"
mkdir -p "$HOST_DOWNLOAD_DIR"
chmod 777 "$HOST_DOWNLOAD_DIR" # Ensure proper permissions

# --------------------------------------------------------------- Dockerfile --
# Quoted heredoc: nothing in here is expanded by this script.
cat >"$DOCKERFILE" <<'EOL'
FROM scottyhardy/docker-remote-desktop:latest

# 1) Pre-create the "ubuntu" user exactly like the upstream entrypoint would
#    (uid/gid 1020, home /home/ubuntu). Because the user already exists, the
#    entrypoint skips user creation, and /home/ubuntu is owned by ubuntu even
#    when ./Downloads is bind-mounted inside it.
RUN id ubuntu >/dev/null 2>&1 || ( \
        groupadd --gid 1020 ubuntu && \
        useradd --shell /bin/bash --uid 1020 --gid 1020 --groups sudo \
            --password "$(openssl passwd ubuntu)" \
            --create-home --home-dir /home/ubuntu ubuntu ) && \
    mkdir -p /home/ubuntu/Downloads && \
    chown ubuntu:ubuntu /home/ubuntu /home/ubuntu/Downloads

# 2) Install Google Chrome (apt resolves all of its dependencies)
RUN apt-get update && \
    DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends ca-certificates wget && \
    wget -q -O /tmp/google-chrome.deb https://dl.google.com/linux/direct/google-chrome-stable_current_amd64.deb && \
    DEBIAN_FRONTEND=noninteractive apt-get install -y /tmp/google-chrome.deb && \
    rm -f /tmp/google-chrome.deb && \
    rm -rf /var/lib/apt/lists/*

# 3) Chrome's sandbox does not work inside a container, so always launch it
#    with --no-sandbox (menu/desktop icons and the "google-chrome" command).
RUN sed -i 's|^Exec=/usr/bin/google-chrome-stable|Exec=/usr/bin/google-chrome-stable --no-sandbox --disable-dev-shm-usage|' \
        /usr/share/applications/google-chrome.desktop && \
    printf '#!/bin/sh\nexec /usr/bin/google-chrome-stable --no-sandbox --disable-dev-shm-usage "$@"\n' \
        > /usr/local/bin/google-chrome && \
    chmod +x /usr/local/bin/google-chrome
EOL

# ----------------------------------------------------------- docker-compose --
cat >"$COMPOSE_FILE" <<EOL
services:
  remote-desktop:
    build:
      context: .
      dockerfile: Dockerfile
    image: remote-desktop-chrome:latest
    container_name: $CONTAINER_NAME
    hostname: $HOST_NAME
    shm_size: "2gb"          # Chrome/Firefox crash with Docker's default 64 MB /dev/shm
    ports:
      - "33399:3389"
    volumes:
      - ./Downloads:/Downloads
      - ./Downloads:/home/ubuntu/Downloads
#     - /usr/share/fonts:/usr/local/share/host-fonts:ro
      - /usr/share/fonts:/usr/share/fonts
      - /etc/localtime:/etc/localtime:ro
#     - /etc/timezone:/etc/timezone:ro
    environment:
      - DOWNLOAD_DIR=/Downloads
      - LANG=C.UTF-8
      - LANGUAGE=zh_CN:zh
      - LC_ALL=C.UTF-8
  #   - TZ=Asia/Shanghai
      - TZ=Australia/Perth
    restart: always
EOL

# --------------------------------------------------------------------- main --
echo "Starting Docker Remote Desktop setup..."
cd "$DOCKER_DIR"

# Stop and remove the existing container if it exists
"${DC[@]}" down

# Build the custom image (pulls the latest base image first)
echo "Building the image (first build takes a few minutes)..."
"${DC[@]}" build "${BUILD_ARGS[@]}"

# Start the container
echo "Starting the container..."
"${DC[@]}" up -d

# Safety net: make sure /home/ubuntu is owned by ubuntu. With the baked-in user
# this is always already true; this only matters if something went wrong.
for _ in $(seq 1 60); do
	if docker exec "$CONTAINER_NAME" id ubuntu >/dev/null 2>&1; then
		break
	fi
	sleep 1
done
home_owner="$(docker exec "$CONTAINER_NAME" stat -c '%U' /home/ubuntu 2>/dev/null || true)"
if [ "$home_owner" != "ubuntu" ]; then
	echo "Warning: /home/ubuntu is owned by '${home_owner:-unknown}', fixing..."
	docker exec "$CONTAINER_NAME" chown ubuntu:ubuntu /home/ubuntu ||
		echo "Warning: could not fix ownership of /home/ubuntu" >&2
fi

# Check that the container is running
if [ "$(docker inspect -f '{{.State.Running}}' "$CONTAINER_NAME" 2>/dev/null || true)" = "true" ]; then
	HOST_IP="$(hostname -I 2>/dev/null | awk '{print $1}' || true)"
	chrome_version="$(docker exec "$CONTAINER_NAME" google-chrome-stable --version 2>/dev/null || echo 'not found')"
	echo "Container is running successfully"
	echo "You can connect to the remote desktop using:"
	echo "Downloads will be available in /Downloads inside the container"
	echo "Host: ${HOST_IP:-<this host>}"
	echo "Port: 33399"
	echo "Username: ubuntu"
	echo "Password: ubuntu"
	echo "Chrome: $chrome_version"
else
	echo "Error: Container failed to start" >&2
	"${DC[@]}" logs
	exit 1
fi
