#!/usr/bin/env bash
# RayLink relay command: full install and lightweight health check.
#
# A relay exposes a VLESS Reality inbound to clients and forwards ALL of that
# traffic to an upstream exit node (Client -> Relay -> Exit -> Internet).
# Orchestration only; reusable logic lives in lib/*.sh. The relay reuses the
# standard inbound variables (UUID, PRIVATE_KEY, ...) for its client-facing
# Reality endpoint, and UPSTREAM_* variables for the link to the exit.

# Persist the relay runtime environment for timer-invoked health checks.
# Detection results (PUBLIC_IP/family/derived hosts) are NOT persisted so each
# run re-detects; LISTEN_ADDRESS and PUBLIC_IP persist only if user-pinned.
write_relay_healthcheck_env_file() {
  local -a kv=(
    PORT "${PORT}"
    NODE_NAME "${NODE_NAME}"
    NODE_ROLE "${NODE_ROLE}"
    INSTALL_DIR "${INSTALL_DIR}"
    XRAY_BIN "${XRAY_BIN}"
    XRAY_CONFIG_DIR "${XRAY_CONFIG_DIR}"
    XRAY_CONFIG "${XRAY_CONFIG}"
    XRAY_SHARE_DIR "${XRAY_SHARE_DIR}"
    XRAY_SERVICE "${XRAY_SERVICE}"
    XRAY_SERVICE_DESC "${XRAY_SERVICE_DESC}"
    XRAY_SERVICE_USER "${XRAY_SERVICE_USER}"
    XRAY_SERVICE_GROUP "${XRAY_SERVICE_GROUP}"
    REALITY_ENV_FILE "${REALITY_ENV_FILE}"
    CLASH_FILE "${CLASH_FILE}"
    INFO_FILE "${INFO_FILE}"
    VLESS_FILE "${VLESS_FILE}"
    VLESS_URI_LIST_FILE "${VLESS_URI_LIST_FILE}"
    UPSTREAM_ENV_FILE "${UPSTREAM_ENV_FILE}"
    UPSTREAM_SUBSCRIPTION_URL "${UPSTREAM_SUBSCRIPTION_URL:-}"
    PUBLIC_IP_VERSION "${PUBLIC_IP_VERSION}"
    PUBLIC_HOST "${PUBLIC_HOST}"
    ENABLE_XRAY_METRICS "${ENABLE_XRAY_METRICS}"
    METRICS_LISTEN "${METRICS_LISTEN}"
    XRAY_DNS_QUERY_STRATEGY "${XRAY_DNS_QUERY_STRATEGY}"
    ENABLE_TFO "${ENABLE_TFO}"
    DNS_PROFILE "${DNS_PROFILE}"
    AUTO_DNS_DOMESTIC_COUNTRIES "${AUTO_DNS_DOMESTIC_COUNTRIES}"
    SERVER_COUNTRY "${SERVER_COUNTRY}"
    CHECK_REALITY_TARGET "${CHECK_REALITY_TARGET}"
    REALITY_CHECK_STRICT "${REALITY_CHECK_STRICT}"
    REALITY_SELF_TEST "${REALITY_SELF_TEST}"
    REALITY_SELF_TEST_URL "${REALITY_SELF_TEST_URL}"
    REALITY_SELF_TEST_TIMEOUT "${REALITY_SELF_TEST_TIMEOUT}"
    REALITY_SELF_TEST_SOCKS_PORT "${REALITY_SELF_TEST_SOCKS_PORT}"
    REALITY_AUTO_FALLBACK "${REALITY_AUTO_FALLBACK}"
    ENABLE_SUBSCRIPTION "${ENABLE_SUBSCRIPTION}"
    SUB_PORT "${SUB_PORT}"
    SUB_ROOT "${SUB_ROOT}"
    SUB_ENV_FILE "${SUB_ENV_FILE}"
    SUB_LIMIT_ZONE "${SUB_LIMIT_ZONE}"
    NGINX_SITE "${NGINX_SITE}"
    NGINX_SITE_LINK "${NGINX_SITE_LINK}"
    SUB_RATE_LIMIT "${SUB_RATE_LIMIT}"
    SUB_RATE_BURST "${SUB_RATE_BURST}"
    SUB_TLS "${SUB_TLS}"
    ACME_EMAIL "${ACME_EMAIL}"
    ACME_HOME "${ACME_HOME}"
    ACME_WEBROOT "${ACME_WEBROOT}"
    ACME_SH_REF "${ACME_SH_REF}"
    ACME_SH_DOWNLOAD_URL "${ACME_SH_DOWNLOAD_URL}"
    SUB_TLS_DIR "${SUB_TLS_DIR}"
    SUB_TLS_RENEW_DAYS "${SUB_TLS_RENEW_DAYS}"
    CERT_RENEW_SERVICE_NAME "${CERT_RENEW_SERVICE_NAME}"
    CERT_RENEW_TIMER_NAME "${CERT_RENEW_TIMER_NAME}"
    ENABLE_TRAFFIC_STATS "${ENABLE_TRAFFIC_STATS}"
    XRAY_API_LISTEN "${XRAY_API_LISTEN}"
    PRIMARY_USER_NAME "${PRIMARY_USER_NAME}"
    USERS_FILE "${USERS_FILE}"
    USAGE_FILE "${USAGE_FILE}"
    RUNTIME_ENV_FILE "${RUNTIME_ENV_FILE}"
    USERS_STATE_FILE "${USERS_STATE_FILE}"
    USERS_DB "${USERS_DB}"
    USERS_ENV_FILE "${USERS_ENV_FILE}"
    SUB_USERINFO_FILE "${SUB_USERINFO_FILE}"
    SUB_IMPORT_PAGE "${SUB_IMPORT_PAGE}"
    TRAFFIC_SERVICE_NAME "${TRAFFIC_SERVICE_NAME}"
    TRAFFIC_TIMER_NAME "${TRAFFIC_TIMER_NAME}"
  )
  [ -n "${LISTEN_ADDRESS_WAS_SET:-}" ] && kv+=( LISTEN_ADDRESS "${LISTEN_ADDRESS}" )
  [ -n "${PUBLIC_IP_WAS_SET:-}" ] && kv+=( PUBLIC_IP "${PUBLIC_IP}" )
  write_kv_env_file "${HEALTHCHECK_ENV_FILE}" "${kv[@]}"
}

