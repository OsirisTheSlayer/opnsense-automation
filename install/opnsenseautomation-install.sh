#!/usr/bin/env bash

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

APP_HOME="/opt/opnsense-automation"
APP_SERVICE="dhcp-web"
REPOSITORY="https://github.com/OsirisTheSlayer/opnsense-automation.git"
RUSTUP_INIT_SHA256="b1c8cb14e30889e7e2999e6b69e62d9e9b9ffc0f4df8180564d306d9680e6c55"
SOURCE_REVISION="${APPLICATION_VERSION:-}"

fail() {
  msg_error "$*"
  exit 1
}

prompt_value() {
  local label="$1"
  local value
  value="$(whiptail --title "OPNsense Automation" --inputbox "$label" 10 76 3>&1 1>&2 2>&3)" \
    || fail "Installation cancelled."
  printf '%s' "$value"
}

prompt_secret() {
  local label="$1"
  local value
  value="$(whiptail --title "OPNsense Automation" --passwordbox "$label" 10 76 3>&1 1>&2 2>&3)" \
    || fail "Installation cancelled."
  printf '%s' "$value"
}

systemd_quote() {
  local value="$1"
  value=${value//\\/\\\\}
  value=${value//\"/\\\"}
  printf '"%s"' "$value"
}

[[ "$SOURCE_REVISION" =~ ^[0-9a-f]{40}$ ]] || fail "The configured source revision is invalid."
[[ "$(dpkg --print-architecture)" == "amd64" ]] || fail "This installer currently supports amd64 containers only."

msg_info "Installing build and prompt dependencies"
$STD apt-get install -y --no-install-recommends \
  build-essential ca-certificates cmake curl git whiptail
msg_ok "Installed build and prompt dependencies"

OPNSENSE_URL="$(prompt_value "OPNsense HTTPS URL (for example https://192.168.1.1)")"
[[ "$OPNSENSE_URL" =~ ^https://[^[:space:]]+$ ]] || fail "Enter an OPNsense HTTPS URL."
OPNSENSE_KEY="$(prompt_secret "OPNsense API key")"
[[ -n "$OPNSENSE_KEY" ]] || fail "The OPNsense API key cannot be empty."
OPNSENSE_SECRET="$(prompt_secret "OPNsense API secret")"
[[ -n "$OPNSENSE_SECRET" ]] || fail "The OPNsense API secret cannot be empty."
ARCANE_TOKEN="$(prompt_secret "Arcane agent token (optional; leave blank if unused)")"

APP_USERNAME="admin"
APP_PASSWORD="$(od -An -N24 -tx1 /dev/urandom | tr -d '[:space:]')"
(( ${#APP_PASSWORD} == 48 )) || fail "Could not generate the web UI password."

BUILD_DIR="$(mktemp -d)"
trap 'rm -rf "$BUILD_DIR"' EXIT

msg_info "Installing the Rust toolchain"
curl -fsSL --retry 3 --connect-timeout 10 \
  https://static.rust-lang.org/rustup/dist/x86_64-unknown-linux-gnu/rustup-init \
  -o "$BUILD_DIR/rustup-init"
if ! printf '%s  %s\n' "$RUSTUP_INIT_SHA256" "$BUILD_DIR/rustup-init" | sha256sum --check --status; then
  fail "Rustup installer checksum mismatch; refusing to execute."
fi
chmod 700 "$BUILD_DIR/rustup-init"
"$BUILD_DIR/rustup-init" -y --profile minimal
export PATH="/root/.cargo/bin:$PATH"
msg_ok "Installed the Rust toolchain"

msg_info "Building ${APP_SERVICE}"
git clone --no-checkout --single-branch --branch master "$REPOSITORY" "$BUILD_DIR/source"
git -C "$BUILD_DIR/source" checkout --detach "$SOURCE_REVISION"
[[ "$(git -C "$BUILD_DIR/source" rev-parse HEAD)" == "$SOURCE_REVISION" ]] \
  || fail "The checked-out source does not match the configured revision."
(cd "$BUILD_DIR/source" && cargo build --locked --release --jobs 2)
install -o root -g root -m 0755 "$BUILD_DIR/source/target/release/dhcp-web" /usr/local/bin/dhcp-web
msg_ok "Built ${APP_SERVICE}"

install -d -o root -g root -m 0700 "$APP_HOME"
cat > "$APP_HOME/.env" <<EOF
ARCANE_TOKEN=$(systemd_quote "$ARCANE_TOKEN")
OPNSENSE_URL=$(systemd_quote "$OPNSENSE_URL")
OPNSENSE_KEY=$(systemd_quote "$OPNSENSE_KEY")
OPNSENSE_SECRET=$(systemd_quote "$OPNSENSE_SECRET")
APP_USERNAME=$(systemd_quote "$APP_USERNAME")
APP_PASSWORD=$(systemd_quote "$APP_PASSWORD")
EOF
chmod 600 "$APP_HOME/.env"
printf '%s\n' "$SOURCE_REVISION" > "$APP_HOME/.source-revision"
chmod 600 "$APP_HOME/.source-revision"
cat > "$APP_HOME/credentials.txt" <<EOF
Web UI username: $APP_USERNAME
Web UI password: $APP_PASSWORD
EOF
chmod 600 "$APP_HOME/credentials.txt"
unset APP_PASSWORD OPNSENSE_KEY OPNSENSE_SECRET ARCANE_TOKEN

if ! getent group dhcp-web >/dev/null; then
  groupadd --system dhcp-web
fi
if ! id -u dhcp-web >/dev/null 2>&1; then
  useradd --system --gid dhcp-web --home-dir /nonexistent --shell /usr/sbin/nologin dhcp-web
fi

cat > "/etc/systemd/system/${APP_SERVICE}.service" <<'EOF'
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

msg_info "Enabling ${APP_SERVICE}"
systemctl daemon-reload
systemctl enable --now "$APP_SERVICE"
systemctl is-active --quiet "$APP_SERVICE" || fail "${APP_SERVICE} did not start successfully."
msg_ok "Enabled ${APP_SERVICE}"

msg_info "Cleaning temporary files"
rm -rf "$BUILD_DIR"
trap - EXIT
$STD apt-get purge -y whiptail
$STD apt-get autoremove -y
$STD apt-get clean
rm -rf /var/lib/apt/lists/*
msg_ok "Cleaned temporary files"

motd_ssh
customize
cleanup_lxc

msg_ok "Installation complete"
echo -e "${INFO}${YW}Retrieve the generated web UI credentials with:${CL}"
echo -e "${GATEWAY}${BGN}cat ${APP_HOME}/credentials.txt${CL}"
