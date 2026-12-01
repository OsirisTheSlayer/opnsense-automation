# OPNsense Automation

A small Rust web app for viewing DHCP leases and managing static IPv4 reservations through the OPNsense API. The web interface is served by the application on port `3000`.

## Features

- Lists static reservations and dynamic DHCP leases.
- Creates a static reservation from a dynamic lease.
- Edits and deletes static reservations.
- Refreshes the lease list in the background and from the UI.
- Uses a single Rust binary with a built-in HTML interface.

## Install on Proxmox VE

The installer uses the Community Scripts LXC framework to create a Debian 13 container and install the application as a systemd service. The framework enables LXC nesting by default and provides the container, storage, and network settings.

Run this single command from a root shell on the Proxmox VE host, not from inside an LXC:

```bash
bash -c "$(curl -fsSL https://raw.githubusercontent.com/OsirisTheSlayer/opnsense-automation/master/ct/opnsense-automation.sh)"
```

The repository must be publicly accessible. This command downloads and runs the installer as root; review the [installer source](https://github.com/OsirisTheSlayer/opnsense-automation/blob/master/ct/opnsense-automation.sh) and [application installer](https://github.com/OsirisTheSlayer/opnsense-automation/blob/master/install/opnsense-automation-install.sh) before running it. The Community Scripts framework is fetched from its upstream repository, the Rust bootstrap binary is checksum-verified, and application source is built from a pinned Git commit. The installer currently supports amd64 containers.

### Installer prompts and defaults

The framework defaults to 2 CPU cores, 2048 MiB RAM, 12 GiB disk, and an unprivileged container. It lets you configure the container ID, hostname, storage, and network. During installation, the app installer asks for:

- OPNsense URL, API key, and API secret.
- Optional Arcane agent token (entered without echo).
- The web UI username is `admin`; the installer generates a random password.

The installer writes the prompted OPNsense values, optional Arcane token, and generated web credentials to `/opt/opnsense-automation/.env`. The systemd service loads this file with `EnvironmentFile`; the Rust app does not consume `ARCANE_TOKEN`, and this installer does not install an Arcane agent. The `.env`, source revision marker, and `credentials.txt` files are root-only (`0600`) inside the container. Retrieve the generated credentials with `pct exec <container-id> -- cat /opt/opnsense-automation/credentials.txt`. OPNsense TLS certificate verification is always enabled; install the appropriate CA certificate in the container if OPNsense uses a private CA.

The host and new container need internet access to download the Debian template, Community Scripts framework, Rust toolchain, dependencies, and project source. Build tools remain installed in the container; the update action installs or repairs the Rust toolchain if framework cleanup has removed it. Updates rebuild the commit pinned by the current installer and leave the existing environment and credentials files untouched.

When installation completes, open `http://<container-ip>:3000` and authenticate with the web UI credentials. Basic authentication does not encrypt traffic; use an HTTPS reverse proxy or restrict access to a trusted management network and firewall the port.

## OPNsense API configuration

Create an OPNsense API key with permissions for the DHCP/Kea operations the app uses. Enter the OPNsense HTTPS base URL, API key, and API secret when prompted by the installer. The optional Arcane token is also prompted for and stored in the environment file; it is only relevant to an Arcane agent deployment. HTTP is rejected because API credentials must not be sent in cleartext.

The application reads these environment variables:

| Variable | Required | Description |
| --- | --- | --- |
| `OPNSENSE_URL` | Yes | OPNsense base URL, for example `https://192.168.1.1`. |
| `OPNSENSE_KEY` | Yes | OPNsense API key. |
| `OPNSENSE_SECRET` | Yes | OPNsense API secret. |
| `APP_USERNAME` | Yes | Username required to access the UI and API. Must not contain a colon. |
| `APP_PASSWORD` | Yes | Password required to access the UI and API; must be at least 16 bytes. |

When using Docker Compose, set all five variables in the Compose environment or `.env` file. Compose fails if the app username or password is missing.

The optional Arcane connector in `compose.yml` is pinned to an image digest, but mounts the Docker socket to retain full host management. Docker socket access is effectively host-root control; run it only when the Arcane manager and connector are trusted.

## API routes

| Method | Path | Purpose |
| --- | --- | --- |
| `GET` | `/leases` | Return the current lease and reservation list. |
| `POST` | `/refresh` | Refresh the cached list from OPNsense. |
| `POST` | `/static-mappings` | Create a static mapping. |
| `PATCH` | `/static-mappings/{id}` | Edit a static mapping. |
| `DELETE` | `/static-mappings/{id}` | Delete a static mapping. |

The UI refreshes the list every 30 seconds. Static mapping changes require a successful OPNsense API request and DHCP service reconfiguration.

## Run locally

Install a current stable Rust toolchain, configure the required environment variables with a local secrets manager or another method that does not save credentials in shell history, then run:

```bash
cargo run --release
```

Open `http://localhost:3000`. Keep API credentials out of source control and shell history.
