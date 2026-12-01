#!/usr/bin/env bash

_CS_DEFAULT_URL="${_CS_DEFAULT_URL:-https://raw.githubusercontent.com/OsirisTheSlayer/opnsense-automation/master}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")

APP="OPNsense Automation"
REPO_SLUG="${REPO_SLUG:-OsirisTheSlayer/opnsense-automation}"
SCRIPT_SLUG="${SCRIPT_SLUG:-opnsense-automation}"
NSAPP="${NSAPP:-opnsense-automation}"
SOURCE_REVISION="2c53d775d1773b4c9db0ebbd1a493714ca64daf9"

var_tags="${var_tags:-network}"
var_disk="${var_disk:-12}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_arm64="${var_arm64:-no}"
var_unprivileged="${var_unprivileged:-1}"
var_install="${var_install:-opnsense-automation-install}"
var_appversion="$SOURCE_REVISION"

header_info "$APP"
variables
color
catch_errors

update_script() {
  header_info "$APP"
  check_container_storage
  check_container_resources
  if [[ ! -d /opt/opnsense-automation ]]; then
    msg_error "No ${APP} installation found!"
    exit 1
  fi
  if [[ ! -x /usr/local/bin/dhcp-web ]]; then
    msg_error "The ${APP} binary is missing."
    exit 1
  fi
  if [[ ! "$SOURCE_REVISION" =~ ^[0-9a-f]{40}$ ]]; then
    msg_error "The configured source revision is invalid."
    exit 1
  fi
  if [[ -f /opt/opnsense-automation/.source-revision ]] &&
    [[ "$(< /opt/opnsense-automation/.source-revision)" == "$SOURCE_REVISION" ]]; then
    msg_ok "${APP} is already at the configured source revision."
    exit 0
  fi

  local build_dir
  build_dir="$(mktemp -d)"
  trap 'rm -rf "$build_dir"' EXIT

  msg_info "Preparing Rust build environment"
  ensure_dependencies build-essential ca-certificates cmake curl git
  export PATH="/root/.cargo/bin:$PATH"
  if [[ ! -x /root/.cargo/bin/rustup ]]; then
    curl -fsSL --retry 3 --connect-timeout 10 \
      https://static.rust-lang.org/rustup/dist/x86_64-unknown-linux-gnu/rustup-init \
      -o "$build_dir/rustup-init"
    if ! printf '%s  %s\n' \
      "b1c8cb14e30889e7e2999e6b69e62d9e9b9ffc0f4df8180564d306d9680e6c55" \
      "$build_dir/rustup-init" | sha256sum --check --status; then
      msg_error "Rustup installer checksum mismatch; refusing to execute."
      exit 1
    fi
    "$build_dir/rustup-init" -y --profile minimal
  fi
  if ! /root/.cargo/bin/cargo --version >/dev/null 2>&1; then
    /root/.cargo/bin/rustup toolchain install stable
    /root/.cargo/bin/rustup default stable
  fi
  /root/.cargo/bin/cargo --version >/dev/null \
    || { msg_error "Could not install Rust."; exit 1; }
  msg_ok "Rust build environment ready"

  msg_info "Building ${APP}"
  git clone --no-checkout --single-branch --branch master \
    https://github.com/OsirisTheSlayer/opnsense-automation.git "$build_dir/source"
  git -C "$build_dir/source" checkout --detach "$SOURCE_REVISION"
  if [[ "$(git -C "$build_dir/source" rev-parse HEAD)" != "$SOURCE_REVISION" ]]; then
    msg_error "The checked-out source does not match the configured revision."
    exit 1
  fi
  (cd "$build_dir/source" && cargo build --locked --release --jobs 2)
  install -o root -g root -m 0755 "$build_dir/source/target/release/dhcp-web" "$build_dir/dhcp-web"
  cp -p /usr/local/bin/dhcp-web "$build_dir/dhcp-web.previous"
  msg_ok "Built ${APP}"

  msg_info "Restarting ${APP}"
  systemctl stop dhcp-web
  install -o root -g root -m 0755 "$build_dir/dhcp-web" /usr/local/bin/.dhcp-web.new
  mv -f /usr/local/bin/.dhcp-web.new /usr/local/bin/dhcp-web
  if ! systemctl start dhcp-web || ! systemctl is-active --quiet dhcp-web; then
    msg_error "The updated service did not start; restoring the previous binary."
    install -o root -g root -m 0755 "$build_dir/dhcp-web.previous" /usr/local/bin/.dhcp-web.restore
    mv -f /usr/local/bin/.dhcp-web.restore /usr/local/bin/dhcp-web
    if systemctl start dhcp-web && systemctl is-active --quiet dhcp-web; then
      msg_error "The previous binary was restored, but the update failed."
    else
      msg_error "The previous binary was restored, but the service could not be restarted."
    fi
    exit 1
  fi
  printf '%s\n' "$SOURCE_REVISION" > /opt/opnsense-automation/.source-revision
  msg_ok "Updated ${APP}"
  msg_ok "Updated successfully!"
  exit 0
}

start
build_container
description

msg_ok "Completed successfully!"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW}Access it using the following URL:${CL}"
echo -e "${GATEWAY}${BGN}http://${IP}:3000${CL}"
echo -e "${INFO}${YW}Retrieve credentials with:${CL}"
echo -e "${GATEWAY}${BGN}pct exec ${CTID} -- cat /opt/opnsense-automation/credentials.txt${CL}"
