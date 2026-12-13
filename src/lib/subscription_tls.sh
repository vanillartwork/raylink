#!/usr/bin/env bash
# HTTPS for the subscription endpoint.
#
# SUB_TLS=auto (default): try to get a certificate; if that fails (usually
#   because TCP 80 is closed), fall back to plain HTTP. The outcome is saved
#   as acme or off, so later runs keep the same links.
# SUB_TLS=acme: HTTPS is required; the install stops if issuance fails.
# SUB_TLS=off:  plain HTTP.
#
# Without a domain, Let's Encrypt can still issue a publicly trusted
# certificate for the server's IP address. IP certificates are short-lived
# (about 6 days), must use the "shortlived" ACME profile, and can only be
# validated with http-01 (port 80) or tls-alpn-01 (port 443). Port 443 belongs
# to Xray REALITY, so RayLink uses http-01: nginx serves the challenge files on
# port 80 from a webroot, and acme.sh writes them there.
#
# When PUBLIC_HOST (a domain) is set, the same flow issues a normal domain
# certificate instead.
#
# Renewal: a RayLink systemd timer runs `raylink <role> --renew-cert` twice a
# day. That runs acme.sh's own renewal check (renew every SUB_TLS_RENEW_DAYS
# days) and, as a safety net, forces a renewal whenever the installed
# certificate has under 2 days left.

SUB_TLS_MIN_VALID_SECONDS=172800   # renew when fewer than 2 days remain

# Normalized mode: auto, acme, or off.
sub_tls_mode() {
  case "$(printf '%s' "${SUB_TLS:-auto}" | tr '[:upper:]' '[:lower:]')" in
    auto|"") printf 'auto' ;;
    acme|letsencrypt|on|true|yes|1) printf 'acme' ;;
    off|false|no|0) printf 'off' ;;
    *)
      echo "Error: unknown SUB_TLS=${SUB_TLS}. Valid values: auto, acme, off." >&2
      exit 1
      ;;
  esac
}

# True when this run should attempt HTTPS (acme, or auto not yet resolved).
sub_tls_enabled() {
  is_true "${ENABLE_SUBSCRIPTION:-false}" || return 1
  local mode
  mode="$(sub_tls_mode)" || exit 1
  [ "${mode}" != off ]
}

# The certificate identifier: the PUBLIC_HOST domain if set, else the raw IP.
sub_tls_identifier() {
  if [ -n "${PUBLIC_HOST:-}" ]; then
    printf '%s' "${PUBLIC_HOST}"
  else
    printf '%s' "${PUBLIC_IP:-}"
  fi
}

_sub_tls_is_ip() {
  case "$1" in
    *:*) return 0 ;;                                   # IPv6
    *) valid_ipv4 "$1" ;;
  esac
}

_acme_sh() {
  "${ACME_HOME}/acme.sh" --home "${ACME_HOME}" "$@"
}

install_acme_sh() {
  if [ -x "${ACME_HOME}/acme.sh" ]; then
    return 0
  fi

  echo "Installing acme.sh into ${ACME_HOME}..."
  local url tmp_dir src
  url="${ACME_SH_DOWNLOAD_URL:-}"
  if [ -z "${url}" ]; then
    url="$(apply_url_prefix "${GITHUB_URL_PREFIX:-}" \
      "https://github.com/acmesh-official/acme.sh/archive/refs/heads/${ACME_SH_REF}.tar.gz")"
  fi

  tmp_dir="$(mktemp -d)"
  if ! fetch_file "${url}" "${tmp_dir}/acme.tar.gz" \
     || ! tar -xzf "${tmp_dir}/acme.tar.gz" -C "${tmp_dir}"; then
    rm -rf "${tmp_dir}"
    echo "Error: failed to download acme.sh from ${url}" >&2
    echo "Retry with ACME_SH_DOWNLOAD_URL=<tarball url> or GITHUB_URL_PREFIX=<proxy prefix>." >&2
    return 1
  fi

  src="$(find "${tmp_dir}" -maxdepth 2 -type f -name acme.sh | head -n 1)"
  if [ -z "${src}" ]; then
    rm -rf "${tmp_dir}"
    echo "Error: acme.sh not found in the downloaded archive." >&2
    return 1
  fi

  mkdir -p "${ACME_HOME}"
  chmod 700 "${ACME_HOME}"
  # --nocron: RayLink owns the renewal schedule (systemd timer below).
  # --noprofile: do not touch root's shell profile.
  if ! ( cd "$(dirname "${src}")" && \
         ./acme.sh --install --home "${ACME_HOME}" --nocron --noprofile \
           ${ACME_EMAIL:+--accountemail "${ACME_EMAIL}"} ) >/dev/null; then
    rm -rf "${tmp_dir}"
    echo "Error: acme.sh installation failed." >&2
    return 1
  fi
  rm -rf "${tmp_dir}"

  _acme_sh --set-default-ca --server letsencrypt >/dev/null
}