write_relay_info_file() {
  write_info_file
  append_upstream_info
}

append_upstream_info() {
  cat >> "${INFO_FILE}" <<UPSTREAM_INFO_EOF

Upstream exit (relay -> exit, kept on this server only):
  Address:        ${UPSTREAM_ADDRESS}
  Port:           ${UPSTREAM_PORT}
  Flow:           ${UPSTREAM_FLOW}
  SNI:            ${UPSTREAM_SERVER_NAME}
  Fingerprint:    ${UPSTREAM_FINGERPRINT}
  Short ID:       ${UPSTREAM_SHORT_ID:-}
  Subscription:   ${UPSTREAM_SUBSCRIPTION_URL:-(none)}

Note: the client subscription above exposes ONLY the relay. Upstream exit
parameters are never published to clients.
UPSTREAM_INFO_EOF
  chmod 600 "${INFO_FILE}"
}

run_relay_healthcheck_mode() {
  require_root

  if [ -z "${ENABLE_SUBSCRIPTION_WAS_SET}" ] && [ ! -f "${SUB_ENV_FILE}" ]; then
    ENABLE_SUBSCRIPTION="false"
  fi

  validate_common_ports

  echo "=========================================="
  echo " RayLink relay health check"
  echo "=========================================="

  if [ ! -x "${XRAY_BIN}" ]; then
    echo "Error: Xray binary not found at ${XRAY_BIN}. Run the full installer first."
    exit 1
  fi

  mkdir -p "${INSTALL_DIR}" "${XRAY_CONFIG_DIR}" "${XRAY_SHARE_DIR}"
  detect_public_ip_and_resolve_dns
  load_existing_reality_credentials_for_healthcheck

  # Load the saved upstream and best-effort refresh from the subscription.
  # A failed refresh keeps the existing saved upstream (no service disruption).
  load_upstream_for_healthcheck
  validate_upstream_config
  save_upstream_env

  validate_reality_inputs
  ensure_xray_running_for_healthcheck

  # Apply upstream changes immediately by rewriting the relay config.
  if is_true "${UPSTREAM_CHANGED}"; then
    echo "Upstream changed; rewriting relay config and restarting service."
    restart_xray_with_current_reality_target
  fi

  perform_reality_self_test_with_fallbacks
  sync_client_outputs

  echo "Relay health check complete. Client files and subscription data are up to date."
  echo "Current public IP: ${PUBLIC_IP:-<not detected>}"
  echo "Upstream exit: ${UPSTREAM_ADDRESS}:${UPSTREAM_PORT}"
  # Do not echo the token-bearing subscription URL to journald; see ${INFO_FILE}.
  if is_true "${ENABLE_SUBSCRIPTION}"; then
    echo "Subscription files regenerated (URLs saved in ${INFO_FILE})."
  fi
}

