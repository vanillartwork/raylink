#!/usr/bin/env bash
# HTTP subscription hosting through nginx.

validate_subscription_token() {
  local token="${1:-}"
  printf '%s' "${token}" | grep -Eq '^[A-Za-z0-9_-]{24,128}$'
}

disable_subscription_site_if_disabled() {
  if is_true "${ENABLE_SUBSCRIPTION}"; then
    return 0
  fi

  disable_cert_renew_timer

  if [ -L "${NGINX_SITE_LINK}" ] || [ -f "${NGINX_SITE_LINK}" ]; then
    echo "Disabling previous subscription nginx site because ENABLE_SUBSCRIPTION=false (nginx may keep running for other sites)..."
    rm -f "${NGINX_SITE_LINK}"
    if command -v nginx >/dev/null 2>&1; then
      nginx -t && systemctl reload nginx || true
    fi
  fi
}

configure_subscription() {
  SUBSCRIPTION_URL_UNIVERSAL=""
  SUBSCRIPTION_URL_CLASH=""
  SUBSCRIPTION_URL_VLESS=""

  if ! is_true "${ENABLE_SUBSCRIPTION}"; then
    return 0
  fi

  local old_token old_sub_port old_sub_tls old_tls_ident old_dir
  old_token=""
  old_sub_port=""
  old_sub_tls=""
  old_tls_ident=""
  if [ -f "${SUB_ENV_FILE}" ]; then
    old_token="$(load_kv_file_var "${SUB_ENV_FILE}" SUB_TOKEN || true)"
    old_sub_port="$(load_kv_file_var "${SUB_ENV_FILE}" SUB_PORT || true)"
    old_sub_tls="$(load_kv_file_var "${SUB_ENV_FILE}" SUB_TLS || true)"
    old_tls_ident="$(load_kv_file_var "${SUB_ENV_FILE}" SUB_TLS_IDENTIFIER || true)"
  fi

  if [ -z "${SUB_TOKEN}" ] && ! is_true "${RESET_SUB_TOKEN}"; then
    [ -n "${old_token}" ] && SUB_TOKEN="${old_token}"
    # Keep the saved port unless this run sets SUB_PORT explicitly.
    [ -z "${SUB_PORT_WAS_SET:-}" ] && [ -n "${old_sub_port}" ] && SUB_PORT="${old_sub_port}"
  fi
  # Likewise keep the saved HTTPS mode, so a plain rerun does not silently
  # switch shared https:// links back to http://.
  if [ -z "${SUB_TLS_WAS_SET:-}" ] && [ -n "${old_sub_tls}" ]; then
    SUB_TLS="${old_sub_tls}"
  fi

  validate_port_number SUB_PORT "${SUB_PORT}"
  if [ "${SUB_PORT}" = "${PORT}" ]; then
    echo "SUB_PORT must be different from PORT. Current value: ${SUB_PORT}"
    exit 1
  fi

  if ! command -v nginx >/dev/null 2>&1; then
    echo "Error: nginx is not installed. Try rerunning the script, or install nginx manually."
    exit 1
  fi

  SUB_TOKEN="${SUB_TOKEN:-$(openssl rand -hex 24)}"
  if ! validate_subscription_token "${SUB_TOKEN}"; then
    echo "Invalid SUB_TOKEN. Use 24-128 characters: A-Z, a-z, 0-9, underscore, hyphen."
    exit 1
  fi

  # The timer-driven health check never switches modes: an unresolved "auto"
  # (e.g. a node installed before HTTPS existed) stays on plain HTTP there,
  # so links already shared do not change behind the user's back.
  if [ "${RAYLINK_MODE:-install}" = health ] && [ "$(sub_tls_mode)" = auto ]; then
    SUB_TLS="off"
  fi

  # HTTPS (default auto): sets SUB_SCHEME and the nginx TLS / ACME fragments.
  prepare_subscription_tls
  _compute_subscription_urls

  # Remove the old token directory when the token changes.
  if [ -n "${old_token}" ] && [ "${old_token}" != "${SUB_TOKEN}" ]; then
    if validate_subscription_token "${old_token}"; then
      old_dir="${SUB_ROOT}/sub/${old_token}"
      rm -rf "${old_dir}"
    else
      echo "Warning: old SUB_TOKEN has invalid format; skip old token directory cleanup."
    fi
  fi

  mkdir -p "${SUB_DIR}"

  # Mihomo/Clash subscription file.
  cp "${CLASH_FILE}" "${SUB_DIR}/clash.yaml"
  chmod 644 "${SUB_DIR}/clash.yaml"

  # Universal URI-list endpoint.
  cp "${VLESS_URI_LIST_FILE}" "${SUB_DIR}/vless"
  chmod 644 "${SUB_DIR}/vless"

  # Plain-text compatible alias.
  cp "${VLESS_URI_LIST_FILE}" "${SUB_DIR}/vless.txt"
  chmod 644 "${SUB_DIR}/vless.txt"

  chmod 755 "${SUB_ROOT}" "${SUB_ROOT}/sub" "${SUB_DIR}"

  # Save token/port now so a failed certificate step below does not lose them;
  # rewritten with the final certificate state at the end.
  _write_subscription_env "${old_tls_ident}"

  # Users: keep the primary row on this token, and write the per-user
  # traffic map the site includes (it must exist before nginx -t).
  users_sync_primary
  write_users_userinfo_map

  _apply_subscription_site

  # nginx now answers the port-80 challenge, so the certificate can be issued.
  if sub_tls_enabled; then
    if ensure_subscription_certificate; then
      # Record the resolved mode so later runs keep HTTPS.
      SUB_TLS="acme"
      install_cert_renew_timer
    elif [ "${RAYLINK_MODE:-install}" = health ]; then
      echo "Warning: subscription certificate could not be issued or renewed; keeping the current one." >&2
      SUB_TLS_IDENTIFIER="$(load_kv_file_var "${SUB_ENV_FILE}" SUB_TLS_IDENTIFIER 2>/dev/null || true)"
    elif [ "$(sub_tls_mode)" = auto ]; then
      echo "Warning: could not get an HTTPS certificate; serving the subscription over plain HTTP instead." >&2
      echo "To switch to HTTPS later: open inbound TCP 80, then run" >&2
      echo "  sudo env SUB_TLS=acme raylink ${RAYLINK_COMMAND:-exit}" >&2
      # Remembered as off, so later plain reruns keep the same http:// links.
      SUB_TLS="off"
      prepare_subscription_tls
      _compute_subscription_urls
      _apply_subscription_site
      disable_cert_renew_timer
    else
      echo "Error: HTTPS subscription is not usable until the certificate is issued." >&2
      echo "Fix the port-80 issue above and rerun: sudo raylink ${RAYLINK_COMMAND:-exit}" >&2
      echo "Or rerun with SUB_TLS=off to go back to plain HTTP." >&2
      exit 1
    fi
  else
    disable_cert_renew_timer
  fi

  _write_subscription_env "${SUB_TLS_IDENTIFIER:-}"

  # Extra users' links follow the freshly generated primary outputs.
  write_user_subscriptions
}

