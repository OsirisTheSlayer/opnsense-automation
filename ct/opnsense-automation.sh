#!/usr/bin/env bash
set -Eeuo pipefail

REPOSITORY="https://github.com/OsirisTheSlayer/opnsense-automation.git"
SOURCE_REVISION="2c53d775d1773b4c9db0ebbd1a493714ca64daf9"
RUSTUP_INIT_SHA256="b1c8cb14e30889e7e2999e6b69e62d9e9b9ffc0f4df8180564d306d9680e6c55"
APP_NAME="dhcp-web"
UI_TITLE="OPNsense Automation LXC Installer"
UI_BACKTITLE="Proxmox VE"

fail() {
    local message="$*"
    if command -v whiptail >/dev/null 2>&1 && [[ -t 0 ]]; then
        whiptail --backtitle "$UI_BACKTITLE" --title "$UI_TITLE" --msgbox "Error: $message" 10 76 || true
    else
        printf 'Error: %s\n' "$message" >&2
    fi
    exit 1
}

prompt_default() {
    local label="$1"
    local default="$2"
    local value
    value="$(whiptail --backtitle "$UI_BACKTITLE" --title "$UI_TITLE" \
        --inputbox "$label" 10 76 "$default" 3>&1 1>&2 2>&3)" || fail "Installation cancelled."
    printf '%s' "${value:-$default}"
}

prompt_value() {
    local label="$1"
    local value
    value="$(whiptail --backtitle "$UI_BACKTITLE" --title "$UI_TITLE" \
        --inputbox "$label" 10 76 3>&1 1>&2 2>&3)" || fail "Installation cancelled."
    printf '%s' "$value"
}

prompt_secret() {
    local label="$1"
    local value
    value="$(whiptail --backtitle "$UI_BACKTITLE" --title "$UI_TITLE" \
        --passwordbox "$label" 10 76 3>&1 1>&2 2>&3)" || fail "Installation cancelled."
    printf '%s' "$value"
}

select_option() {
    local prompt="$1"
    local default="$2"
    shift 2
    local value
    value="$(whiptail --backtitle "$UI_BACKTITLE" --title "$UI_TITLE" \
        --default-item "$default" --menu "$prompt" 18 76 8 "$@" 3>&1 1>&2 2>&3)" \
        || fail "Installation cancelled."
    printf '%s' "$value"
}

require_number() {
    [[ "$2" =~ ^[1-9][0-9]*$ ]] || fail "$1 must be a positive whole number."
}

