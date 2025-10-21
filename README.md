# Docker Deployment Script

A production-grade Bash script that automates the complete deployment of Dockerized applications to remote Linux servers with zero-downtime and comprehensive error handling.

## Features

- 🚀 **Automated Deployment** - Clone, build, and deploy in one command
- 🔒 **Secure** - SSH key authentication with PAT-based Git access
- 🐳 **Docker Support** - Works with Dockerfile or docker-compose.yml
- 🌐 **Nginx Integration** - Automatic reverse proxy configuration
- 📝 **Comprehensive Logging** - Timestamped logs for audit trails
- ✅ **Validation** - Health checks and endpoint testing
- 🔄 **Idempotent** - Safe to re-run without breaking existing setups
- 🧹 **Cleanup Mode** - Remove all deployed resources with one flag

## Prerequisites

### Local Machine
- Bash 4.0+
- Git
- SSH client
- tar (for file transfer on Windows)

### Remote Server
- Ubuntu/Debian Linux (auto-installs dependencies)
- SSH access with key authentication
- Sudo privileges

## Quick Start

### 1. Make Script Executable
```bash
chmod +x deploy.sh
```

### 2. Run Deployment
```bash
./deploy.sh
```

### 3. Follow Interactive Prompts
The script will ask for:
- Git repository URL
- Personal Access Token (PAT)
- Branch name (default: `main`)
- SSH username
- Server IP/hostname
- SSH key path
- Application port

## Usage Examples

### Standard Deployment
```bash
./deploy.sh
```

### Cleanup Deployment
```bash
./deploy.sh --cleanup
```

## What It Does

1. ✅ Validates all inputs (URLs, IPs, ports, SSH keys)
2. 📦 Clones/updates Git repository with PAT authentication
3. 🔍 Detects Dockerfile or docker-compose.yml
4. 🔌 Tests SSH connectivity
5. 🛠️ Installs Docker, Docker Compose, and Nginx (if needed)
6. 📤 Transfers project files to remote server
7. 🐳 Builds and runs Docker containers
8. 🌐 Configures Nginx reverse proxy
9. ✔️ Validates deployment with health checks
10. 📋 Generates detailed deployment logs

## Directory Structure

```
project/
├── deploy.sh                    # Main deployment script
├── deploy_YYYYMMDD_HHMMSS.log  # Timestamped log file
└── <cloned-repo>/              # Cloned repository (temporary)
```

## Remote Server Setup

The script automatically:
- Updates system packages
- Installs Docker and Docker Compose
- Configures Docker service
- Installs and configures Nginx
- Sets up reverse proxy on port 80

## Configuration

### Nginx Reverse Proxy
Automatically configured at: `/etc/nginx/sites-available/<project-name>`

```nginx
server {
    listen 80;
    location / {
        proxy_pass http://localhost:<APP_PORT>;
        # ... additional proxy headers
    }
}
```

### Docker Deployment
- **With docker-compose**: `docker-compose up -d --build`
- **With Dockerfile**: `docker build` + `docker run`

## Logging

All operations are logged to: `deploy_YYYYMMDD_HHMMSS.log`

Log levels:
- `[INFO]` - General information
- `[SUCCESS]` - Successful operations
- `[WARNING]` - Non-critical issues
- `[ERROR]` - Critical failures

## Error Handling

The script uses specific exit codes:

| Code | Meaning |
|------|---------|
| 0 | Success |
| 1 | Invalid input |
| 2 | SSH connection failed |
| 3 | Docker operation failed |
| 4 | Nginx configuration failed |
| 5 | Deployment failed |
| 6 | Validation failed |

## Troubleshooting

### SSH Key Permission Error
```bash
chmod 600 /path/to/your/key.pem
```

### Container Not Starting
Check logs:
```bash
ssh user@server "docker logs <container-name>"
```

### Nginx Configuration Error
Test configuration:
```bash
ssh user@server "sudo nginx -t"
```

### Port Already in Use
Stop existing containers:
```bash
./deploy.sh --cleanup
```

## Security Best Practices

- ✅ Use SSH keys (never passwords)
- ✅ Personal Access Tokens are hidden during input
- ✅ SSH keys validated for proper permissions (600)
- ✅ StrictHostKeyChecking disabled only for automation
- ✅ PAT not stored in logs or history

## Platform Support

- ✅ Linux (native)
- ✅ macOS
- ✅ Windows (Git Bash, WSL, MSYS2)
- ✅ Automatic path normalization for Windows

## Contributing

Suggestions and improvements welcome! This script is designed to be:
- **Robust** - Handles edge cases and errors gracefully
- **Maintainable** - Well-commented and modular
- **Extensible** - Easy to add new features

## License

MIT License - Free to use and modify

## Support

For issues or questions:
1. Check the log file for detailed error messages
2. Review troubleshooting section
3. Verify prerequisites are met

---

**Author**: Kadiri George 
**Version**: 1.0.0  
**Last Updated**: October 2025