_compute_subscription_urls() {
  # PUBLIC_URL_HOST brackets IPv6 literals; equals PUBLIC_IP for IPv4/hostnames.
  local url_host="${PUBLIC_URL_HOST:-${PUBLIC_IP}}"
  local base_url="${SUB_SCHEME}://${url_host}:${SUB_PORT}/sub/${SUB_TOKEN}"
  SUB_DIR="${SUB_ROOT}/sub/${SUB_TOKEN}"
  SUBSCRIPTION_URL_UNIVERSAL="${base_url}"
  SUBSCRIPTION_URL_CLASH="${base_url}/clash.yaml"
  # Legacy alias kept in subscription.env.
  SUBSCRIPTION_URL_VLESS="${base_url}/vless"
}

# Render the nginx site for the current SUB_SCHEME and reload nginx if needed.
_apply_subscription_site() {
  local tmp_nginx_site nginx_site_changed nginx_link_changed listen_ssl=""
  tmp_nginx_site="$(mktemp /tmp/raylink-nginx-site.XXXXXX)"
  nginx_site_changed=false
  nginx_link_changed=false

  # Family-aware listen directive: IPv4 keeps "listen PORT;"; IPv6 uses [::].
  if [ "${SUB_SCHEME}" = https ]; then
    listen_ssl=" ssl"
  fi
  if [ "${PUBLIC_IP_FAMILY:-4}" = 6 ]; then
    NGINX_LISTEN_DIRECTIVE="listen [::]:${SUB_PORT}${listen_ssl};"
  else
    NGINX_LISTEN_DIRECTIVE="listen ${SUB_PORT}${listen_ssl};"
  fi

  set_subscription_profile_name
  render_template "${RAYLINK_TEMPLATES}/nginx/subscription.conf.tmpl" \
    SUB_LIMIT_ZONE SUB_RATE_LIMIT SUB_USERINFO_FILE NGINX_ACME_BLOCK NGINX_LISTEN_DIRECTIVE NGINX_TLS_BLOCK \
    SUB_ROOT SUB_RATE_BURST SUB_PROFILE_FILENAME SUB_PROFILE_TITLE_B64 \
    > "${tmp_nginx_site}"

  if [ ! -f "${NGINX_SITE}" ] || ! cmp -s "${tmp_nginx_site}" "${NGINX_SITE}"; then
    install -m 644 "${tmp_nginx_site}" "${NGINX_SITE}"
    nginx_site_changed=true
  fi
  rm -f "${tmp_nginx_site}"

  if [ "$(readlink -f "${NGINX_SITE_LINK}" 2>/dev/null || true)" != "$(readlink -f "${NGINX_SITE}" 2>/dev/null || true)" ]; then
    ln -sf "${NGINX_SITE}" "${NGINX_SITE_LINK}"
    nginx_link_changed=true
  fi

  systemctl enable nginx >/dev/null 2>&1 || true
  # The per-user traffic map is an included file: a new or rotated token
  # changes it without changing the site file itself.
  if [ "${nginx_site_changed}" = "true" ] || [ "${nginx_link_changed}" = "true" ] \
     || [ "${USERS_USERINFO_CHANGED:-false}" = "true" ] || ! systemctl is-active --quiet nginx; then
    nginx -t
    if systemctl is-active --quiet nginx; then
      systemctl reload nginx
    else
      systemctl start nginx
    fi
  else
    echo "nginx subscription site unchanged; skip reload."
  fi
}

# Profile name clients show after import: profile-title (base64, so any
# NODE_NAME is safe in the header) and an RFC 5987 Content-Disposition
# filename. Both encodings contain only characters that are safe inside a
# double-quoted nginx string.
set_subscription_profile_name() {
  local name="${NODE_NAME:-RayLink}"
  SUB_PROFILE_TITLE_B64="$(printf '%s' "${name}" | base64_one_line)"
  SUB_PROFILE_FILENAME="$(urlencode "${name}")"
}

_write_subscription_env() {
  write_kv_env_file "${SUB_ENV_FILE}" \
    SUB_TOKEN "${SUB_TOKEN}" \
    SUB_PORT "${SUB_PORT}" \
    SUB_TLS "${SUB_TLS}" \
    SUB_TLS_IDENTIFIER "${1:-}" \
    SUBSCRIPTION_URL_UNIVERSAL "${SUBSCRIPTION_URL_UNIVERSAL}" \
    SUBSCRIPTION_URL_CLASH "${SUBSCRIPTION_URL_CLASH}" \
    SUBSCRIPTION_URL_VLESS "${SUBSCRIPTION_URL_VLESS}"
}