# Create a throwaway self-signed certificate so nginx can start its TLS
# listener before the real certificate exists. It is replaced as soon as
# issuance succeeds; the subscription never falls back to plain HTTP.
_sub_tls_ensure_placeholder_cert() {
  mkdir -p "${SUB_TLS_DIR}"
  chmod 700 "${SUB_TLS_DIR}"
  if [ -s "${SUB_TLS_DIR}/fullchain.pem" ] && [ -s "${SUB_TLS_DIR}/key.pem" ]; then
    return 0
  fi
  if ! openssl req -x509 -nodes -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 \
       -days 1 -subj "/CN=raylink-placeholder" \
       -keyout "${SUB_TLS_DIR}/key.pem" -out "${SUB_TLS_DIR}/fullchain.pem" >/dev/null 2>&1; then
    echo "Error: could not create the placeholder TLS certificate in ${SUB_TLS_DIR} (openssl failed)." >&2
    exit 1
  fi
  chmod 600 "${SUB_TLS_DIR}/key.pem"
  chmod 644 "${SUB_TLS_DIR}/fullchain.pem"
}

_sub_tls_cert_fresh() {
  [ -s "${SUB_TLS_DIR}/fullchain.pem" ] && \
    openssl x509 -checkend "${SUB_TLS_MIN_VALID_SECONDS}" -noout \
      -in "${SUB_TLS_DIR}/fullchain.pem" >/dev/null 2>&1
}

# Build the nginx fragments for the subscription site. Called by
# configure_subscription before rendering; leaves both blocks empty when TLS
# is off so the plain-HTTP site renders exactly as before.
prepare_subscription_tls() {
  NGINX_TLS_BLOCK=""
  NGINX_ACME_BLOCK=""
  SUB_SCHEME="http"

  sub_tls_enabled || return 0

  local ident server_name acme_listen
  ident="$(sub_tls_identifier)"
  local problem=""
  if [ -z "${ident}" ]; then
    problem="a certificate needs a public IP or PUBLIC_HOST"
  elif [ "${SUB_PORT}" = 80 ]; then
    problem="port 80 is reserved for certificate validation; pick another SUB_PORT"
  fi
  if [ -n "${problem}" ]; then
    if [ "$(sub_tls_mode)" = auto ]; then
      echo "Note: HTTPS subscription skipped (${problem}); using plain HTTP."
      SUB_TLS="off"
      return 0
    fi
    echo "Error: SUB_TLS=acme: ${problem}." >&2
    exit 1
  fi

  SUB_SCHEME="https"
  mkdir -p "${ACME_WEBROOT}/.well-known/acme-challenge"
  chmod 755 "${ACME_WEBROOT}" "${ACME_WEBROOT}/.well-known" "${ACME_WEBROOT}/.well-known/acme-challenge"
  _sub_tls_migrate_legacy_webroot
  _sub_tls_ensure_placeholder_cert

  # Listen on both stacks whenever the host has IPv6: Let's Encrypt tries
  # IPv6 first for a PUBLIC_HOST with an AAAA record, and would otherwise hit
  # the distro's default [::]:80 site and get a 404. (The subscription
  # listener itself gets " ssl" in configure_subscription.)
  acme_listen="listen 80;"
  if _host_has_ipv6; then
    acme_listen+=$'\n    listen [::]:80;'
  fi
  # The challenge request carries Host: <identifier> (IPv6 in brackets).
  # Matching it by exact name lets this block coexist with the distro's
  # default port-80 site.
  server_name="$(format_host_for_uri "${ident}")"

  printf -v NGINX_TLS_BLOCK '%s\n' \
    "    ssl_certificate     ${SUB_TLS_DIR}/fullchain.pem;" \
    "    ssl_certificate_key ${SUB_TLS_DIR}/key.pem;" \
    "    ssl_protocols       TLSv1.2 TLSv1.3;"

  printf -v NGINX_ACME_BLOCK '%s\n' \
    "# ACME http-01 challenge for the subscription certificate. Let's Encrypt" \
    "# always validates on port 80; only the challenge path is served here." \
    "server {" \
    "    ${acme_listen}" \
    "    server_name ${server_name};" \
    "    server_tokens off;" \
    "    access_log off;" \
    "" \
    "    # Unknown challenge files and everything else: close the connection" \
    "    # without an nginx page." \
    "    error_page 403 404 = @raylink_acme_drop;" \
    "    location @raylink_acme_drop {" \
    "        return 444;" \
    "    }" \
    "" \
    "    location ^~ /.well-known/acme-challenge/ {" \
    "        root ${ACME_WEBROOT};" \
    "        default_type text/plain;" \
    "    }" \
    "" \
    "    location / {" \
    "        return 444;" \
    "    }" \
    "}" \
    ""
}

