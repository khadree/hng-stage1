#!/usr/bin/env bash

################################################################################
# Production-Grade Docker Deployment Script
# Version: 1.0.0
# Description: Automates setup, deployment, and configuration of Dockerized
#              applications on remote Linux servers with comprehensive logging
#              and error handling.
################################################################################

set -euo pipefail
IFS=$'\n\t'

################################################################################
# GLOBAL VARIABLES
################################################################################

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LOG_FILE="${SCRIPT_DIR}/deploy_$(date +%Y%m%d_%H%M%S).log"
TEMP_DIR=""
REPO_DIR=""
PROJECT_NAME=""
CLEANUP_MODE=false

# Color codes for output
readonly RED='\033[0;31m'
readonly GREEN='\033[0;32m'
readonly YELLOW='\033[1;33m'
readonly BLUE='\033[0;34m'
readonly NC='\033[0m' # No Color

# Exit codes
readonly EXIT_SUCCESS=0
readonly EXIT_INVALID_INPUT=1
readonly EXIT_SSH_FAILED=2
readonly EXIT_DOCKER_FAILED=3
readonly EXIT_NGINX_FAILED=4
readonly EXIT_DEPLOYMENT_FAILED=5
readonly EXIT_VALIDATION_FAILED=6

################################################################################
# LOGGING FUNCTIONS
################################################################################

log() {
    local level="$1"
    shift
    local message="$*"
    local timestamp
    timestamp="$(date '+%Y-%m-%d %H:%M:%S')"
    echo "[${timestamp}] [${level}] ${message}" | tee -a "${LOG_FILE}"
}

log_info() {
    echo -e "${BLUE}[INFO]${NC} $*" | tee -a "${LOG_FILE}"
}

log_success() {
    echo -e "${GREEN}[SUCCESS]${NC} $*" | tee -a "${LOG_FILE}"
}

log_warning() {
    echo -e "${YELLOW}[WARNING]${NC} $*" | tee -a "${LOG_FILE}"
}

log_error() {
    echo -e "${RED}[ERROR]${NC} $*" | tee -a "${LOG_FILE}"
}

################################################################################
# ERROR HANDLING
################################################################################

cleanup() {
    local exit_code=$?
    if [[ -n "${TEMP_DIR}" && -d "${TEMP_DIR}" ]]; then
        log_info "Cleaning up temporary directory: ${TEMP_DIR}"
        rm -rf "${TEMP_DIR}"
    fi
    
    if [[ ${exit_code} -ne 0 ]]; then
        log_error "Script failed with exit code: ${exit_code}"
        log_error "Check log file for details: ${LOG_FILE}"
    fi
}

trap cleanup EXIT
trap 'log_error "Script interrupted by user"; exit 130' INT TERM

error_exit() {
    log_error "$1"
    exit "${2:-1}"
}

################################################################################
# VALIDATION FUNCTIONS
################################################################################

