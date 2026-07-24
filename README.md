# xsukax MeshShare

A self-hosted, browser-managed mesh file-sharing service for Linux nodes.

[![License: GPL v3](https://img.shields.io/badge/License-GPLv3-blue.svg)](LICENSE)
[![Python](https://img.shields.io/badge/Python-3.10%2B-blue.svg)](https://www.python.org/)
[![Platform](https://img.shields.io/badge/Platform-Linux%20%2F%20systemd-lightgrey.svg)](#prerequisites)

- **Repository:** [github.com/xsukax/xsukax-MeshShare](https://github.com/xsukax/xsukax-MeshShare)
- **Public mesh node:** [mesh.xsukax.net](https://mesh.xsukax.net)
- **Current installer version:** `3.0.1`
- **Default local port:** `6776/tcp`

## Table of Contents

- [Overview](#overview)
- [How It Works](#how-it-works)
- [Features](#features)
- [Prerequisites](#prerequisites)
- [Installation](#installation)
- [Configuration](#configuration)
- [Usage](#usage)
- [Project Structure](#project-structure)
- [Service Management](#service-management)
- [Updating](#updating)
- [Uninstallation](#uninstallation)
- [Testing](#testing)
- [Contributing](#contributing)
- [Security](#security)
- [License](#license)
- [Author and Maintainers](#author-and-maintainers)
- [Contact and Support](#contact-and-support)

## Overview

**xsukax MeshShare** is a self-hosted file-sharing application that connects Linux machines into a lightweight mesh. It is distributed as a single Bash installer that deploys a FastAPI application, a dedicated Python virtual environment, persistent SQLite storage, and a hardened `systemd` service.

A node can operate in one of two roles:

- **Client / private node:** Connects outward to one or more public MeshShare servers. A client does not require or advertise a public URL.
- **Public server / relay and cache:** Provides an externally reachable HTTPS endpoint, enrolls permitted nodes, synchronizes server and file catalogs, and can cache replicated files for private clients.

A new client joins by entering one public server URL in the web interface. The server enrolls the client, returns the current public-server list and file catalog, and allows the node to discover additional servers automatically without duplicate entries.

Files announced by other nodes are not immediately exposed as browser downloads. They first appear as pending announcements. When the user accepts an announcement, MeshShare downloads the file to local storage, verifies its size and SHA-256 digest, and only then enables the browser download button.

## How It Works

1. The installer creates a dedicated `meshshare` system account and deploys the application under `/opt/meshshare`.
2. Each installation receives a persistent UUID node identifier, an Ed25519 identity key pair, a mesh secret, and a session secret.
3. The first-use setup URL creates a password for the browser interface.
4. A client joins a mesh by submitting one public server HTTPS URL.
5. The public server returns the shared mesh credentials, known public servers, and current file catalog.
6. Nodes periodically exchange authenticated hello messages, peer information, public-server lists, and catalog updates.
7. File owners announce metadata to the mesh. Public servers may hold replicated cache copies when requested.
8. Recipients explicitly accept or decline announced files.
9. Accepted files are stored locally and validated before being offered through the browser.

## Features

- Single-file Linux installer and complete uninstaller.
- Web-based setup, authentication, configuration, sharing, and file-management interface.
- Client and public-server node roles.
- Clients do not need public IP addresses or public URLs.
- URL-based mesh enrollment through one public HTTPS server.
- Automatic public-server discovery and URL deduplication.
- Persistent node identity across upgrades and reinstalls.
- File sharing with user-defined categories.
- Pending, downloading, accepted, declined, and restored file states.
- Local-first acceptance workflow before browser download.
- Optional replication to available public servers.
- Configurable replication factor, upload limit, and cache quota.
- SQLite metadata storage with WAL mode.
- SHA-256 file and request-body integrity verification.
- Ed25519 request signatures and HMAC-SHA256 mesh authentication.
- Timestamp and nonce validation to reduce replay attacks.
- Peer public-key pinning after first authenticated contact.
- Private, loopback, reserved, and LAN peer URLs blocked by default.
- DNS resolution checks for peer URLs.
- Argon2 password hashing.
- CSRF protection for authenticated web actions.
- Login and enrollment rate limiting.
- Secure temporary-file handling and atomic state writes.
- Automatic dependency installation and isolated Python virtual environment.
- Hardened `systemd` service configuration.
- Automatic firewall integration for UFW, firewalld, or iptables when available.
- Safe in-place updates that preserve identity, settings, files, downloads, and database state.
- Built-in health endpoint at `/health`.
- Reverse-proxy and Cloudflare Tunnel compatibility.

## Prerequisites

### Required

- A Linux distribution running `systemd`.
- Root access through `sudo` or a root shell.
- Python `3.10` or newer.
- Internet access during installation for operating-system and Python packages.
- TCP port `6776` available on the host.
- One of the supported package managers:
  - `apt-get`
  - `dnf`
  - `yum`
  - `zypper`
  - `pacman`

The installer automatically installs the required operating-system packages, including Python, `venv`, `pip`, compiler tools, `libffi` development headers, CA certificates, and `curl`.

### Required for a Public Server

- A stable DNS hostname.
- A valid HTTPS endpoint.
- A reverse proxy, Cloudflare Tunnel, or equivalent TLS termination service forwarding to:

```text
http://127.0.0.1:6776
```

MeshShare does **not** generate, renew, or terminate TLS certificates itself.

## Installation

### 1. Clone the Repository

```bash
git clone https://github.com/xsukax/xsukax-MeshShare.git
cd xsukax-MeshShare
```

### 2. Make the Installer Executable

```bash
chmod +x xsukax-meshshare.sh
```

Use the actual downloaded filename when it differs from `xsukax-meshshare.sh`.

### 3. Run the Installer

```bash
sudo ./xsukax-meshshare.sh install
```

The installer will:

- Install required operating-system packages.
- Verify that Python 3.10 or newer is available.
- Create the `meshshare` service user and group.
- Generate the node identity and protected secrets.
- Deploy the embedded FastAPI application.
- Create an isolated Python virtual environment.
- Install and lock Python dependencies.
- Create and enable `meshshare.service`.
- Open TCP port `6776` when a supported firewall is active.
- Start the service.
- Print the first-use setup URL.

### 4. Complete First-Use Setup

The installer prints a one-time URL similar to:

```text
http://127.0.0.1:6776/setup?token=<one-time-token>
```

Open the URL in a browser and create a password containing at least 12 characters. The setup token is removed after the password is created.

For a remote server, use the printed server-address URL or access the service through an SSH tunnel or trusted reverse proxy during initial setup.

## Configuration

Runtime configuration is managed through the web interface. Manual editing of internal JSON files is generally unnecessary.

Open:

```text
http://SERVER-IP:6776
```

Then sign in and select **Settings**.

### Client / Private Node Configuration

1. Keep **Node role** set to **Client / private node**.
2. Leave the public URL empty; clients neither require nor advertise one.
3. Under **Join or add a public server**, enter an HTTPS MeshShare server URL.
4. Select **Connect and synchronize**.

Example public server:

```text
https://mesh.xsukax.net
```

After enrollment, the client imports the server's known public-server list and merges future discoveries without duplicates.

### Public Server Configuration

1. Set **Node role** to **Public server / relay and cache**.
2. Enter the externally reachable HTTPS URL, for example:

```text
https://mesh.example.com
```

3. Configure the reverse proxy or tunnel to forward requests to:

```text
http://127.0.0.1:6776
```

4. Review the following server settings:
   - Allow new nodes to join using the server URL.
   - Accept authenticated cache uploads from mesh members.
   - Replication factor.
   - Server cache limit.
   - Maximum uploaded or shared file size.

5. Save the settings.
6. After all intended nodes have joined a closed mesh, disable URL-based joining.

### Default Settings

| Setting | Default | Description |
|---|---:|---|
| Node role | `client` | Starts as a private client node. |
| Public URL | Empty | Required only for public servers. |
| URL-based joining | Enabled for server mode | Allows clients that know the server URL to request enrollment. |
| Cache uploads | Enabled for server mode | Allows authenticated members to replicate files to the server. |
| Replication factor | `2` | Desired number of public-server cache copies. |
| Maximum upload size | `2048 MB` | Maximum size of uploaded, shared, or cached files. |
| Server cache limit | `100 GB` | Maximum total cache storage on a public server. |
| Synchronization interval | `30 seconds` | Delay between background synchronization cycles. |
| Peer active timeout | `180 seconds` | Time after which a peer is no longer shown as active. |
| Private/LAN URLs | Disabled | Blocks private, loopback, reserved, and LAN peer addresses by default. |

## Usage

### Share a File

1. Open the MeshShare dashboard.
2. Select a local file.
3. Enter or select a category.
4. Keep **Place a copy on available public servers** enabled when private clients need the public mesh to host downloadable copies.
5. Select **Upload and announce**.

The file is stored under:

```text
/var/lib/meshshare/Shared/<category>/
```

MeshShare announces the file metadata to connected public servers and attempts replication according to the configured replication factor.

### Accept an Announced File

1. Locate the item under **Pending file announcements**.
2. Select an available source.
3. Select **Accept**.
4. MeshShare downloads the file in the background.
5. Wait until the transfer and integrity validation complete.
6. Select **Download through browser**.

Accepted files are stored under:

```text
/var/lib/meshshare/Downloads/<category>/<owner-id>/
```

The browser download action appears only after the local file exists and its size and SHA-256 digest match the announcement.

### Decline or Restore an Announcement

- Select **Decline** to hide an announcement without downloading it.
- Use **Show again** in the declined list to return it to the pending list.

### View Node and Server Status

The dashboard displays:

- The local node identifier.
- The current node role.
- The configured public URL, when applicable.
- Shared, downloaded, and cached storage locations.
- Active mesh participants.
- Known public servers.
- Pending, accepted, and declined file announcements.

### Check Application Health

```bash
curl -fsS http://127.0.0.1:6776/health
```

Example response:

```json
{
  "ok": true,
  "version": "3.0.1",
  "node_id": "<node-uuid>",
  "role": "client"
}
```

## Project Structure

### Repository Layout

The current distribution is intentionally centered on one installer file:

```text
.
├── xsukax-meshshare.sh   # Installer, uninstaller, embedded Python application, and service definition
├── README.md             # Project documentation
├── LICENSE               # GNU General Public License v3.0
└── SECURITY.md           # Optional vulnerability-reporting policy
```

The installer embeds the Python application and writes the runtime files during installation.

### Installed Layout

```text
/opt/meshshare/
├── app.py                # Generated FastAPI application
├── requirements.in       # Supported dependency ranges
├── requirements.lock     # Resolved installed dependency versions
└── venv/                 # Isolated Python environment

/etc/meshshare/
├── config.json           # Immutable application path configuration
└── OPERATIONS.md         # Generated operations guide

/var/lib/meshshare/
├── settings.json         # GUI-managed runtime settings
├── meshshare.db          # SQLite metadata database
├── Shared/               # Files shared by this node
├── Downloads/            # Locally accepted remote files
├── Cache/                # Replicated files stored by a public server
├── tmp/                  # Temporary transfer files
└── secrets/              # Node identity, keys, password hash, and session data

/etc/systemd/system/meshshare.service
/usr/local/sbin/xsukax-meshshare
```

Do not expose, publish, or back up the `secrets` directory to an untrusted destination.

## Service Management

### Service Status

```bash
sudo systemctl status meshshare
```

### Start, Stop, or Restart

```bash
sudo systemctl start meshshare
sudo systemctl stop meshshare
sudo systemctl restart meshshare
```

### Follow Logs

```bash
sudo journalctl -u meshshare -f
```

### Show Recent Logs

```bash
sudo journalctl -u meshshare -n 100 --no-pager
```

### Confirm the Listening Port

```bash
sudo ss -ltnp 'sport = :6776'
```

## Updating

Download or pull the newest installer, then run its `install` command again:

```bash
git pull
chmod +x xsukax-meshshare.sh
sudo ./xsukax-meshshare.sh install
```

Reinstallation updates the application while preserving:

- Node identity and cryptographic keys.
- Login password.
- Mesh secret and membership.
- GUI settings.
- Known server list.
- SQLite metadata.
- File acceptance decisions.
- Shared files.
- Accepted downloads.
- Cached files.

The installer removes stale Python bytecode before restarting the service so an older embedded interface is not reused.

## Uninstallation

> [!CAUTION]
> Uninstallation is destructive and permanently removes all MeshShare application data.

Run:

```bash
sudo ./xsukax-meshshare.sh uninstall
```

At the prompt, type:

```text
REMOVE
```

For non-interactive removal:

```bash
sudo env XSUKAX_MESHSHARE_CONFIRM=REMOVE ./xsukax-meshshare.sh uninstall
```

The uninstaller removes:

- The `meshshare.service` unit.
- Application files and Python environment.
- Configuration and generated operations documentation.
- Node identity and mesh credentials.
- Password and session secrets.
- SQLite metadata.
- Shared files, accepted downloads, and cached files.
- The dedicated service user and group.
- Only the firewall rule recorded as having been created by the installer.

Back up required files before uninstalling.

## Testing

The current single-file distribution does not yet include a committed automated test suite. Contributors and maintainers should perform the following validation before submitting a release or pull request.

### Validate Bash Syntax

```bash
bash -n xsukax-meshshare.sh
```

### Run ShellCheck

Install ShellCheck through the operating system package manager, then run:

```bash
shellcheck xsukax-meshshare.sh
```

### Validate the Generated Python Application

After installation:

```bash
sudo /opt/meshshare/venv/bin/python -m py_compile /opt/meshshare/app.py
```

### Service Smoke Test

```bash
sudo systemctl restart meshshare
sudo systemctl is-active --quiet meshshare
curl -fsS http://127.0.0.1:6776/health | python3 -m json.tool
```

### Log Review

```bash
sudo journalctl -u meshshare -n 100 --no-pager
```

Confirm that there are no tracebacks, dependency failures, permission errors, or port conflicts.

### Recommended Multi-Node Integration Test

Use at least one public server and one client node:

1. Configure the server behind HTTPS.
2. Join the client using only the public server URL.
3. Confirm that the client's known-server list is populated.
4. Share a test file from one node.
5. Confirm that the remote node sees a pending announcement.
6. Accept the announcement.
7. Confirm local download completion and browser-download availability.
8. Compare the original and downloaded SHA-256 hashes.
9. Test decline and restore behavior.
10. Restart both services and verify that identities, settings, files, and decisions persist.

Example hash comparison:

```bash
sha256sum original-file downloaded-file
```


## Contributing

Contributions are welcome through GitHub issues and pull requests.

### Contribution Workflow

1. Fork the repository.
2. Create a focused branch:

```bash
git checkout -b feature/descriptive-name
```

3. Make the required changes.
4. Update documentation when behavior, settings, paths, or security assumptions change.
5. Run the validation steps in the [Testing](#testing) section.
6. Commit with a clear message:

```bash
git commit -m "Add descriptive change summary"
```

7. Push the branch and open a pull request.

### Code Standards

- Preserve Bash strict mode and explicit error handling.
- Keep the installer compatible with Bash and supported Linux package managers.
- Maintain Python 3.10 compatibility unless a documented version change is approved.
- Keep the installer version and embedded application version synchronized.
- Use type hints for new Python functions.
- Avoid introducing shell injection, path traversal, SSRF, or unsafe file-handling behavior.
- Preserve atomic writes and restrictive file permissions for secrets and settings.
- Do not weaken request authentication, signature checks, replay protection, or file-integrity validation.
- Keep runtime configuration in the web interface unless a command-line option is essential.
- Do not commit credentials, setup tokens, mesh secrets, private keys, databases, uploaded files, or generated runtime directories.

Because the application is embedded inside a Bash heredoc, changes to Python code must preserve the heredoc boundaries and remain valid when generated as `/opt/meshshare/app.py`.

### Pull Request Expectations

A pull request should include:

- A concise problem statement.
- A description of the implementation.
- Security implications, when applicable.
- Testing performed and results.
- Documentation updates.
- Upgrade or migration notes for stateful changes.

## Security

### Deployment Guidance

- Do not expose the plain HTTP service directly to the public Internet.
- Place public servers behind HTTPS using Cloudflare Tunnel or a trusted reverse proxy.
- Ensure the proxy forwards only to the intended local service.
- Keep the host operating system and Python dependencies updated.
- Restrict administrative access to trusted users and networks.
- Use a strong, unique password of at least 12 characters.
- Back up identity and data only to encrypted, access-controlled storage.
- Never publish `/var/lib/meshshare/secrets`, `settings.json`, or `meshshare.db`.
- Leave private and LAN peer URLs disabled unless the deployment specifically requires them.
- Review firewall rules after installation.

### Enrollment Warning

URL-based enrollment is designed for convenience. While it is enabled, anyone who knows an enrollment-enabled public server URL can request membership and receive the mesh secret through the HTTPS enrollment response.

For a controlled or private mesh:

1. Enable enrollment only during the onboarding period.
2. Join all approved nodes.
3. Disable **Allow new nodes to join this mesh using this server's URL**.
4. Protect the public server URL and administrative interface.
5. Rebuild the mesh secret if unauthorized enrollment is suspected.

### Security Mechanisms

MeshShare currently uses:

- Argon2 password hashing.
- One-time setup tokens.
- Strict same-site browser sessions.
- CSRF tokens for state-changing GUI actions.
- Login and enrollment rate limits.
- HMAC-SHA256 authentication using the shared mesh secret.
- Ed25519 node signatures.
- Request timestamp validation.
- Nonce storage and replay rejection.
- SHA-256 request-body and file-integrity verification.
- Public-key consistency checks for known nodes.
- Private-address and DNS-resolution validation for peer URLs.
- Restrictive file permissions.
- A hardened, unprivileged `systemd` service.

Files are stored unencrypted on the host filesystem. Use full-disk encryption or encrypted storage when data-at-rest protection is required.

### Reporting a Vulnerability

Do not disclose suspected vulnerabilities in a public issue before maintainers have had an opportunity to investigate.

Use GitHub's private vulnerability-reporting or security-advisory feature when enabled:

```text
https://github.com/xsukax/xsukax-MeshShare/security/advisories/new
```

Include:

- The affected version.
- Reproduction steps.
- Expected and observed behavior.
- Security impact.
- Relevant logs with all credentials and secrets removed.
- A suggested remediation, when available.

## License

This project is distributed under the **GNU General Public License version 3.0**.

See the [LICENSE](LICENSE) file for the complete license text.

Suggested source-file identifier:

```text
SPDX-License-Identifier: GPL-3.0-only
```

Any redistribution or modification must comply with the GPL-3.0 license terms, including the obligation to provide corresponding source code for distributed derivative works.

## Author and Maintainers

- **Project:** xsukax MeshShare
- **Primary maintainer:** [@xsukax](https://github.com/xsukax)
- **Repository maintainers:** Contributors with maintainer access to [xsukax/xsukax-MeshShare](https://github.com/xsukax/xsukax-MeshShare)

## Contact and Support

- **Bug reports and feature requests:** [GitHub Issues](https://github.com/xsukax/xsukax-MeshShare/issues)
- **Repository:** [https://github.com/xsukax/xsukax-MeshShare](https://github.com/xsukax/xsukax-MeshShare)
- **Public mesh node / enrollment endpoint:** [https://mesh.xsukax.net](https://mesh.xsukax.net)
- **Security reports:** Use the private process described in [Security](#reporting-a-vulnerability).

When requesting support, include the MeshShare version, Linux distribution, installation command, relevant service status, and sanitized log output:

```bash
sudo systemctl status meshshare --no-pager
sudo journalctl -u meshshare -n 100 --no-pager
```

Remove passwords, setup tokens, mesh secrets, private keys, session data, public IP details you do not wish to disclose, and sensitive filenames before sharing logs.
