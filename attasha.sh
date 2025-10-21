#!/usr/bin/env bash
#
# deploy.sh - Automated deployment of a Dockerized application to a remote Linux server
#
# Features:
# - Interactive prompts (with validation) to collect Git repo, PAT, branch, SSH details, and app port
# - Clones or pulls repository locally using PAT (does not write PAT to logs)
# - Verifies existence of Dockerfile or docker-compose.yml
# - SSH connectivity checks and remote commands execution
# - Installs Docker, docker-compose, and nginx on remote host (idempotent)
# - Transfers project files via rsync
# - Builds & runs containers (docker build/run or docker compose)
# - Creates Nginx reverse proxy config forwarding port 80 -> container internal port
# - Health checks and endpoint validation (curl)
# - Timestamped log file deploy_YYYYMMDD_HHMMSS.log
# - Trap/error handling and meaningful exit codes
# - --cleanup mode to remove created containers, images, nginx config, and project folder on remote host
#
# Exit codes:
#  0  success
#  10 invalid input
#  20 git failure
#  30 ssh/connectivity failure
#  40 remote install failure
#  50 deploy failure
#  60 validation failure
#  70 cleanup failure
#

set -o errexit
set -o nounset
set -o pipefail

# -----------------------
# Config / Defaults
# -----------------------
TIMESTAMP="$(date +%Y%m%d_%H%M%S)"
LOGFILE="deploy_${TIMESTAMP}.log"
VERBOSE=true

# Default branch if user leaves blank
DEFAULT_BRANCH="main"

# Local temp clone location
WORKDIR="${PWD}/deploy_workspace_${TIMESTAMP}"

# Remote paths
REMOTE_BASE="/opt/deployments"
REMOTE_LOG="/var/log/deploy_script.log"

# Colors for terminal output
_green() { printf "\e[32m%s\e[0m\n" "$*"; }
_red()   { printf "\e[31m%s\e[0m\n" "$*"; }
_yellow(){ printf "\e[33m%s\e[0m\n" "$*"; }

# -----------------------
# Logging helpers
# -----------------------
log() {
  local ts
  ts="$(date +'%Y-%m-%d %H:%M:%S')"
  printf "%s %s\n" "$ts" "$*" | tee -a "$LOGFILE"
}

log_debug() { $VERBOSE && log "[DEBUG] $*"; }
log_info()  { log "[INFO]  $*"; }
log_warn()  { log "[WARN]  $*"; _yellow "[WARN] $*"; }
log_err()   { log "[ERROR] $*"; _red "[ERROR] $*"; }

# -----------------------
# Trap & cleanup
# -----------------------
cleanup_local() {
  # do not remove workspace automatically unless explicitly asked later
  log_debug "Local cleanup hook executed."
}
on_exit() {
  local rc=$?
  if [ $rc -ne 0 ]; then
    log_err "Script exited with error code: $rc"
  else
    log_info "Script finished successfully."
  fi
}
trap on_exit EXIT
trap cleanup_local INT TERM

# -----------------------
# Utility functions
# -----------------------
prompt() {
  local prompt_text="$1"
  local var_name="$2"
  local hidden="${3:-false}"
  local default="${4:-}"
  local input

  if [ "$hidden" = "true" ]; then
    read -r -s -p "$prompt_text " input
    echo
  else
    if [ -n "$default" ]; then
      read -r -p "$prompt_text [$default]: " input
      input="${input:-$default}"
    else
      read -r -p "$prompt_text: " input
    fi
  fi
  printf -v "$var_name" '%s' "$input"
}

abort() {
  log_err "$1"
  exit "${2:-1}"
}

# Execute ssh command (non-interactive). Will return combined stdout/stderr.
ssh_exec() {
  local user_at_host="$1"
  local key="$2"
  local cmd="$3"

  ssh -i "$key" -o BatchMode=yes -o ConnectTimeout=15 -o StrictHostKeyChecking=accept-new "$user_at_host" "$cmd"
}