validate_url() {
    local url="$1"
    if [[ ! "${url}" =~ ^https?:// ]]; then
        return 1
    fi
    return 0
}

validate_ip() {
    local ip="$1"
    if [[ "${ip}" =~ ^[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}$ ]]; then
        return 0
    fi
    # Also allow hostnames
    if [[ "${ip}" =~ ^[a-zA-Z0-9]([a-zA-Z0-9\-]{0,61}[a-zA-Z0-9])?(\.[a-zA-Z0-9]([a-zA-Z0-9\-]{0,61}[a-zA-Z0-9])?)*$ ]]; then
        return 0
    fi
    return 1
}

validate_port() {
    local port="$1"
    if [[ "${port}" =~ ^[0-9]+$ ]] && [ "${port}" -ge 1 ] && [ "${port}" -le 65535 ]; then
        return 0
    fi
    return 1
}

normalize_path() {
    local path="$1"
    # Convert Windows paths to Unix-style for Git Bash/WSL
    if [[ "$OSTYPE" == "msys" || "$OSTYPE" == "win32" ]]; then
        # Convert C:\path to /c/path
        path="${path//\\//}"
        if [[ "${path}" =~ ^([A-Za-z]): ]]; then
            local drive="${BASH_REMATCH[1]}"
            path="/${drive,,}${path#*:}"
        fi
    fi
    echo "${path}"
}

validate_ssh_key() {
    local key_path="$1"
    
    # Normalize the path for Windows compatibility
    key_path=$(normalize_path "${key_path}")
    
    if [[ ! -f "${key_path}" ]]; then
        log_error "SSH key not found: ${key_path}"
        return 1
    fi
    if [[ ! -r "${key_path}" ]]; then
        log_error "SSH key is not readable: ${key_path}"
        return 1
    fi
    # Check permissions (should be 600 or 400)
    local perms
    perms=$(stat -c %a "${key_path}" 2>/dev/null || stat -f %A "${key_path}" 2>/dev/null)
    if [[ "${perms}" != "600" && "${perms}" != "400" ]]; then
        log_warning "SSH key has insecure permissions: ${perms}. Fixing..."
        chmod 600 "${key_path}" 2>/dev/null || log_warning "Could not fix permissions (may need to run as administrator)"
    fi
    
    # Store normalized path globally
    SSH_KEY_PATH="${key_path}"
    
    return 0
}

################################################################################
# USER INPUT FUNCTIONS
################################################################################

prompt_input() {
    local prompt="$1"
    local var_name="$2"
    local default="${3:-}"
    local secret="${4:-false}"
    
    if [[ -n "${default}" ]]; then
        prompt="${prompt} [${default}]"
    fi
    
    echo -ne "${BLUE}${prompt}: ${NC}"
    
    if [[ "${secret}" == "true" ]]; then
        read -rs input
        echo
    else
        read -r input
    fi
    
    if [[ -z "${input}" && -n "${default}" ]]; then
        input="${default}"
    fi
    
    eval "${var_name}='${input}'"
}

collect_parameters() {
    log_info "=== Collecting Deployment Parameters ==="
    
    # Git Repository URL
    while true; do
        prompt_input "Enter Git Repository URL" GIT_REPO_URL
        if validate_url "${GIT_REPO_URL}"; then
            break
        fi
        log_error "Invalid URL format. Please enter a valid HTTP(S) URL."
    done
    
    # Personal Access Token
    prompt_input "Enter Personal Access Token (PAT)" GIT_PAT "" true
    if [[ -z "${GIT_PAT}" ]]; then
        error_exit "Personal Access Token is required." ${EXIT_INVALID_INPUT}
    fi
    
    # Branch name
    prompt_input "Enter branch name" GIT_BRANCH "main"
    
    # SSH Username
    prompt_input "Enter SSH username" SSH_USER
    if [[ -z "${SSH_USER}" ]]; then
        error_exit "SSH username is required." ${EXIT_INVALID_INPUT}
    fi
    
    # Server IP
    while true; do
        prompt_input "Enter server IP address or hostname" SERVER_IP
        if validate_ip "${SERVER_IP}"; then
            break
        fi
        log_error "Invalid IP address or hostname format."
    done
    
    # SSH Key Path
    while true; do
        prompt_input "Enter SSH key path" SSH_KEY_PATH "${HOME}/.ssh/id_rsa"
        # Normalize path immediately after input
        SSH_KEY_PATH=$(normalize_path "${SSH_KEY_PATH}")
        if validate_ssh_key "${SSH_KEY_PATH}"; then
            break
        fi
    done
    
    # Application Port
    while true; do
        prompt_input "Enter application internal port" APP_PORT "8080"
        if validate_port "${APP_PORT}"; then
            break
        fi
        log_error "Invalid port number. Must be between 1 and 65535."
    done
    
    log_success "All parameters collected successfully"
    log_info "Repository: ${GIT_REPO_URL}"
    log_info "Branch: ${GIT_BRANCH}"
    log_info "Server: ${SSH_USER}@${SERVER_IP}"
    log_info "Application Port: ${APP_PORT}"
}

################################################################################
# GIT OPERATIONS
################################################################################

clone_repository() {
    log_info "=== Cloning Repository ==="
    
    # Extract repository name
    PROJECT_NAME=$(basename "${GIT_REPO_URL}" .git)
    REPO_DIR="${SCRIPT_DIR}/${PROJECT_NAME}"
    
    # Create authenticated URL
    local auth_url
    if [[ "${GIT_REPO_URL}" =~ ^https://github.com ]]; then
        auth_url="${GIT_REPO_URL/https:\/\//https:\/\/${GIT_PAT}@}"
    elif [[ "${GIT_REPO_URL}" =~ ^https://gitlab.com ]]; then
        auth_url="${GIT_REPO_URL/https:\/\//https:\/\/oauth2:${GIT_PAT}@}"
    else
        auth_url="${GIT_REPO_URL/https:\/\//https:\/\/${GIT_PAT}@}"
    fi
    
    if [[ -d "${REPO_DIR}" ]]; then
        log_warning "Repository directory already exists: ${REPO_DIR}"
        log_info "Pulling latest changes..."
        
        cd "${REPO_DIR}" || error_exit "Failed to enter repository directory" ${EXIT_DEPLOYMENT_FAILED}
        
        if ! git pull origin "${GIT_BRANCH}" 2>&1 | tee -a "${LOG_FILE}"; then
            log_error "Failed to pull latest changes"
            return 1
        fi
    else
        log_info "Cloning repository..."
        if ! git clone -b "${GIT_BRANCH}" "${auth_url}" "${REPO_DIR}" 2>&1 | tee -a "${LOG_FILE}"; then
            log_error "Failed to clone repository"
            return 1
        fi
        
        cd "${REPO_DIR}" || error_exit "Failed to enter repository directory" ${EXIT_DEPLOYMENT_FAILED}
    fi
    
    # Switch to specified branch
    log_info "Checking out branch: ${GIT_BRANCH}"
    if ! git checkout "${GIT_BRANCH}" 2>&1 | tee -a "${LOG_FILE}"; then
        log_error "Failed to checkout branch: ${GIT_BRANCH}"
        return 1
    fi
    
    log_success "Repository cloned/updated successfully"
    return 0
}

verify_docker_files() {
    log_info "=== Verifying Docker Configuration Files ==="
    
    if [[ -f "docker-compose.yml" || -f "docker-compose.yaml" ]]; then
        log_success "Found docker-compose configuration"
        COMPOSE_FILE="docker-compose.yml"
        [[ -f "docker-compose.yaml" ]] && COMPOSE_FILE="docker-compose.yaml"
        USE_COMPOSE=true
        return 0
    elif [[ -f "Dockerfile" ]]; then
        log_success "Found Dockerfile"
        USE_COMPOSE=false
        return 0
    else
        log_error "No Dockerfile or docker-compose.yml found in repository"
        return 1
    fi
}

################################################################################
# SSH OPERATIONS
################################################################################

test_ssh_connection() {
    log_info "=== Testing SSH Connection ==="
    
    log_info "Using SSH key: ${SSH_KEY_PATH}"
    log_info "Connecting to: ${SSH_USER}@${SERVER_IP}"
    
    # Build SSH command with proper quoting
    if ! ssh -i "${SSH_KEY_PATH}" -o StrictHostKeyChecking=no -o ConnectTimeout=10 -o BatchMode=yes "${SSH_USER}@${SERVER_IP}" "echo 'SSH connection successful'" 2>&1 | tee -a "${LOG_FILE}"; then
        log_error "Failed to establish SSH connection"
        log_error "Troubleshooting tips:"
        log_error "  1. Verify the SSH key has correct permissions (chmod 600)"
        log_error "  2. Check if the server IP is correct: ${SERVER_IP}"
        log_error "  3. Ensure the username is correct: ${SSH_USER}"
        log_error "  4. Verify the key is authorized on the server"
        log_error "  5. Try manually: ssh -i \"${SSH_KEY_PATH}\" ${SSH_USER}@${SERVER_IP}"
        return 1
    fi
    
    log_success "SSH connection established"
    return 0
}

execute_remote() {
    local command="$1"
    local description="${2:-Executing remote command}"
    
    log_info "${description}"
    
    if ssh -i "${SSH_KEY_PATH}" -o StrictHostKeyChecking=no "${SSH_USER}@${SERVER_IP}" "${command}" 2>&1 | tee -a "${LOG_FILE}"; then
        return 0
    else
        log_error "Remote command failed: ${description}"
        return 1
    fi
}

################################################################################
# REMOTE ENVIRONMENT SETUP
################################################################################

prepare_remote_environment() {
    log_info "=== Preparing Remote Environment ==="
    
    # Update system packages
    execute_remote "sudo apt-get update -y" "Updating system packages" || return 1
    
    # Check if Docker is installed
    log_info "Checking Docker installation..."
    if ! execute_remote "command -v docker" "Checking Docker" 2>/dev/null; then
        log_info "Installing Docker..."
        execute_remote "curl -fsSL https://get.docker.com -o get-docker.sh && sudo sh get-docker.sh && rm get-docker.sh" "Installing Docker" || return 1
    else
        log_success "Docker is already installed"
    fi
    
    # Check if Docker Compose is installed
    log_info "Checking Docker Compose installation..."
    if ! execute_remote "command -v docker-compose" "Checking Docker Compose" 2>/dev/null; then
        log_info "Installing Docker Compose..."
        execute_remote "sudo curl -L \"https://github.com/docker/compose/releases/latest/download/docker-compose-\$(uname -s)-\$(uname -m)\" -o /usr/local/bin/docker-compose && sudo chmod +x /usr/local/bin/docker-compose" "Installing Docker Compose" || return 1
    else
        log_success "Docker Compose is already installed"
    fi
    
    # Add user to docker group
    log_info "Adding user to Docker group..."
    execute_remote "sudo usermod -aG docker ${SSH_USER} || true" "Adding user to Docker group"
    
    # Enable and start Docker service
    execute_remote "sudo systemctl enable docker && sudo systemctl start docker" "Enabling and starting Docker service" || return 1
    
    # Check if Nginx is installed
    log_info "Checking Nginx installation..."
    if ! execute_remote "command -v nginx" "Checking Nginx" 2>/dev/null; then
        log_info "Installing Nginx..."
        execute_remote "sudo apt-get install -y nginx" "Installing Nginx" || return 1
    else
        log_success "Nginx is already installed"
    fi
    
    # Enable and start Nginx
    execute_remote "sudo systemctl enable nginx && sudo systemctl start nginx" "Enabling and starting Nginx" || return 1
    
    # Verify installations
    log_info "Verifying installations..."
    execute_remote "docker --version && docker-compose --version && nginx -v" "Verifying versions" || return 1
    
    log_success "Remote environment prepared successfully"
    return 0
}

################################################################################
# DEPLOYMENT FUNCTIONS
################################################################################

transfer_files() {
    log_info "=== Transferring Project Files ==="
    
    local remote_path="/home/${SSH_USER}/${PROJECT_NAME}"
    
    # Create remote directory
    execute_remote "mkdir -p ${remote_path}" "Creating remote directory" || return 1
    
    # Check if rsync is available
    if command -v rsync &> /dev/null; then
        # Transfer files using rsync (preferred method)
        log_info "Using rsync to sync files to remote server..."
        if rsync -avz --delete -e "ssh -i \"${SSH_KEY_PATH}\" -o StrictHostKeyChecking=no" \
            "${REPO_DIR}/" "${SSH_USER}@${SERVER_IP}:${remote_path}/" 2>&1 | tee -a "${LOG_FILE}"; then
            log_success "Files transferred successfully using rsync"
            return 0
        else
            log_error "Failed to transfer files using rsync"
            return 1
        fi
    else
        # Fallback to scp with tar for efficient transfer
        log_warning "rsync not found, falling back to scp (less efficient)"
        log_info "Creating tarball for transfer..."
        
        local tar_file="${SCRIPT_DIR}/${PROJECT_NAME}.tar.gz"
        
        # Create tarball excluding .git directory
        if tar -czf "${tar_file}" -C "${REPO_DIR}" --exclude='.git' . 2>&1 | tee -a "${LOG_FILE}"; then
            log_success "Tarball created"
        else
            log_error "Failed to create tarball"
            return 1
        fi
        
        # Transfer tarball
        log_info "Transferring files via scp..."
        if scp -i "${SSH_KEY_PATH}" -o StrictHostKeyChecking=no "${tar_file}" \
            "${SSH_USER}@${SERVER_IP}:/tmp/${PROJECT_NAME}.tar.gz" 2>&1 | tee -a "${LOG_FILE}"; then
            log_success "Tarball transferred"
        else
            log_error "Failed to transfer tarball"
            rm -f "${tar_file}"
            return 1
        fi
        
        # Extract on remote server
        log_info "Extracting files on remote server..."
        if execute_remote "cd ${remote_path} && tar -xzf /tmp/${PROJECT_NAME}.tar.gz && rm /tmp/${PROJECT_NAME}.tar.gz" \
            "Extracting tarball"; then
            log_success "Files extracted successfully"
        else
            log_error "Failed to extract files on remote server"
            rm -f "${tar_file}"
            return 1
        fi
        
        # Clean up local tarball
        rm -f "${tar_file}"
        log_success "Files transferred successfully using scp"
        return 0
    fi
}

deploy_application() {
    log_info "=== Deploying Application ==="
    
    local remote_path="/home/${SSH_USER}/${PROJECT_NAME}"
    local container_name="${PROJECT_NAME}-app"
    
    # Stop and remove existing containers
    log_info "Stopping existing containers..."
    execute_remote "cd ${remote_path} && docker-compose down 2>/dev/null || docker stop ${container_name} 2>/dev/null || true" "Stopping existing containers"
    execute_remote "docker rm ${container_name} 2>/dev/null || true" "Removing old containers"
    
    if [[ "${USE_COMPOSE}" == "true" ]]; then
        # Deploy using docker-compose
        log_info "Deploying with docker-compose..."
        execute_remote "cd ${remote_path} && docker-compose up -d --build" "Building and starting containers" || return 1
    else
        # Deploy using docker build and run
        log_info "Building Docker image..."
        execute_remote "cd ${remote_path} && docker build -t ${PROJECT_NAME}:latest ." "Building Docker image" || return 1
        
        log_info "Starting container..."
        execute_remote "docker run -d --name ${container_name} -p ${APP_PORT}:${APP_PORT} --restart unless-stopped ${PROJECT_NAME}:latest" "Starting container" || return 1
    fi
    
    # Wait for container to start
    log_info "Waiting for container to start..."
    sleep 5
    
    # Check container status
    if execute_remote "docker ps | grep -q ${PROJECT_NAME}" "Checking container status"; then
        log_success "Container is running"
    else
        log_error "Container is not running"
        execute_remote "docker logs ${container_name} 2>&1 | tail -20" "Fetching container logs"
        return 1
    fi
    
    log_success "Application deployed successfully"
    return 0
}

################################################################################
# NGINX CONFIGURATION
################################################################################

configure_nginx() {
    log_info "=== Configuring Nginx Reverse Proxy ==="
    
    local nginx_config="/etc/nginx/sites-available/${PROJECT_NAME}"
    local nginx_enabled="/etc/nginx/sites-enabled/${PROJECT_NAME}"
    
    # Create Nginx configuration
    local config_content="server {
    listen 80;
    server_name ${SERVER_IP};

    location / {
        proxy_pass http://localhost:${APP_PORT};
        proxy_http_version 1.1;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection 'upgrade';
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_cache_bypass \$http_upgrade;
    }
}"
    
    # Write configuration to remote server
    log_info "Creating Nginx configuration..."
    execute_remote "echo '${config_content}' | sudo tee ${nginx_config} > /dev/null" "Writing Nginx config" || return 1
    
    # Enable site
    execute_remote "sudo ln -sf ${nginx_config} ${nginx_enabled}" "Enabling site" || return 1
    
    # Remove default site if it exists
    execute_remote "sudo rm -f /etc/nginx/sites-enabled/default" "Removing default site"
    
    # Test Nginx configuration
    log_info "Testing Nginx configuration..."
    if execute_remote "sudo nginx -t" "Testing Nginx config"; then
        log_success "Nginx configuration is valid"
    else
        log_error "Nginx configuration is invalid"
        return 1
    fi
    
    # Reload Nginx
    execute_remote "sudo systemctl reload nginx" "Reloading Nginx" || return 1
    
    log_success "Nginx configured successfully"
    return 0
}

################################################################################
# VALIDATION FUNCTIONS
################################################################################

validate_deployment() {
    log_info "=== Validating Deployment ==="
    
    local all_checks_passed=true
    
    # Check Docker service
    log_info "Checking Docker service..."
    if execute_remote "sudo systemctl is-active docker" "Checking Docker service status"; then
        log_success "Docker service is running"
    else
        log_error "Docker service is not running"
        all_checks_passed=false
    fi
    
    # Check container status
    log_info "Checking container health..."
    if execute_remote "docker ps --filter name=${PROJECT_NAME} --format '{{.Status}}'" "Checking container status" | grep -q "Up"; then
        log_success "Container is healthy"
    else
        log_error "Container is not healthy"
        all_checks_passed=false
    fi
    
    # Check Nginx service
    log_info "Checking Nginx service..."
    if execute_remote "sudo systemctl is-active nginx" "Checking Nginx status"; then
        log_success "Nginx service is running"
    else
        log_error "Nginx service is not running"
        all_checks_passed=false
    fi
    
    # Test application endpoint
    log_info "Testing application endpoint..."
    sleep 3
    if execute_remote "curl -f -s -o /dev/null -w '%{http_code}' http://localhost" "Testing HTTP endpoint" | grep -qE "^(200|301|302)"; then
        log_success "Application is responding"
    else
        log_warning "Application may not be responding correctly"
    fi
    
    # Display container logs
    log_info "Recent container logs:"
    execute_remote "docker logs ${PROJECT_NAME}-app 2>&1 | tail -10 || docker-compose -f /home/${SSH_USER}/${PROJECT_NAME}/${COMPOSE_FILE:-docker-compose.yml} logs --tail=10" "Fetching logs"
    
    if [[ "${all_checks_passed}" == "true" ]]; then
        log_success "All validation checks passed"
        return 0
    else
        log_error "Some validation checks failed"
        return 1
    fi
}

################################################################################
# CLEANUP FUNCTION
################################################################################

cleanup_deployment() {
    log_info "=== Cleaning Up Deployment ==="
    
    local remote_path="/home/${SSH_USER}/${PROJECT_NAME}"
    
    # Stop and remove containers
    execute_remote "cd ${remote_path} && docker-compose down -v 2>/dev/null || true" "Stopping compose services"
    execute_remote "docker stop ${PROJECT_NAME}-app 2>/dev/null && docker rm ${PROJECT_NAME}-app 2>/dev/null || true" "Removing standalone container"
    
    # Remove images
    execute_remote "docker rmi ${PROJECT_NAME}:latest 2>/dev/null || true" "Removing Docker images"
    
    # Remove Nginx configuration
    execute_remote "sudo rm -f /etc/nginx/sites-enabled/${PROJECT_NAME} /etc/nginx/sites-available/${PROJECT_NAME}" "Removing Nginx config"
    execute_remote "sudo systemctl reload nginx" "Reloading Nginx"
    
    # Remove project files
    execute_remote "rm -rf ${remote_path}" "Removing project files"
    
    log_success "Cleanup completed"
}

################################################################################
# MAIN FUNCTION
################################################################################

main() {
    log_info "========================================="
    log_info "Docker Deployment Script Started"
    log_info "Log file: ${LOG_FILE}"
    log_info "========================================="
    
    # Parse command line arguments
    if [[ $# -gt 0 && "$1" == "--cleanup" ]]; then
        CLEANUP_MODE=true
        log_info "Running in cleanup mode"
    fi
    
    # Collect parameters
    collect_parameters || error_exit "Failed to collect parameters" ${EXIT_INVALID_INPUT}
    
    if [[ "${CLEANUP_MODE}" == "true" ]]; then
        cleanup_deployment
        log_success "Cleanup completed successfully"
        exit ${EXIT_SUCCESS}
    fi
    
    # Clone repository
    clone_repository || error_exit "Failed to clone repository" ${EXIT_DEPLOYMENT_FAILED}
    
    # Verify Docker files
    verify_docker_files || error_exit "No Docker configuration found" ${EXIT_DEPLOYMENT_FAILED}
    
    # Test SSH connection
    test_ssh_connection || error_exit "SSH connection failed" ${EXIT_SSH_FAILED}
    
    # Prepare remote environment
    prepare_remote_environment || error_exit "Failed to prepare remote environment" ${EXIT_DEPLOYMENT_FAILED}
    
    # Transfer files
    transfer_files || error_exit "Failed to transfer files" ${EXIT_DEPLOYMENT_FAILED}
    
    # Deploy application
    deploy_application || error_exit "Failed to deploy application" ${EXIT_DEPLOYMENT_FAILED}
    
    # Configure Nginx
    configure_nginx || error_exit "Failed to configure Nginx" ${EXIT_NGINX_FAILED}
    
    # Validate deployment
    validate_deployment || log_warning "Some validation checks failed, but deployment may still be functional"
    
    log_info "========================================="
    log_success "Deployment completed successfully!"
    log_info "Application URL: http://${SERVER_IP}"
    log_info "Log file: ${LOG_FILE}"
    log_info "========================================="
    
    exit ${EXIT_SUCCESS}
}

################################################################################
# SCRIPT ENTRY POINT
################################################################################

# Run main function
main "$@"