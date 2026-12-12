#!/usr/bin/env bash
# Xray-core installation, updates, service identity, systemd unit, and config.

# Download an Xray release into DEST and print the path of the extracted
# binary. Release: XRAY_VERSION (e.g. v26.1.18) or the latest one.
# Escape hatches: XRAY_DOWNLOAD_URL (direct zip, skips the GitHub API) and
# XRAY_URL_PREFIX / GITHUB_URL_PREFIX (proxy for the API and asset URLs).
# All messages go to stderr; stdout carries only the binary path.
_download_xray_release() {
  local dest="$1"
  local arch xray_arch download_url found_bin
  local xray_repo xray_api_url xray_url_prefix api_url
  arch="$(uname -m)"
  case "${arch}" in
    x86_64|amd64)  xray_arch="64" ;;
    aarch64|arm64) xray_arch="arm64-v8a" ;;
    armv7l|armv7)  xray_arch="arm32-v7a" ;;
    *)
      echo "Unsupported architecture: ${arch}" >&2
      return 1
      ;;
  esac

  xray_repo="${XRAY_REPO:-XTLS/Xray-core}"
  if [ -n "${XRAY_VERSION:-}" ]; then
    xray_api_url="${XRAY_API_URL:-https://api.github.com/repos/${xray_repo}/releases/tags/${XRAY_VERSION}}"
  else
    xray_api_url="${XRAY_API_URL:-https://api.github.com/repos/${xray_repo}/releases/latest}"
  fi
  xray_url_prefix="${XRAY_URL_PREFIX:-${GITHUB_URL_PREFIX:-}}"

  if [ -n "${XRAY_DOWNLOAD_URL:-}" ]; then
    download_url="${XRAY_DOWNLOAD_URL}"
  else
    # Fetch release metadata to a file (easier to inspect than a shell variable
    # when GitHub returns an HTML error page or a rate-limit response).
    api_url="$(apply_url_prefix "${xray_url_prefix}" "${xray_api_url}")"
    if ! fetch_file "${api_url}" "${dest}/release.json" >&2; then
      echo "Failed to fetch Xray release metadata from: ${api_url}" >&2
      echo "GitHub may be slow, blocked, or rate-limiting (or XRAY_VERSION does not exist). Retry with one of:" >&2
      echo "  XRAY_DOWNLOAD_URL=https://.../Xray-linux-${xray_arch}.zip   (skip the GitHub API)" >&2
      echo "  GITHUB_URL_PREFIX=https://your-proxy/                        (proxy GitHub)" >&2
      return 1
    fi
    if command -v jq >/dev/null 2>&1; then
      download_url="$(jq -r ".assets[] | select(.name | test(\"Xray-linux-${xray_arch}\\\\.zip\")) | .browser_download_url" "${dest}/release.json" | head -n 1)"
      [ "${download_url}" = "null" ] && download_url=""
    else
      download_url="$(grep -oE "https://[^\"]+Xray-linux-${xray_arch}\.zip" "${dest}/release.json" | head -n 1)"
    fi

    if [ -z "${download_url}" ]; then
      echo "Failed to find an Xray download URL for linux-${xray_arch} in the release metadata." >&2
      echo "Set XRAY_DOWNLOAD_URL to a direct Xray-linux-${xray_arch}.zip URL to bypass the API." >&2
      return 1
    fi
    download_url="$(apply_url_prefix "${xray_url_prefix}" "${download_url}")"
  fi

  if ! fetch_file "${download_url}" "${dest}/xray.zip" >&2; then
    echo "Failed to download Xray from: ${download_url}" >&2
    echo "Retry with XRAY_DOWNLOAD_URL=<direct zip url> or GITHUB_URL_PREFIX=<proxy prefix>." >&2
    return 1
  fi

  # Integrity check: a proxy/error page saved as xray.zip would fail here.
  if ! unzip -t "${dest}/xray.zip" >/dev/null 2>&1; then
    echo "Downloaded Xray archive failed its integrity check (corrupt, or not a zip): ${download_url}" >&2
    echo "This often means a proxy or error page was downloaded instead of the zip." >&2
    echo "Try a different XRAY_DOWNLOAD_URL or GITHUB_URL_PREFIX." >&2
    return 1
  fi
  unzip -o "${dest}/xray.zip" -d "${dest}/xray" >/dev/null

  found_bin="$(find "${dest}/xray" -maxdepth 2 -type f -name xray | head -n 1)"
  if [ -z "${found_bin}" ]; then
    echo "Failed to find xray binary after extraction." >&2
    return 1
  fi
  chmod 755 "${found_bin}"
  printf '%s\n' "${found_bin}"
}