run_relay_full_install() {
  require_root
  validate_common_ports

  # Fail fast before installing anything ONLY if there is no upstream input
  # this run AND no usable saved upstream. A re-run with no new input safely
  # reuses /opt/cloud-xray-relay/upstream.env (idempotent, like exit).
  if ! has_upstream_input && ! has_saved_upstream_config; then
    echo "Error: no upstream exit provided and none saved on this server."
    print_missing_upstream_help
    echo "Nothing was installed."
    exit 1
  fi

  echo "=========================================="
  echo " Xray VLESS Reality Relay Setup"
  echo "=========================================="

  echo "[1/13] Installing required packages..."
  install_required_packages

  echo "[2/13] Preparing directories..."
  mkdir -p "${INSTALL_DIR}" "${XRAY_CONFIG_DIR}" "${XRAY_SHARE_DIR}"

  echo "[3/13] Detecting public IPv4 and selecting DNS profile..."
  detect_public_ip_and_resolve_dns

  # Validate the upstream BEFORE touching Xray, the running relay service, or
  # any live config. If this fails we exit having changed nothing that affects
  # a currently-working relay.
  echo "[4/13] Loading and validating upstream exit parameters..."
  load_upstream_for_install
  validate_upstream_config
  echo "Upstream exit: ${UPSTREAM_ADDRESS}:${UPSTREAM_PORT} (SNI ${UPSTREAM_SERVER_NAME})"

  echo "[5/13] Installing Xray-core..."
  install_xray

  echo "[6/13] Loading or generating relay inbound VLESS/Reality credentials..."
  load_or_generate_reality_credentials

  echo "[7/13] Validating relay inbound config..."
  validate_reality_inputs

  echo "[8/13] Checking relay inbound Reality target..."
  check_reality_target

  echo "[9/13] Applying TCP tuning..."
  apply_tcp_tuning

  # All inputs validated. Only now do we persist upstream.env and (re)write the
  # live service config; the previously running relay was untouched until here.
  echo "[10/13] Saving upstream and writing relay Xray config and systemd service..."
  save_upstream_env
  ensure_xray_service_identity
  write_relay_xray_config
  write_xray_service

  "${XRAY_BIN}" run -test -config "${XRAY_CONFIG}"

  systemctl daemon-reload
  systemctl enable "${XRAY_SERVICE}" >/dev/null 2>&1
  systemctl restart "${XRAY_SERVICE}"

  sleep 1

  if ! systemctl is-active --quiet "${XRAY_SERVICE}"; then
    echo "Relay Xray failed to start."
    systemctl status "${XRAY_SERVICE}" --no-pager || true
    journalctl -u "${XRAY_SERVICE}" -n 80 --no-pager || true
    exit 1
  fi

  echo "[11/13] Running end-to-end relay self-test (Client -> Relay -> Exit -> Internet)..."
  perform_reality_self_test_with_fallbacks

  echo "[12/13] Generating relay client config and subscription..."
  sync_client_outputs

  echo "[13/13] Configuring periodic relay health check..."
  install_healthcheck_timer
  install_traffic_timer

  echo ""
  echo "=========================================="
  echo "Relay setup complete"
  echo "=========================================="
  echo "Full server information saved to: ${INFO_FILE}"
  echo "Upstream exit: ${UPSTREAM_ADDRESS}:${UPSTREAM_PORT}"

  echo ""
  if is_true "${ENABLE_SUBSCRIPTION}"; then
    echo "Universal Subscription URL:"
    echo "    ${SUBSCRIPTION_URL_UNIVERSAL}"
    echo "Clash Subscription URL:"
    echo "    ${SUBSCRIPTION_URL_CLASH}"
  else
    echo "Direct VLESS Link:"
    echo "    ${VLESS_URI}"
  fi

  echo ""
  if is_true "${ENABLE_SUBSCRIPTION}"; then
    echo "Important: allow inbound TCP ${PORT} and ${SUB_PORT} on the relay (clients connect only to the relay)."
    if sub_tls_enabled; then
      echo "HTTPS subscription: also keep inbound TCP 80 open to everyone (certificate validation and renewal)."
    fi
  else
    echo "Important: allow inbound TCP ${PORT} on the relay (clients connect only to the relay)."
  fi
  echo "On the EXIT server, allow TCP ${UPSTREAM_PORT} from this relay's IP (${PUBLIC_IP})."
  echo "Client compatibility, service status, and troubleshooting: see the README."
}