_host_has_ipv6() {
  [ -f /proc/net/if_inet6 ]
}

# Older installs used a per-role webroot (${INSTALL_DIR}/acme-webroot). acme.sh
# remembers the webroot it issued with, so point the old path at the shared
# one instead of leaving renewals writing into a directory nginx no longer
# serves.
_sub_tls_migrate_legacy_webroot() {
  local legacy="${INSTALL_DIR:-}/acme-webroot"
  [ -n "${INSTALL_DIR:-}" ] || return 0
  [ "${legacy}" != "${ACME_WEBROOT}" ] || return 0
  if [ -d "${legacy}" ] && [ ! -L "${legacy}" ]; then
    rm -rf "${legacy}"
    ln -s "${ACME_WEBROOT}" "${legacy}"
  fi
}

# Issue (or re-issue) the certificate when needed. Requires nginx to already
# serve the port-80 challenge block. Returns non-zero on failure.
ensure_subscription_certificate() {
  SUB_TLS_IDENTIFIER=""
  sub_tls_enabled || return 0

  local ident old_ident
  ident="$(sub_tls_identifier)"
  old_ident="$(load_kv_file_var "${SUB_ENV_FILE}" SUB_TLS_IDENTIFIER 2>/dev/null || true)"

  if [ "${old_ident}" = "${ident}" ] && _sub_tls_cert_fresh; then
    echo "Subscription certificate for ${ident} is valid; skip issuance."
    SUB_TLS_IDENTIFIER="${ident}"
    return 0
  fi

  install_acme_sh || return 1

  # A previous certificate for an old IP/host would keep failing renewal.
  if [ -n "${old_ident}" ] && [ "${old_ident}" != "${ident}" ]; then
    _acme_sh --remove -d "${old_ident}" --ecc >/dev/null 2>&1 || true
  fi

  local -a issue_args=(
    --issue --server letsencrypt -d "${ident}"
    --webroot "${ACME_WEBROOT}" --keylength ec-256
  )
  if _sub_tls_is_ip "${ident}"; then
    # IP certificates exist only under the short-lived (~6 day) profile.
    issue_args+=( --cert-profile shortlived --days "${SUB_TLS_RENEW_DAYS}" )
  fi
  # Re-issue even if acme.sh thinks the old one is not due (e.g. we lost
  # the installed copy); otherwise let acme.sh decide.
  _sub_tls_cert_fresh || issue_args+=( --force )

  echo "Requesting a Let's Encrypt certificate for ${ident} (http-01 on port 80)..."
  local rc=0
  # acme.sh also prints the whole certificate; keep the log, drop the PEM.
  local acme_log
  acme_log="$(mktemp)"
  _acme_sh "${issue_args[@]}" > "${acme_log}" 2>&1 || rc=$?
  sed '/-----BEGIN CERTIFICATE-----/,/-----END CERTIFICATE-----/d' "${acme_log}"
  rm -f "${acme_log}"
  # acme.sh exits 2 when the certificate exists and is not due: that is fine.
  if [ "${rc}" -ne 0 ] && [ "${rc}" -ne 2 ]; then
    echo "Certificate issuance for ${ident} failed (acme.sh exit ${rc})." >&2
    echo "Check that inbound TCP 80 is open to the internet in the cloud firewall" >&2
    echo "and the local firewall, and that nothing else answers on port 80 for ${ident}." >&2
    return 1
  fi

  if ! _acme_sh --install-cert -d "${ident}" --ecc \
       --key-file "${SUB_TLS_DIR}/key.pem" \
       --fullchain-file "${SUB_TLS_DIR}/fullchain.pem" \
       --reloadcmd "systemctl reload nginx"; then
    echo "Error: failed to install the certificate into ${SUB_TLS_DIR}." >&2
    return 1
  fi
  chmod 600 "${SUB_TLS_DIR}/key.pem"

  SUB_TLS_IDENTIFIER="${ident}"
  echo "Subscription certificate installed for ${ident}."
}