# Install the geo data files shipped next to a downloaded binary.
_install_xray_geodata() {
  local src_dir
  src_dir="$(dirname "$1")"
  mkdir -p "${XRAY_SHARE_DIR}"
  if [ -f "${src_dir}/geoip.dat" ]; then
    install -m 644 "${src_dir}/geoip.dat" "${XRAY_SHARE_DIR}/geoip.dat"
  fi
  if [ -f "${src_dir}/geosite.dat" ]; then
    install -m 644 "${src_dir}/geosite.dat" "${XRAY_SHARE_DIR}/geosite.dat"
  fi
}

# Print the version number of an Xray binary (e.g. 26.1.18), or nothing.
xray_binary_version() {
  "${1:-${XRAY_BIN}}" version 2>/dev/null | awk 'NR==1 {print $2}' || true
}

install_xray() {
  if [ -x "${XRAY_BIN}" ]; then
    "${XRAY_BIN}" version || true
    return 0
  fi

  echo "Installing Xray-core from GitHub (${XRAY_VERSION:-latest release})..."
  local tmp_dir found_bin
  tmp_dir="$(mktemp -d)"
  if ! found_bin="$(_download_xray_release "${tmp_dir}")"; then
    rm -rf "${tmp_dir}"
    exit 1
  fi
  install -m 755 "${found_bin}" "${XRAY_BIN}"
  _install_xray_geodata "${found_bin}"
  rm -rf "${tmp_dir}"

  "${XRAY_BIN}" version || true
}

# Installed RayLink nodes that run the shared Xray binary, one per line as
# "SERVICE|CONFIG". Reads each role's saved settings, falling back to the
# role defaults (the same locations detect_installed_role looks at).
_raylink_xray_targets() {
  local role env_file marker svc cfg
  for role in exit relay; do
    env_file="/etc/raylink-${role}-healthcheck.env"
    if [ "${role}" = exit ]; then
      marker=/opt/cloud-xray-exit/reality.env
      svc=xray.service
      cfg=/usr/local/etc/xray/config.json
    else
      marker=/opt/cloud-xray-relay/reality.env
      svc=raylink-relay.service
      cfg=/usr/local/etc/raylink/relay-xray/config.json
    fi
    [ -f "${env_file}" ] || [ -f "${marker}" ] || continue
    if [ -f "${env_file}" ]; then
      svc="$(load_kv_file_var "${env_file}" XRAY_SERVICE)" || true
      cfg="$(load_kv_file_var "${env_file}" XRAY_CONFIG)" || true
    fi
    [ -n "${svc}" ] && [ -n "${cfg}" ] && printf '%s|%s\n' "${svc}" "${cfg}"
  done
  return 0
}