systemd_quote() {
    local value="$1"
    value=${value//\\/\\\\}
    value=${value//\"/\\\"}
    printf '"%s"' "$value"
}

[[ "$EUID" -eq 0 ]] || fail "Run this installer as root on the Proxmox host."
command -v whiptail >/dev/null || fail "whiptail is required for the installer dialogs."
command -v pct >/dev/null || fail "This does not appear to be a Proxmox VE host (pct not found)."
command -v pveam >/dev/null || fail "pveam is required to download the Debian LXC template."
command -v pvesm >/dev/null || fail "pvesm is required to find Proxmox storage."
command -v pvesh >/dev/null || fail "pvesh is required to allocate a container ID."

if [[ -t 0 && -t 1 ]]; then
    :
else
    fail "This installer needs an interactive terminal for its dialog interface."
fi

whiptail --backtitle "$UI_BACKTITLE" --title "$UI_TITLE" \
    --msgbox "This wizard will create a Debian 12 LXC and install the OPNsense automation service." 10 76

CTID_DEFAULT="$(pvesh get /cluster/nextid)"
CTID="$(prompt_default "Container ID" "$CTID_DEFAULT")"
[[ "$CTID" =~ ^[1-9][0-9]{1,8}$ ]] || fail "Container ID must be numeric."
pct status "$CTID" >/dev/null 2>&1 && fail "Container $CTID already exists."

HOSTNAME="$(prompt_default "Container hostname" "opnsense-automation")"
[[ "$HOSTNAME" =~ ^[a-zA-Z0-9][a-zA-Z0-9.-]*$ ]] || fail "Invalid hostname."

CORES="$(prompt_default "CPU cores" "2")"
MEMORY="$(prompt_default "Memory in MiB" "2048")"
DISK="$(prompt_default "Root disk in GiB" "12")"
require_number "CPU cores" "$CORES"
require_number "Memory" "$MEMORY"
require_number "Root disk size" "$DISK"

mapfile -t ROOT_STORAGES < <(pvesm status -content rootdir | awk 'NR > 1 && $3 == "active" { print $1 }')
mapfile -t TEMPLATE_STORAGES < <(pvesm status -content vztmpl | awk 'NR > 1 && $3 == "active" { print $1 }')
(( ${#ROOT_STORAGES[@]} > 0 )) || fail "No active storage supports LXC root directories."
(( ${#TEMPLATE_STORAGES[@]} > 0 )) || fail "No active storage supports LXC templates."

ROOT_STORAGE_OPTIONS=()
for storage in "${ROOT_STORAGES[@]}"; do
    ROOT_STORAGE_OPTIONS+=("$storage" "LXC container storage")
done
ROOT_STORAGE="$(select_option "Select storage for the container" "${ROOT_STORAGES[0]}" "${ROOT_STORAGE_OPTIONS[@]}")"
TEMPLATE_STORAGE_OPTIONS=()
for storage in "${TEMPLATE_STORAGES[@]}"; do
    TEMPLATE_STORAGE_OPTIONS+=("$storage" "LXC template storage")
done
TEMPLATE_STORAGE="$(select_option "Select storage for the Debian template" "${TEMPLATE_STORAGES[0]}" "${TEMPLATE_STORAGE_OPTIONS[@]}")"
[[ " ${ROOT_STORAGES[*]} " == *" $ROOT_STORAGE "* ]] || fail "Storage '$ROOT_STORAGE' is not an active LXC root-directory storage."
[[ " ${TEMPLATE_STORAGES[*]} " == *" $TEMPLATE_STORAGE "* ]] || fail "Storage '$TEMPLATE_STORAGE' is not an active template storage."

BRIDGE="$(prompt_default "Network bridge" "vmbr0")"
[[ -d "/sys/class/net/$BRIDGE" ]] || fail "Network bridge '$BRIDGE' does not exist on this Proxmox host."
IP_MODE="$(select_option "Select IPv4 configuration" "dhcp" \
    dhcp "Use DHCP" \
    static "Set a static IPv4 address")"
case "$IP_MODE" in
    dhcp)
        NET_CONFIG="name=eth0,bridge=$BRIDGE,ip=dhcp"
        ;;
    static)
        IP_CIDR="$(prompt_default "Static IPv4 address with prefix" "192.168.1.50/24")"
        GATEWAY="$(prompt_default "IPv4 gateway" "192.168.1.1")"
        NET_CONFIG="name=eth0,bridge=$BRIDGE,ip=$IP_CIDR,gw=$GATEWAY"
        ;;
    *)
        fail "Choose either dhcp or static."
        ;;
esac

OPNSENSE_URL="$(prompt_value "OPNsense HTTPS URL (for example https://192.168.1.1)")"
[[ "$OPNSENSE_URL" =~ ^https://[^[:space:]]+$ ]] || fail "Enter an OPNsense HTTPS URL."
OPNSENSE_KEY="$(prompt_secret "OPNsense API key")"
[[ -n "$OPNSENSE_KEY" ]] || fail "The OPNsense API key cannot be empty."
OPNSENSE_SECRET="$(prompt_secret "OPNsense API secret")"
[[ -n "$OPNSENSE_SECRET" ]] || fail "The OPNsense API secret cannot be empty."

ARCANE_TOKEN=""
ARCANE_TOKEN="$(prompt_secret "Arcane agent token (optional; leave blank if unused)")"

APP_USERNAME="admin"
APP_PASSWORD="$(od -An -N24 -tx1 /dev/urandom | tr -d '[:space:]')"
(( ${#APP_PASSWORD} == 48 )) || fail "Could not generate the web UI password."

TMP_DIR="$(mktemp -d)"
chmod 700 "$TMP_DIR"
trap 'status=$?; rm -rf "$TMP_DIR"; if [[ $status -ne 0 ]]; then printf "Installation failed (exit %s). Container %s may have been created; inspect it before retrying.\n" "$status" "$CTID" >&2; fi; exit "$status"' EXIT

cat > "$TMP_DIR/$APP_NAME.env" <<EOF
ARCANE_TOKEN=$(systemd_quote "$ARCANE_TOKEN")
OPNSENSE_URL=$(systemd_quote "$OPNSENSE_URL")
OPNSENSE_KEY=$(systemd_quote "$OPNSENSE_KEY")
OPNSENSE_SECRET=$(systemd_quote "$OPNSENSE_SECRET")
APP_USERNAME=$(systemd_quote "$APP_USERNAME")
APP_PASSWORD=$(systemd_quote "$APP_PASSWORD")
EOF
chmod 600 "$TMP_DIR/$APP_NAME.env"
cat > "$TMP_DIR/credentials.txt" <<EOF
Web UI username: $APP_USERNAME
Web UI password: $APP_PASSWORD
EOF
chmod 600 "$TMP_DIR/credentials.txt"
unset APP_PASSWORD OPNSENSE_KEY OPNSENSE_SECRET ARCANE_TOKEN

cat > "$TMP_DIR/$APP_NAME.service" <<'EOF'
[Unit]
Description=OPNsense DHCP and static reservation manager
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=dhcp-web
Group=dhcp-web
EnvironmentFile=/opt/opnsense-automation/.env
ExecStart=/usr/local/bin/dhcp-web
Restart=on-failure
RestartSec=5
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=strict
ProtectHome=true
UMask=0077

[Install]
WantedBy=multi-user.target
EOF

printf '\nUpdating Proxmox template list...\n'
pveam update
TEMPLATE="$(pveam available --section system | awk '$2 ~ /^debian-12-standard_/ { print $2 }' | sort -V | tail -n 1)"
[[ -n "$TEMPLATE" ]] || fail "Could not find an available Debian 12 standard LXC template."
if ! pveam list "$TEMPLATE_STORAGE" | grep -Fq "$TEMPLATE"; then
    pveam download "$TEMPLATE_STORAGE" "$TEMPLATE"
fi

printf '\nCreating container %s...\n' "$CTID"
pct create "$CTID" "$TEMPLATE_STORAGE:vztmpl/$TEMPLATE" \
    --hostname "$HOSTNAME" \
    --ostype debian \
    --arch amd64 \
    --cores "$CORES" \
    --memory "$MEMORY" \
    --swap 512 \
    --rootfs "$ROOT_STORAGE:$DISK" \
    --net0 "$NET_CONFIG" \
    --onboot 1 \
    --unprivileged 1
pct start "$CTID"

printf 'Installing build dependencies and compiling the application...\n'
pct exec "$CTID" -- env \
    "REPOSITORY=$REPOSITORY" \
    "SOURCE_REVISION=$SOURCE_REVISION" \
    "RUSTUP_INIT_SHA256=$RUSTUP_INIT_SHA256" \
    bash -lc '
    set -euo pipefail
    apt-get update
    DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
        build-essential ca-certificates cmake curl git
    curl -fsSL https://static.rust-lang.org/rustup/dist/x86_64-unknown-linux-gnu/rustup-init \
        -o /tmp/rustup-init
    if ! printf "%s  %s\n" "$RUSTUP_INIT_SHA256" /tmp/rustup-init | sha256sum --check --status; then
        echo "Rustup installer checksum mismatch; refusing to execute." >&2
        exit 1
    fi
    /tmp/rustup-init -y --profile minimal
    rm -f /tmp/rustup-init
    export PATH="/root/.cargo/bin:$PATH"
    git clone --no-checkout --single-branch --branch master "$REPOSITORY" /tmp/opnsense-automation-build
    git -C /tmp/opnsense-automation-build checkout --detach "$SOURCE_REVISION"
    test "$(git -C /tmp/opnsense-automation-build rev-parse HEAD)" = "$SOURCE_REVISION"
    cd /tmp/opnsense-automation-build
    install -d -o root -g root -m 0700 /opt/opnsense-automation
    cp .env.example /opt/opnsense-automation/.env
    chmod 600 /opt/opnsense-automation/.env
    cargo build --locked --release --jobs 2
    install -o root -g root -m 0755 "target/release/dhcp-web" /usr/local/bin/dhcp-web
    groupadd --system dhcp-web
    useradd --system --gid dhcp-web --home-dir /nonexistent --shell /usr/sbin/nologin dhcp-web
'

pct push "$CTID" "$TMP_DIR/$APP_NAME.env" "/opt/opnsense-automation/.env"
pct push "$CTID" "$TMP_DIR/credentials.txt" "/opt/opnsense-automation/credentials.txt"
pct push "$CTID" "$TMP_DIR/$APP_NAME.service" "/etc/systemd/system/$APP_NAME.service"
pct exec "$CTID" -- chown root:root /opt/opnsense-automation/.env /opt/opnsense-automation/credentials.txt
pct exec "$CTID" -- chmod 600 /opt/opnsense-automation/.env /opt/opnsense-automation/credentials.txt
pct exec "$CTID" -- systemctl daemon-reload
pct exec "$CTID" -- systemctl enable --now "$APP_NAME.service"
pct exec "$CTID" -- systemctl is-active --quiet "$APP_NAME.service"

printf 'Removing build-only files and dependencies...\n'
pct exec "$CTID" -- bash -lc '
    set -euo pipefail
    rm -rf /tmp/opnsense-automation-build /root/.cargo /root/.rustup
    DEBIAN_FRONTEND=noninteractive apt-get purge -y build-essential cmake curl git
    apt-get autoremove -y
    apt-get clean
    rm -rf /var/lib/apt/lists/*
'

CONTAINER_IP="$(pct exec "$CTID" -- hostname -I | awk '{ print $1 }')"
whiptail --backtitle "$UI_BACKTITLE" --title "$UI_TITLE" \
    --msgbox "Installation complete.

Container:   $CTID ($HOSTNAME)
Web UI:      http://${CONTAINER_IP:-<container-ip>}:3000
Username:    $APP_USERNAME
Credentials: pct exec $CTID -- cat /opt/opnsense-automation/credentials.txt
Service:     pct exec $CTID -- systemctl status $APP_NAME" 16 80
