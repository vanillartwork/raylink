#!/usr/bin/env bash
# Generate client-facing outputs: Clash/Mihomo YAML, VLESS URI, info file.
#
# Every user's client config is rendered by the same functions from the
# node settings plus that user's UUID. The node-level files (CLASH_FILE,
# VLESS_FILE, VLESS_URI_LIST_FILE, server-info.txt) are the primary user's.

# render_clash_for_uuid UUID OUT
render_clash_for_uuid() {
  local out="$2"
  local UUID="$1"
  TFO_YAML_VALUE="false"
  if is_true "${ENABLE_TFO}"; then
    TFO_YAML_VALUE="true"
  fi

  # IPv6-only nodes need IPv6 enabled in the client core (and AAAA answers in
  # its DNS), otherwise Clash/Mihomo cannot dial the server at all. IPv4 nodes
  # keep IPv6 off as before.
  CLASH_IPV6="false"
  if [ "${PUBLIC_IP_FAMILY:-4}" = 6 ]; then
    CLASH_IPV6="true"
  fi

  # Header, then the selected DNS profile, then the rendered proxies.
  render_template "${RAYLINK_TEMPLATES}/clash/base.yaml.tmpl" CLASH_IPV6 > "${out}"
  write_dns_config >> "${out}"
  # PUBLIC_CLASH_HOST is the unbracketed client host (a PUBLIC_HOST domain, or
  # the raw IP — Clash wants a bare literal, not a bracketed IPv6).
  render_template "${RAYLINK_TEMPLATES}/clash/proxies.yaml.tmpl" \
    NODE_NAME PUBLIC_CLASH_HOST PORT UUID TFO_YAML_VALUE REALITY_SERVER_NAME FLOW CLIENT_FINGERPRINT PUBLIC_KEY SHORT_ID \
    >> "${out}"
  chmod 644 "${out}"
}

# vless_uri_for UUID: print the VLESS share link for a user.
vless_uri_for() {
  # PUBLIC_URI_HOST brackets IPv6 literals; equals PUBLIC_IP for IPv4/hostnames.
  printf 'vless://%s@%s:%s?encryption=none&security=reality&sni=%s&fp=%s&pbk=%s&sid=%s&type=tcp&flow=%s#%s\n' \
    "$1" "${PUBLIC_URI_HOST:-${PUBLIC_IP}}" "${PORT}" "${REALITY_SERVER_NAME}" "${CLIENT_FINGERPRINT}" \
    "${PUBLIC_KEY}" "${SHORT_ID}" "${FLOW}" "$(urlencode "${NODE_NAME}")"
}

# The base64 URI list served to v2rayN / Shadowrocket / Hiddify / curl.
# Trailing newline required by some subscription clients.
_write_uri_list() {
  { printf '%s\n' "$1" | base64_one_line; printf '\n'; } > "$2"
  chmod 644 "$2"
}

# render_user_subscription_files UUID DIR: clash.yaml, vless, vless.txt.
render_user_subscription_files() {
  local dir="$2" uri
  mkdir -p "${dir}"
  render_clash_for_uuid "$1" "${dir}/clash.yaml"
  uri="$(vless_uri_for "$1")"
  _write_uri_list "${uri}" "${dir}/vless"
  cp "${dir}/vless" "${dir}/vless.txt"
  chmod 644 "${dir}/vless.txt"
  chmod 755 "${dir}"
}

# Node-level files of the primary user (UUID).
write_clash_config() {
  render_clash_for_uuid "${UUID}" "${CLASH_FILE}"
}

assemble_vless_uri() {
  VLESS_URI="$(vless_uri_for "${UUID}")"
  printf '%s\n' "${VLESS_URI}" > "${VLESS_FILE}"
  chmod 644 "${VLESS_FILE}"
}

write_uri_list_sub() {
  _write_uri_list "${VLESS_URI}" "${VLESS_URI_LIST_FILE}"
}

# What the last install / health check detected, so `raylink user` and the
# traffic timer can render links and the Xray config without re-detecting.
RUNTIME_ENV_KEYS="PUBLIC_IP PUBLIC_IP_FAMILY PUBLIC_CLASH_HOST PUBLIC_URI_HOST PUBLIC_URL_HOST DNS_EFFECTIVE_PROFILE DNS_DETECTED_COUNTRY LISTEN_ADDRESS SUB_SCHEME"

save_runtime_env() {
  local -a kv=()
  local k
  for k in ${RUNTIME_ENV_KEYS}; do
    kv+=("${k}" "${!k:-}")
  done
  write_kv_env_file "${RUNTIME_ENV_FILE}" "${kv[@]}"
}

load_runtime_env() {
  [ -f "${RUNTIME_ENV_FILE}" ] || return 0
  local k
  for k in ${RUNTIME_ENV_KEYS}; do
    printf -v "${k}" '%s' "$(load_kv_file_var "${RUNTIME_ENV_FILE}" "${k}")"
  done
}

# Re-render the primary user's node-level outputs (after `raylink user`
# changes): client files, subscription URLs in subscription.env, info file.
refresh_primary_outputs() {
  write_clash_config
  assemble_vless_uri
  write_uri_list_sub
  SUBSCRIPTION_URL_UNIVERSAL=""
  SUBSCRIPTION_URL_CLASH=""
  SUBSCRIPTION_URL_VLESS=""
  if is_true "${ENABLE_SUBSCRIPTION}" && [ -f "${SUB_ENV_FILE}" ]; then
    _compute_subscription_urls
    _write_subscription_env "${SUB_TLS_IDENTIFIER:-}"
  fi
  "${INFO_WRITER:-write_info_file}"
}