# `raylink update-xray`: replace the Xray binary with the latest release (or
# XRAY_VERSION), but only after the new binary accepts every installed
# config. Running services are restarted; if any fails to come back, the
# previous binary is restored automatically.
update_xray() {
  require_root
  : "${XRAY_BIN:=/usr/local/bin/xray}"
  : "${XRAY_SHARE_DIR:=/usr/local/share/xray}"

  if [ ! -x "${XRAY_BIN}" ]; then
    echo "Error: Xray is not installed at ${XRAY_BIN}. Install a node first, e.g.: sudo raylink exit" >&2
    exit 1
  fi

  local old_ver new_ver tmp_dir new_bin line svc cfg failed=""
  local -a targets=() restart=()
  old_ver="$(xray_binary_version "${XRAY_BIN}")"
  echo "Current Xray: ${old_ver:-unknown}"
  echo "Downloading Xray (${XRAY_VERSION:-latest release})..."

  tmp_dir="$(mktemp -d)"
  if ! new_bin="$(_download_xray_release "${tmp_dir}")"; then
    rm -rf "${tmp_dir}"
    exit 1
  fi
  new_ver="$(xray_binary_version "${new_bin}")"
  if [ -z "${new_ver}" ]; then
    rm -rf "${tmp_dir}"
    echo "Error: the downloaded Xray binary does not run on this system." >&2
    exit 1
  fi

  if [ "${new_ver}" = "${old_ver}" ] && ! is_true "${XRAY_FORCE_UPDATE:-false}"; then
    rm -rf "${tmp_dir}"
    echo "Xray ${old_ver} is already the requested version; nothing to do."
    echo "(Set XRAY_FORCE_UPDATE=true to reinstall it anyway.)"
    return 0
  fi

  while IFS= read -r line; do
    [ -n "${line}" ] && targets+=("${line}")
  done < <(_raylink_xray_targets)

  # Nothing changes unless the new binary accepts every installed config.
  for line in "${targets[@]}"; do
    cfg="${line#*|}"
    [ -f "${cfg}" ] || continue
    if ! "${new_bin}" run -test -config "${cfg}" >/dev/null 2>&1; then
      echo "Error: Xray ${new_ver} rejects ${cfg}; keeping ${old_ver}." >&2
      "${new_bin}" run -test -config "${cfg}" >&2 || true
      rm -rf "${tmp_dir}"
      exit 1
    fi
    echo "Config check passed with Xray ${new_ver}: ${cfg}"
  done

  for line in "${targets[@]}"; do
    svc="${line%%|*}"
    if systemctl is-active --quiet "${svc}"; then
      restart+=("${svc}")
    fi
  done

  # Swap by rename: a running executable cannot be overwritten in place.
  cp -p "${XRAY_BIN}" "${XRAY_BIN}.previous"
  install -m 755 "${new_bin}" "${XRAY_BIN}.new"
  mv -f "${XRAY_BIN}.new" "${XRAY_BIN}"
  _install_xray_geodata "${new_bin}"
  rm -rf "${tmp_dir}"

  for svc in "${restart[@]}"; do
    systemctl restart "${svc}" || true
  done
  [ "${#restart[@]}" -gt 0 ] && sleep 2
  for svc in "${restart[@]}"; do
    systemctl is-active --quiet "${svc}" || failed="${failed} ${svc}"
  done

  if [ -n "${failed}" ]; then
    echo "Error: service(s) failed to start with Xray ${new_ver}:${failed}" >&2
    echo "Rolling back to Xray ${old_ver}..." >&2
    cp -p "${XRAY_BIN}.previous" "${XRAY_BIN}.new"
    mv -f "${XRAY_BIN}.new" "${XRAY_BIN}"
    for svc in "${restart[@]}"; do
      systemctl restart "${svc}" || true
    done
    for svc in ${failed}; do
      journalctl -u "${svc}" -n 30 --no-pager >&2 || true
    done
    exit 1
  fi

  echo "Xray updated: ${old_ver:-unknown} -> ${new_ver}"
  if [ "${#restart[@]}" -gt 0 ]; then
    echo "Restarted: ${restart[*]}"
  fi
  echo "Previous binary kept at ${XRAY_BIN}.previous"
}

ensure_xray_service_identity() {
  if ! getent group "${XRAY_SERVICE_GROUP}" >/dev/null 2>&1; then
    groupadd --system "${XRAY_SERVICE_GROUP}"
  fi

  if ! getent passwd "${XRAY_SERVICE_USER}" >/dev/null 2>&1; then
    useradd --system \
      --no-create-home \
      --shell /usr/sbin/nologin \
      --gid "${XRAY_SERVICE_GROUP}" \
      "${XRAY_SERVICE_USER}"
  else
    local actual_gid expected_gid
    actual_gid="$(id -g "${XRAY_SERVICE_USER}" 2>/dev/null || echo "")"
    expected_gid="$(getent group "${XRAY_SERVICE_GROUP}" | cut -d: -f3)"

    if [ -n "${actual_gid}" ] && [ -n "${expected_gid}" ] && [ "${actual_gid}" != "${expected_gid}" ]; then
      echo "Warning: user ${XRAY_SERVICE_USER} exists but primary gid (${actual_gid}) != ${XRAY_SERVICE_GROUP} gid (${expected_gid})."
      echo "The xray config file may not be readable with chmod 640."
      echo "Consider fixing the user/group manually, or set XRAY_SERVICE_USER / XRAY_SERVICE_GROUP explicitly."
    fi
  fi
}

write_xray_service() {
  render_template "${RAYLINK_TEMPLATES}/systemd/xray.service.tmpl" \
    XRAY_SERVICE_DESC XRAY_SERVICE_USER XRAY_SERVICE_GROUP XRAY_BIN XRAY_CONFIG \
    > "/etc/systemd/system/${XRAY_SERVICE}"
}

# Build the optional top-level "metrics" block (default off; localhost only).
# Sets METRICS_BLOCK to either "" or a JSON snippet ending in ",\n" so it can be
# spliced into the config just before "inbounds".
build_metrics_block() {
  METRICS_BLOCK=""
  if is_true "${ENABLE_XRAY_METRICS:-false}"; then
    printf -v METRICS_BLOCK '  "metrics": {\n    "tag": "metrics",\n    "listen": "%s"\n  },\n' \
      "${METRICS_LISTEN:-127.0.0.1:11111}"
  fi
}