# Robust rsync wrapper
rsync_to_remote() {
  local src="$1"
  local dest_user_at_host="$2"
  local key="$3"
  local dest_path="$4"

  mkdir -p "$(dirname "$LOGFILE")"
  rsync -az --delete --exclude '.git' -e "ssh -i $key -o BatchMode=yes -o StrictHostKeyChecking=accept-new" "$src/" "$dest_user_at_host:$dest_path/" | tee -a "$LOGFILE"
}

# sanitize repo URL and derive project name
repo_to_name() {
  # parameter: full git URL
  local url="$1"
  # remove trailing .git and paths
  local base
  base="$(basename -s .git "$url")"
  printf '%s' "$base"
}

# -----------------------
# CLI args handling
# -----------------------
CLEANUP_MODE=false
while [ "${1:-}" != "" ]; do
  case "$1" in
    --cleanup) CLEANUP_MODE=true; shift ;;
    --no-verbose) VERBOSE=false; shift ;;
    -h|--help)
      cat <<EOF
Usage: $0 [--cleanup] [--no-verbose]

--cleanup  : Remove deployed resources on remote host (interactive).
--no-verbose: Reduce logging verbosity.
EOF
      exit 0
      ;;
    *)
      echo "Unknown option: $1"
      exit 2
      ;;
  esac
done

# -----------------------
# Interactive prompts
# -----------------------
log_info "Starting deployment script. Logs will be saved to $LOGFILE"
mkdir -p "$WORKDIR"
log_debug "Working directory: $WORKDIR"

if [ "$CLEANUP_MODE" = true ]; then
  log_warn "Running in CLEANUP MODE. This will attempt to remove remote deployment resources."
fi

prompt "Enter Git repository URL (HTTPS, e.g. https://github.com/owner/repo.git)" GIT_REPO
if [ -z "${GIT_REPO:-}" ]; then abort "Git repository URL is required." 10; fi

# Ask for PAT securely
prompt "Enter Personal Access Token (PAT) for the repo (input hidden)" GIT_PAT true
if [ -z "${GIT_PAT:-}" ]; then abort "Personal Access Token is required." 10; fi

prompt "Enter branch (press Enter for default: $DEFAULT_BRANCH)" GIT_BRANCH "" "$DEFAULT_BRANCH"
GIT_BRANCH="${GIT_BRANCH:-$DEFAULT_BRANCH}"

prompt "Remote SSH username" REMOTE_USER
if [ -z "${REMOTE_USER:-}" ]; then abort "SSH username required." 10; fi

prompt "Remote server IP or hostname" REMOTE_HOST
if [ -z "${REMOTE_HOST:-}" ]; then abort "Remote server IP/hostname required." 10; fi

prompt "SSH private key path (absolute or relative). Press Enter for ~/.ssh/id_rsa" SSH_KEY_PATH "" "${HOME}/.ssh/id_rsa"
SSH_KEY_PATH="${SSH_KEY_PATH:-${HOME}/.ssh/id_rsa}"
if [ ! -f "$SSH_KEY_PATH" ]; then abort "SSH key not found at $SSH_KEY_PATH" 10; fi

prompt "Application internal container port (e.g., 3000)" APP_PORT
if ! [[ "$APP_PORT" =~ ^[0-9]+$ ]]; then abort "Invalid port number." 10; fi

# We'll expose same port on host (unless user wants to modify later)
HOST_PORT="$APP_PORT"

REMOTE_USER_AT_HOST="${REMOTE_USER}@${REMOTE_HOST}"

PROJECT_NAME="$(repo_to_name "$GIT_REPO")"
if [ -z "$PROJECT_NAME" ]; then PROJECT_NAME="app_${TIMESTAMP}"; fi
LOCAL_REPO_PATH="${WORKDIR}/${PROJECT_NAME}"