write_info_file() {
  cat > "${INFO_FILE}" <<INFO_EOF
Server information:
Node role: ${NODE_ROLE:-Exit}
Server type: Xray VLESS Reality
Server IP: ${PUBLIC_IP}
Port: ${PORT}
Node name: ${NODE_NAME}
Listen address: ${LISTEN_ADDRESS}
Service user: ${XRAY_SERVICE_USER}:${XRAY_SERVICE_GROUP}

DNS profile:
Requested: ${DNS_PROFILE}
Selected: ${DNS_EFFECTIVE_PROFILE}
Server country: ${DNS_DETECTED_COUNTRY}
Auto domestic countries: ${AUTO_DNS_DOMESTIC_COUNTRIES}
Mixed logic: foreign DNS by default; domestic DNS via nameserver-policy for geosite:cn/private

VLESS Reality client:
UUID: ${UUID}
Flow: ${FLOW}
Network: tcp
TCP Fast Open: ${ENABLE_TFO}
Security: reality
SNI / ServerName: ${REALITY_SERVER_NAME}
Fingerprint: ${CLIENT_FINGERPRINT}
Public key: ${PUBLIC_KEY}
Short ID: ${SHORT_ID}
Reality dest: ${REALITY_DEST}
Reality target check: ${CHECK_REALITY_TARGET}
Reality self-test: ${REALITY_SELF_TEST}
Reality auto fallback: ${REALITY_AUTO_FALLBACK}
Reality check log: ${REALITY_CHECK_LOG}

VLESS link (direct import / troubleshooting):
${VLESS_URI}

Users:
The links in this file belong to the primary user. Add people with their own
link, traffic counter and quota: sudo raylink user add NAME [--quota 100G]
(list: sudo raylink user list; help: sudo raylink user help)

Files:
${INFO_FILE}
${CLASH_FILE}
${VLESS_FILE}
${VLESS_URI_LIST_FILE}
${XRAY_CONFIG}
${REALITY_ENV_FILE}
INFO_EOF

  if is_true "${ENABLE_SUBSCRIPTION}"; then
    cat >> "${INFO_FILE}" <<INFO_SUB_EOF

Subscription URLs:
  Universal Subscription URL:
    ${SUBSCRIPTION_URL_UNIVERSAL}
  Clash Subscription URL:
    ${SUBSCRIPTION_URL_CLASH}

Subscription details:
  Port:        ${SUB_PORT}
  Token:       ${SUB_TOKEN}
  Nginx site:  ${NGINX_SITE}
  Rate limit:  ${SUB_RATE_LIMIT}, burst ${SUB_RATE_BURST}
INFO_SUB_EOF
    if [ "${SUB_SCHEME:-http}" = https ]; then
      cat >> "${INFO_FILE}" <<INFO_TLS_EOF
  HTTPS:       Let's Encrypt certificate for ${SUB_TLS_IDENTIFIER:-<pending>}
  Cert files:  ${SUB_TLS_DIR}
  Renewal:     ${CERT_RENEW_TIMER_NAME} (keep inbound TCP 80 open)

Security note:
  The subscription is served over HTTPS, but anyone holding the URL can still
  read your full client config. Share it only with people you trust.
INFO_TLS_EOF
    else
      cat >> "${INFO_FILE}" <<INFO_HTTP_EOF

Security warning:
  This subscription is plain HTTP. Use it only on trusted networks.
  Do not share the URL publicly — it contains your full client config.
  For HTTPS without a domain: open inbound TCP 80, then run
  sudo env SUB_TLS=acme raylink ${RAYLINK_COMMAND:-exit}
INFO_HTTP_EOF
    fi
  else
    cat >> "${INFO_FILE}" <<INFO_SUB_EOF

Subscription:
  Enabled: false
  To re-enable: sudo raylink ${RAYLINK_COMMAND:-exit} (with ENABLE_SUBSCRIPTION=true)
INFO_SUB_EOF
  fi

  chmod 600 "${INFO_FILE}" "${REALITY_ENV_FILE}"
  chown root:"${XRAY_SERVICE_GROUP}" "${XRAY_CONFIG}" 2>/dev/null || true
  chmod 640 "${XRAY_CONFIG}"
  chmod 644 "${CLASH_FILE}" "${VLESS_FILE}" "${VLESS_URI_LIST_FILE}"
}

# Install / health check: regenerate everything client-facing after the
# public IP and Reality target were (re)detected.
sync_client_outputs() {
  write_clash_config
  assemble_vless_uri
  write_uri_list_sub

  SUBSCRIPTION_URL_UNIVERSAL=""
  SUBSCRIPTION_URL_CLASH=""
  SUBSCRIPTION_URL_VLESS=""
  disable_subscription_site_if_disabled
  configure_subscription
  save_runtime_env
  # Every user's subscription files (the primary's included), orphan
  # cleanup and the nginx traffic map.
  users_render_outputs
  "${INFO_WRITER:-write_info_file}"
}