install_cert_renew_timer() {
  CERT_RENEW_EXEC="${RAYLINK_CLI} ${RAYLINK_COMMAND:-exit} --renew-cert"
  render_template "${RAYLINK_TEMPLATES}/systemd/cert-renew.service.tmpl" \
    NODE_ROLE INSTALL_DIR ACME_HOME SUB_TLS_DIR SUB_ENV_FILE CERT_RENEW_EXEC \
    > "/etc/systemd/system/${CERT_RENEW_SERVICE_NAME}"
  render_template "${RAYLINK_TEMPLATES}/systemd/cert-renew.timer.tmpl" \
    NODE_ROLE CERT_RENEW_SERVICE_NAME \
    > "/etc/systemd/system/${CERT_RENEW_TIMER_NAME}"
  systemctl daemon-reload
  systemctl enable --now "${CERT_RENEW_TIMER_NAME}" >/dev/null 2>&1 || true
  echo "Certificate renewal timer enabled: ${CERT_RENEW_TIMER_NAME} (twice daily)"
}

disable_cert_renew_timer() {
  if [ -f "/etc/systemd/system/${CERT_RENEW_TIMER_NAME}" ]; then
    systemctl disable --now "${CERT_RENEW_TIMER_NAME}" >/dev/null 2>&1 || true
    rm -f "/etc/systemd/system/${CERT_RENEW_TIMER_NAME}" "/etc/systemd/system/${CERT_RENEW_SERVICE_NAME}"
    systemctl daemon-reload
    echo "Certificate renewal timer removed (subscription HTTPS is off)."
  fi
}

# Timer entry point: `raylink <role> --renew-cert`.
run_cert_renew_mode() {
  require_root
  local ident
  ident="$(load_kv_file_var "${SUB_ENV_FILE}" SUB_TLS_IDENTIFIER 2>/dev/null || true)"
  if [ -z "${ident}" ]; then
    echo "No subscription certificate recorded in ${SUB_ENV_FILE}; nothing to renew."
    return 0
  fi
  if [ ! -x "${ACME_HOME}/acme.sh" ]; then
    echo "Error: acme.sh not found in ${ACME_HOME}. Rerun: sudo raylink ${RAYLINK_COMMAND:-exit}" >&2
    return 1
  fi

  # acme.sh renews certificates that are due and runs the saved reloadcmd.
  _acme_sh --cron || true

  if _sub_tls_cert_fresh; then
    echo "Subscription certificate for ${ident} is valid for at least 2 more days."
    return 0
  fi

  echo "Certificate for ${ident} expires within 2 days; forcing renewal."
  if _acme_sh --renew -d "${ident}" --ecc --force && _sub_tls_cert_fresh; then
    echo "Certificate renewed."
    return 0
  fi
  echo "Error: certificate renewal for ${ident} failed; check that TCP 80 is reachable." >&2
  return 1
}