log_info "Project name inferred: $PROJECT_NAME"

# -----------------------
# CLEANUP MODE
# -----------------------
if [ "$CLEANUP_MODE" = true ]; then
  log_warn "Confirm cleanup of remote deployment for project '$PROJECT_NAME' on $REMOTE_HOST."
  prompt "Type YES to proceed with cleanup" CONFIRM_CLEANUP
  if [ "$CONFIRM_CLEANUP" != "YES" ]; then
    log_warn "Cleanup aborted by user."
    exit 0
  fi

  # remote cleanup commands
  REMOTE_CLEANUP_CMD=$(cat <<EOF
set -euo pipefail
PROJECT_NAME="${PROJECT_NAME}"
REMOTE_BASE="${REMOTE_BASE}"
NGINX_CONF="/etc/nginx/sites-available/\${PROJECT_NAME}.conf"
NGINX_LINK="/etc/nginx/sites-enabled/\${PROJECT_NAME}.conf"
if [ -d "\${REMOTE_BASE}/\${PROJECT_NAME}" ]; then
  echo "Removing project directory \${REMOTE_BASE}/\${PROJECT_NAME}"
  rm -rf "\${REMOTE_BASE}/\${PROJECT_NAME}"
fi
# Stop docker containers with matching name
containers=\$(docker ps -a --filter "name=\${PROJECT_NAME}" --format "{{.ID}}")
if [ -n "\$containers" ]; then
  docker rm -f \$containers || true
fi
# Remove images with the tag pattern
images=\$(docker images --format "{{.Repository}}:{{.Tag}}" | grep "\${PROJECT_NAME}" || true)
if [ -n "\$images" ]; then
  docker rmi -f \$images || true
fi
if [ -f "\$NGINX_CONF" ]; then
  rm -f "\$NGINX_CONF"
fi
if [ -f "\$NGINX_LINK" ]; then
  rm -f "\$NGINX_LINK"
fi
nginx -t && systemctl reload nginx || true
echo "Cleanup completed."
EOF
)
  log_info "Running remote cleanup..."
  ssh_exec "$REMOTE_USER_AT_HOST" "$SSH_KEY_PATH" "$REMOTE_CLEANUP_CMD" | tee -a "$LOGFILE" || abort "Remote cleanup failed." 70
  log_info "Remote cleanup finished."
  exit 0
fi