# Top-level stats/api/policy blocks for per-user traffic accounting (on by
# default; the API listens on localhost only). Sets XRAY_STATS_BLOCK to "" or
# a JSON snippet ending in ",\n", spliced in just before "inbounds".
build_stats_block() {
  XRAY_STATS_BLOCK=""
  if is_true "${ENABLE_TRAFFIC_STATS:-true}"; then
    printf -v XRAY_STATS_BLOCK '%s\n' \
      '  "stats": {},' \
      '  "api": {' \
      '    "tag": "api",' \
      "    \"listen\": \"${XRAY_API_LISTEN:-127.0.0.1:10085}\"," \
      '    "services": ["StatsService", "HandlerService"]' \
      '  },' \
      '  "policy": {' \
      '    "levels": {' \
      '      "0": {' \
      '        "statsUserUplink": true,' \
      '        "statsUserDownlink": true' \
      '      }' \
      '    }' \
      '  },'
  fi
}

# The inbound "clients" array: every active user from the user store, the
# primary user first. Emails ("<name>@raylink") label each user in Xray's
# traffic stats and identify them for live add / remove through the API.
# Without a store (only before the first install step), the single client
# is UUID.
build_clients_json() {
  local entries="" name uuid status rows=""
  if declare -F users_table >/dev/null && [ -s "${USERS_FILE:-}" ]; then
    rows="$(users_table)"
  fi
  if [ -z "${rows}" ]; then
    XRAY_CLIENTS_JSON="$(_client_json "${UUID}" "${PRIMARY_USER_NAME:-main}")"
    return 0
  fi
  while IFS=$'\t' read -r name uuid _ status _; do
    [ "${status}" = active ] || continue
    [ -z "${entries}" ] || entries+=$',\n'
    entries+="$(_client_json "${uuid}" "${name}")"
  done <<< "${rows}"
  XRAY_CLIENTS_JSON="${entries}"
}

_client_json() {
  printf '          {\n            "id": "%s",\n            "flow": "%s",\n            "email": "%s@raylink"\n          }' \
    "$1" "${FLOW}" "$2"
}

# Render the exit Xray config to a path (default: the live config). Used both by
# write_xray_config and by the doctor drift check (rendering to a temp file).
render_exit_xray_config() {
  local out="${1:-${XRAY_CONFIG}}"
  TFO_JSON_VALUE="false"
  if is_true "${ENABLE_TFO}"; then
    TFO_JSON_VALUE="true"
  fi
  build_metrics_block
  build_stats_block
  build_clients_json
  render_template "${RAYLINK_TEMPLATES}/xray/server.json.tmpl" \
    METRICS_BLOCK XRAY_STATS_BLOCK XRAY_CLIENTS_JSON LISTEN_ADDRESS PORT UUID FLOW TFO_JSON_VALUE REALITY_DEST REALITY_SERVER_NAME PRIVATE_KEY SHORT_ID \
    > "${out}"
}

write_xray_config() {
  mkdir -p "${XRAY_CONFIG_DIR}"
  render_exit_xray_config "${XRAY_CONFIG}"
  chown root:"${XRAY_SERVICE_GROUP}" "${XRAY_CONFIG}" 2>/dev/null || true
  chmod 640 "${XRAY_CONFIG}"
}

# Relay config: VLESS Reality inbound (relay-facing client params) plus a
# VLESS Reality outbound to the upstream exit, with routing that sends all
# inbound traffic to the upstream. Inbound params reuse the standard variable
# names (UUID, PRIVATE_KEY, ...); upstream params use UPSTREAM_* variables.
render_relay_xray_config() {
  local out="${1:-${XRAY_CONFIG}}"
  TFO_JSON_VALUE="false"
  if is_true "${ENABLE_TFO}"; then
    TFO_JSON_VALUE="true"
  fi
  build_metrics_block
  build_stats_block
  build_clients_json
  render_template "${RAYLINK_TEMPLATES}/xray/relay-server.json.tmpl" \
    METRICS_BLOCK XRAY_STATS_BLOCK XRAY_CLIENTS_JSON LISTEN_ADDRESS PORT UUID FLOW TFO_JSON_VALUE REALITY_DEST REALITY_SERVER_NAME PRIVATE_KEY SHORT_ID \
    UPSTREAM_ADDRESS UPSTREAM_PORT UPSTREAM_UUID UPSTREAM_FLOW UPSTREAM_SERVER_NAME \
    UPSTREAM_FINGERPRINT UPSTREAM_PUBLIC_KEY UPSTREAM_SHORT_ID \
    > "${out}"
}

write_relay_xray_config() {
  mkdir -p "${XRAY_CONFIG_DIR}"
  render_relay_xray_config "${XRAY_CONFIG}"
  chown root:"${XRAY_SERVICE_GROUP}" "${XRAY_CONFIG}" 2>/dev/null || true
  chmod 640 "${XRAY_CONFIG}"
}
