# SEB Server installer

This repository contains scripts for two installation approaches to the
official SEB Server Docker deployment:

- `sebctl.sh` is the interactive installer and management CLI for Ubuntu Server
  22.04/24.04. It uses the official `bundled/dockerhub` deployment.
- `install-seb-server.sh` installs the `bundled_ssl` deployment and obtains a
  Let's Encrypt certificate. It requires the domain to resolve to this server
  and ports 80/443 to be reachable.
- `ec2install.sh` is the earlier EC2-specific `bundled_ssl` installer.

Use one installer only; they use different upstream deployment directories and
should not be mixed on the same host. Review the official SEB Server release
notes and production-sizing guidance before deployment.

## `sebctl.sh`

Run as root, or with `sudo`:

```sh
sudo ./sebctl.sh install --domain seb.example.com
sudo ./sebctl.sh status
sudo ./sebctl.sh logs
sudo ./sebctl.sh backup /var/backups/sebserver
```

The configuration backup includes deployment files and credentials but is not
a live database or exam-data backup. Follow the upstream documentation for
backing up Docker volumes and the database. Configure HTTPS and cloud firewall
rules separately; the installer does not enable UFW.

## `install-seb-server.sh`

```sh
sudo ./install-seb-server.sh seb.example.com admin@example.com
```

This installer modifies the upstream Compose port mappings and nginx config,
and creates a Certbot renewal hook. Its `.env` contains secrets and must be
backed up securely.

## Local checks

These non-destructive checks validate shell syntax and CLI help; they do not
install packages or start containers:

```sh
bash -n ec2install.sh install-seb-server.sh sebctl.sh
./sebctl.sh help
```