# -----------------------
# Clone or pull repo locally (using PAT)
# -----------------------
log_info "Preparing repository..."
masked_repo="$GIT_REPO"
# We'll form an authenticated URL but avoid writing it anywhere
# Only support HTTPS clones here (PAT with https). If user provided SSH URL, switch to plain git clone.
if [[ "$GIT_REPO" =~ ^https?:// ]]; then
  # Insert PAT into URL in the form https://<PAT>@github.com/owner/repo.git
  # But avoid logging the token. Store in variable and use for git clone.
  AUTH_REPO="$(echo "$GIT_REPO" | sed -E "s#https?://#https://$GIT_PAT@#")"
  # Remove PAT from masked_repo for user info
  masked_repo="$(echo "$GIT_REPO" | sed -E "s#(https?://)[^@]+@#\1#g")"
  log_info "Using HTTPS repo authentication."
fi

if [ -d "$LOCAL_REPO_PATH/.git" ]; then
  log_info "Repository already exists locally. Attempting git fetch + checkout..."
  pushd "$LOCAL_REPO_PATH" > /dev/null
  # Ensure we don't leak PAT into logs: use remote set-url with token then fetch then reset
  if [[ "${AUTH_REPO:-}" != "" ]]; then
    git remote set-url origin "$AUTH_REPO" >/dev/null 2>&1 || true
  fi
  if ! git fetch --all --prune --quiet; then
    popd >/dev/null
    abort "git fetch failed." 20
  fi
  git checkout "$GIT_BRANCH" --quiet || git checkout -B "$GIT_BRANCH" origin/"$GIT_BRANCH" || {
    popd >/dev/null
    abort "Failed to checkout branch $GIT_BRANCH" 20
  }
  git pull --rebase --quiet || true
  # reset origin URL to non-authenticated for safety
  git remote set-url origin "$GIT_REPO" >/dev/null 2>&1 || true
  popd >/dev/null
else
  log_info "Cloning repository (branch: $GIT_BRANCH) into $LOCAL_REPO_PATH..."
  mkdir -p "$WORKDIR"
  if [[ "${AUTH_REPO:-}" != "" ]]; then
    if ! git clone --branch "$GIT_BRANCH" --single-branch "$AUTH_REPO" "$LOCAL_REPO_PATH" >/dev/null 2>&1; then
      abort "git clone failed. Please verify repository URL, PAT, and branch." 20
    fi
    # reset origin to remove PAT from config
    pushd "$LOCAL_REPO_PATH" > /dev/null
    git remote set-url origin "$GIT_REPO" >/dev/null 2>&1 || true
    popd >/dev/null
  else
    if ! git clone --branch "$GIT_BRANCH" --single-branch "$GIT_REPO" "$LOCAL_REPO_PATH" >/dev/null 2>&1; then
      abort "git clone failed. Please verify repository URL and branch." 20
    fi
  fi
fi

log_info "Repository ready at $LOCAL_REPO_PATH"

# -----------------------
# Verify Dockerfile or docker-compose.yml
# -----------------------
pushd "$LOCAL_REPO_PATH" > /dev/null
if [ -f "Dockerfile" ] || [ -f "docker-compose.yml" ] || [ -f "docker-compose.yaml" ]; then
  log_info "Found Dockerfile or docker-compose in project."
else
  popd > /dev/null
  abort "No Dockerfile or docker-compose.yml found in repository root." 30
fi
popd > /dev/null

# -----------------------
# SSH connectivity checks
# -----------------------
log_info "Checking SSH connectivity to $REMOTE_USER_AT_HOST..."
if ! ssh -i "$SSH_KEY_PATH" -o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=accept-new "$REMOTE_USER_AT_HOST" "echo connected" >/dev/null 2>&1; then
  abort "Failed to SSH to $REMOTE_USER_AT_HOST. Check network, firewall, and SSH key." 30
fi
log_info "SSH connectivity verified."

# -----------------------
# Prepare remote environment
# -----------------------
log_info "Preparing remote environment on $REMOTE_HOST..."

REMOTE_SETUP_CMD=$(cat <<'REMOTE_CMD'
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive || true

# Detect package manager
if command -v apt-get >/dev/null 2>&1; then
  PKG_UPDATE="apt-get update -y"
  PKG_INSTALL="apt-get install -y"
  DOCKER_PKG="docker.io"
  DOCKER_COMPOSE_PKG="docker-compose"
  NGINX_PKG="nginx"
  PM="apt"
elif command -v yum >/dev/null 2>&1; then
  PKG_UPDATE="yum makecache -y"
  PKG_INSTALL="yum install -y"
  DOCKER_PKG="docker"
  DOCKER_COMPOSE_PKG="docker-compose"
  NGINX_PKG="nginx"
  PM="yum"
elif command -v dnf >/dev/null 2>&1; then
  PKG_UPDATE="dnf makecache -y"
  PKG_INSTALL="dnf install -y"
  DOCKER_PKG="docker"
  DOCKER_COMPOSE_PKG="docker-compose"
  NGINX_PKG="nginx"
  PM="dnf"
else
  echo "Unsupported package manager. Install Docker and Nginx manually." >&2
  exit 1
fi

echo "Package manager: $PM"

# Update packages
echo "Updating package index..."
$PKG_UPDATE || true

# Install Docker if missing
if ! command -v docker >/dev/null 2>&1; then
  echo "Installing Docker..."
  # Try package manager install first
  if [ "$PM" = "apt" ]; then
    $PKG_INSTALL apt-transport-https ca-certificates curl gnupg lsb-release -y || true
    curl -fsSL https://download.docker.com/linux/ubuntu/gpg | gpg --dearmor -o /usr/share/keyrings/docker-archive-keyring.gpg || true
    echo \
      "deb [arch=$(dpkg --print-architecture) signed-by=/usr/share/keyrings/docker-archive-keyring.gpg] https://download.docker.com/linux/ubuntu \
      $(lsb_release -cs) stable" | tee /etc/apt/sources.list.d/docker.list > /dev/null || true
    apt-get update -y || true
    $PKG_INSTALL docker-ce docker-ce-cli containerd.io -y || $PKG_INSTALL docker.io -y || true
  else
    # For yum/dnf, try install docker from repo
    $PKG_INSTALL "$DOCKER_PKG" -y || true
  fi
fi

# Install docker-compose if missing
if ! command -v docker-compose >/dev/null 2>&1; then
  echo "Installing docker-compose (plugin fallback to docker compose)..."
  # Try binary install
  if command -v curl >/dev/null 2>&1; then
    LATEST=$(curl -s https://api.github.com/repos/docker/compose/releases/latest | grep '"tag_name":' | sed -E 's/.*"([^"]+)".*/\1/')
    BINARY_URL="https://github.com/docker/compose/releases/download/${LATEST}/docker-compose-$(uname -s)-$(uname -m)"
    curl -L "$BINARY_URL" -o /usr/local/bin/docker-compose || true
    chmod +x /usr/local/bin/docker-compose || true
  fi
fi

# Install nginx if missing
if ! command -v nginx >/dev/null 2>&1; then
  echo "Installing nginx..."
  $PKG_INSTALL $NGINX_PKG -y || true
fi

# Enable/start services
if systemctl list-unit-files | grep -q docker; then
  systemctl enable --now docker || true
fi
if systemctl list-unit-files | grep -q nginx; then
  systemctl enable --now nginx || true
fi

# Add ubuntu/user to docker group if needed (we'll add generic user later via script on client side)
echo "Remote setup complete. Versions:"
docker --version || true
if command -v docker-compose >/dev/null 2>&1; then docker-compose --version || true; else docker compose version || true; fi
nginx -v || true
REMOTE_CMD
)

log_info "Running remote package installation and service setup (idempotent)."
ssh_exec "$REMOTE_USER_AT_HOST" "$SSH_KEY_PATH" "$REMOTE_SETUP_CMD" | tee -a "$LOGFILE" || abort "Remote environment preparation failed." 40

# Ensure remote base path exists and user is in docker group
log_info "Creating remote project directory $REMOTE_BASE/$PROJECT_NAME..."
ssh_exec "$REMOTE_USER_AT_HOST" "$SSH_KEY_PATH" "sudo mkdir -p '$REMOTE_BASE/$PROJECT_NAME' && sudo chown -R $REMOTE_USER:$REMOTE_USER '$REMOTE_BASE' || true" | tee -a "$LOGFILE" || abort "Failed to create remote project directory." 40

# Add remote user to docker group if not already
log_info "Ensuring remote user $REMOTE_USER is in docker group (may require logout/login to take effect)."
ssh_exec "$REMOTE_USER_AT_HOST" "$SSH_KEY_PATH" "if ! groups $REMOTE_USER | grep -q docker; then sudo usermod -aG docker $REMOTE_USER || true; fi" | tee -a "$LOGFILE" || true

# -----------------------
# Transfer project files
# -----------------------
log_info "Transferring project files to remote host (rsync)..."
rsync_to_remote "$LOCAL_REPO_PATH" "$REMOTE_USER_AT_HOST" "$SSH_KEY_PATH" "$REMOTE_BASE/$PROJECT_NAME" || abort "File transfer failed." 50

# -----------------------
# Deploy on remote host
# -----------------------
log_info "Starting remote deployment commands..."

# Build and run commands differ based on presence of docker-compose vs Dockerfile
REMOTE_DEPLOY_CMD=$(cat <<'DEPLOY_CMD'
set -euo pipefail
PROJECT_NAME="__PROJECT_NAME__"
APP_PORT="__APP_PORT__"
HOST_PORT="__HOST_PORT__"
REMOTE_BASE="__REMOTE_BASE__"
cd "$REMOTE_BASE/$PROJECT_NAME"

# Remove old containers with same name to ensure idempotency
old_containers=$(docker ps -a --filter "name=${PROJECT_NAME}" --format "{{.ID}}")
if [ -n "$old_containers" ]; then
  echo "Stopping and removing old containers..."
  docker rm -f $old_containers || true
fi

# If docker-compose file exists, use it
if [ -f docker-compose.yml ] || [ -f docker-compose.yaml ]; then
  echo "Detected docker-compose. Using docker compose up -d --build"
  # Prefer new docker compose plugin if available
  if docker compose version >/dev/null 2>&1; then
    docker compose pull || true
    docker compose up -d --build --remove-orphans
  else
    docker-compose pull || true
    docker-compose up -d --build --remove-orphans
  fi
else
  # Build image and run container with name PROJECT_NAME
  IMAGE_TAG="${PROJECT_NAME}:latest"
  docker build -t "$IMAGE_TAG" .
  # Remove any existing container
  if docker ps -a --filter "name=$PROJECT_NAME" --format '{{.ID}}' | grep -q .; then
    docker rm -f "$PROJECT_NAME" || true
  fi
  docker run -d --restart unless-stopped --name "$PROJECT_NAME" -p "${HOST_PORT}:${APP_PORT}" "$IMAGE_TAG"
fi

# Wait for container to be healthy (if healthcheck provided) or running
sleep 3
container_id=$(docker ps --filter "name=${PROJECT_NAME}" --format "{{.ID}}")
if [ -z "$container_id" ]; then
  echo "Failed to start container." >&2
  exit 1
fi

# If healthcheck is present, wait up to 60s for healthy
if docker inspect --format='{{json .State.Health}}' "$container_id" >/dev/null 2>&1; then
  echo "Waiting for container health status..."
  for i in {1..12}; do
    status=$(docker inspect --format='{{.State.Health.Status}}' "$container_id")
    echo "Health: $status"
    [ "$status" = "healthy" ] && break
    sleep 5
  done
fi

echo "Deployment finished for $PROJECT_NAME. Container ID: $container_id"
DEPLOY_CMD
)

# Substitute values into remote deploy script
REMOTE_DEPLOY_CMD="${REMOTE_DEPLOY_CMD//__PROJECT_NAME__/$PROJECT_NAME}"
REMOTE_DEPLOY_CMD="${REMOTE_DEPLOY_CMD//__APP_PORT__/$APP_PORT}"
REMOTE_DEPLOY_CMD="${REMOTE_DEPLOY_CMD//__HOST_PORT__/$HOST_PORT}"
REMOTE_DEPLOY_CMD="${REMOTE_DEPLOY_CMD//__REMOTE_BASE__/$REMOTE_BASE}"

ssh_exec "$REMOTE_USER_AT_HOST" "$SSH_KEY_PATH" "$REMOTE_DEPLOY_CMD" | tee -a "$LOGFILE" || abort "Remote deployment failed." 50

# -----------------------
# Configure Nginx reverse proxy
# -----------------------
log_info "Configuring Nginx reverse proxy to forward port 80 -> $HOST_PORT"

REMOTE_NGINX_CONF="/etc/nginx/sites-available/${PROJECT_NAME}.conf"
REMOTE_NGINX_LINK="/etc/nginx/sites-enabled/${PROJECT_NAME}.conf"

NGINX_CONFIG_CONTENT=$(cat <<NGINX
server {
    listen 80;
    server_name _;

    location / {
        proxy_pass http://127.0.0.1:${HOST_PORT};
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_http_version 1.1;
        proxy_set_header Connection "";
        proxy_buffers 256 16k;
        proxy_buffer_size 16k;
    }

    # optional: larger client body size
    client_max_body_size 50M;
}
NGINX
)

# Create nginx config on remote (use sudo)
ssh_exec "$REMOTE_USER_AT_HOST" "$SSH_KEY_PATH" "echo '$NGINX_CONFIG_CONTENT' | sudo tee '$REMOTE_NGINX_CONF' > /dev/null" | tee -a "$LOGFILE" || abort "Failed to write nginx config." 50

# Symlink to sites-enabled
ssh_exec "$REMOTE_USER_AT_HOST" "$SSH_KEY_PATH" "sudo ln -sf '$REMOTE_NGINX_CONF' '$REMOTE_NGINX_LINK' || true" | tee -a "$LOGFILE" || abort "Failed to enable nginx site." 50

# Test nginx config and reload
if ssh -i "$SSH_KEY_PATH" -o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=accept-new "$REMOTE_USER_AT_HOST" "sudo nginx -t" >/dev/null 2>&1; then
  ssh_exec "$REMOTE_USER_AT_HOST" "$SSH_KEY_PATH" "sudo systemctl reload nginx" | tee -a "$LOGFILE" || abort "Failed to reload nginx." 50
else
  ssh_exec "$REMOTE_USER_AT_HOST" "$SSH_KEY_PATH" "sudo cat '$REMOTE_NGINX_CONF'" | tee -a "$LOGFILE"
  abort "Nginx configuration test failed. Aborting." 50
fi

log_info "Nginx configured and reloaded."

# -----------------------
# Validation checks
# -----------------------
log_info "Validating deployment locally and remotely..."

# Check docker service and container status remotely
REMOTE_VALIDATION_CMD=$(cat <<VAL
set -euo pipefail
PROJECT_NAME="${PROJECT_NAME}"
HOST_PORT="${HOST_PORT}"

# Docker running?
if ! systemctl is-active --quiet docker; then
  echo "Docker service is not active." >&2
  exit 2
fi

# Container running?
cid=\$(docker ps --filter "name=\${PROJECT_NAME}" --format "{{.ID}}")
if [ -z "\$cid" ]; then
  echo "Container for \${PROJECT_NAME} is not running." >&2
  exit 3
fi

# If healthcheck exists, print status
if docker inspect --format='{{json .State.Health}}' "\$cid" >/dev/null 2>&1; then
  echo "Health status: \$(docker inspect --format='{{.State.Health.Status}}' \$cid)"
fi

# Test local (remote) curl to nginx
if command -v curl >/dev/null 2>&1; then
  echo "Remote HTTP test via curl to localhost:$HOST_PORT"
  curl -sfS --max-time 10 "http://127.0.0.1:${HOST_PORT}/" || true
fi
VAL
)

ssh_exec "$REMOTE_USER_AT_HOST" "$SSH_KEY_PATH" "$REMOTE_VALIDATION_CMD" | tee -a "$LOGFILE" || log_warn "Remote validation returned non-zero — check logs."

# Also test from local machine to the remote host's public IP on port 80
log_info "Testing HTTP endpoint from local machine: http://${REMOTE_HOST}/"
if command -v curl >/dev/null 2>&1; then
  if curl -I --max-time 10 "http://${REMOTE_HOST}/" | tee -a "$LOGFILE"; then
    log_info "HTTP endpoint reachable via Nginx."
  else
    log_warn "HTTP endpoint not reachable from this machine. Check firewall and security groups."
  fi
else
  log_warn "curl not available locally to test endpoint."
fi

log_info "Deployment complete. See $LOGFILE for details."

exit 0