# Map RELAY_* aliases onto the standard inbound variable names so the shared
# reality/xray/client-output logic can be reused unchanged.
relay_map_inbound_aliases() {
  [ -n "${RELAY_PORT:-}" ]                && PORT="${RELAY_PORT}"
  [ -n "${RELAY_NODE_NAME:-}" ]           && NODE_NAME="${RELAY_NODE_NAME}"
  [ -n "${RELAY_UUID:-}" ]                && UUID="${RELAY_UUID}"
  [ -n "${RELAY_PRIVATE_KEY:-}" ]         && PRIVATE_KEY="${RELAY_PRIVATE_KEY}"
  [ -n "${RELAY_PUBLIC_KEY:-}" ]          && PUBLIC_KEY="${RELAY_PUBLIC_KEY}"
  [ -n "${RELAY_SHORT_ID:-}" ]            && SHORT_ID="${RELAY_SHORT_ID}"
  [ -n "${RELAY_REALITY_DEST:-}" ]        && REALITY_DEST="${RELAY_REALITY_DEST}"
  [ -n "${RELAY_REALITY_SERVER_NAME:-}" ] && REALITY_SERVER_NAME="${RELAY_REALITY_SERVER_NAME}"
  [ -n "${RELAY_CLIENT_FINGERPRINT:-}" ]  && CLIENT_FINGERPRINT="${RELAY_CLIENT_FINGERPRINT}"
  [ -n "${RELAY_FLOW:-}" ]                && FLOW="${RELAY_FLOW}"
  return 0
}

relay_main() {
  # Capture before defaults assign these via :=.
  ENABLE_SUBSCRIPTION_WAS_SET="${ENABLE_SUBSCRIPTION+x}"
  LISTEN_ADDRESS_WAS_SET="${LISTEN_ADDRESS+x}"
  PUBLIC_IP_WAS_SET="${PUBLIC_IP+x}"
  SUB_PORT_WAS_SET="${SUB_PORT+x}"
  SUB_TLS_WAS_SET="${SUB_TLS+x}"

  relay_map_inbound_aliases

  local mode="install"
  local arg
  local -a user_args=()
  # `raylink <role> user ...` (also reached via `raylink user ...`).
  if [ "${1:-}" = user ] || [ "${1:-}" = users ]; then
    mode="user"
    shift
    user_args=("$@")
    set --
  fi
  for arg in "$@"; do
    case "${arg}" in
      --health-check|--healthcheck|healthcheck) mode="health" ;;
      --renew-cert) mode="renew-cert" ;;
      doctor) mode="doctor" ;;
      info) mode="info" ;;
      --show-secrets) SHOW_SECRETS="true" ;;
      *)
        echo "Unknown argument: ${arg}"
        exit 1
        ;;
    esac
  done

  # shellcheck source=/dev/null
  . "${RAYLINK_DEFAULTS}/relay.env"
  # shellcheck source=/dev/null
  . "${RAYLINK_DEFAULTS}/legacy.env"

  # Dependency-injection hooks consumed by the shared libs.
  XRAY_CONFIG_WRITER="write_relay_xray_config"
  XRAY_CONFIG_RENDERER="render_relay_xray_config"
  HEALTHCHECK_ENV_WRITER="write_relay_healthcheck_env_file"
  # Refreshes node state once for `raylink user` on nodes set up before
  # runtime.env existed.
  HEALTHCHECK_RUNNER="run_relay_healthcheck_mode"
  # The relay's info file also lists the upstream exit (install, health
  # check and `raylink user` all regenerate it).
  INFO_WRITER="write_relay_info_file"

  RAYLINK_MODE="${mode}"

  case "${mode}" in
    health) run_relay_healthcheck_mode ;;
    renew-cert) run_cert_renew_mode ;;
    user)
      # shellcheck source=/dev/null
      [ -f "${HEALTHCHECK_ENV_FILE}" ] && . "${HEALTHCHECK_ENV_FILE}"
      run_user_command "${user_args[@]}"
      ;;
    doctor|info)
      # shellcheck source=/dev/null
      [ -f "${HEALTHCHECK_ENV_FILE}" ] && . "${HEALTHCHECK_ENV_FILE}"
      [ "${mode}" = doctor ] && run_doctor || run_info
      ;;
    *) run_relay_full_install ;;
  esac
}
