#!/usr/bin/env bash
# Periodic health check: ensure runtime is healthy and install the systemd timer.

ensure_xray_running_for_healthcheck() {
  if [ -f "${XRAY_CONFIG}" ] && systemctl is-active --quiet "${XRAY_SERVICE}"; then
    return 0
  fi

  echo "Xray is not active or config is missing; restoring service from saved state."
  ensure_xray_service_identity
  write_xray_service
  systemctl daemon-reload
  restart_xray_with_current_reality_target
  systemctl enable "${XRAY_SERVICE}" >/dev/null 2>&1 || true
}

write_healthcheck_env_file() {
  # Persist CONFIGURATION the timer run needs. Detection results (PUBLIC_IP,
  # PUBLIC_IP_FAMILY, derived hosts) are intentionally NOT persisted so each run
  # re-detects the current public IP. LISTEN_ADDRESS and PUBLIC_IP are persisted
  # only when the user explicitly pinned them; otherwise they re-derive.
  # Reality fallback candidates also stay in the defaults (not frozen here).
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

install_healthcheck_timer() {
  # Persist the runtime environment even without the health check timer: the
  # traffic timer, doctor/info and `raylink user` read it too. The writer is
  # role-specific (exit vs relay) and defaults to the exit writer.
  "${HEALTHCHECK_ENV_WRITER:-write_healthcheck_env_file}"

  if ! is_true "${ENABLE_HEALTHCHECK_TIMER}"; then
    echo "Skip health check timer because ENABLE_HEALTHCHECK_TIMER=false"
    return 0
  fi

  # In the modular layout the health check runs the installed CLI directly;
  # there is no self-copy. The CLI lives on disk under RAYLINK_LIB_DIR and is
  # linked at RAYLINK_CLI. RAYLINK_COMMAND is set by the dispatcher (exit/relay).
  HEALTHCHECK_EXEC="${RAYLINK_CLI} ${RAYLINK_COMMAND:-exit} --health-check"

  render_template "${RAYLINK_TEMPLATES}/systemd/healthcheck.service.tmpl" \
    NODE_ROLE XRAY_SERVICE HEALTHCHECK_ENV_FILE HEALTHCHECK_EXEC \
    > "/etc/systemd/system/${HEALTHCHECK_SERVICE_NAME}"

  render_template "${RAYLINK_TEMPLATES}/systemd/healthcheck.timer.tmpl" \
    NODE_ROLE HEALTHCHECK_ON_BOOT_SEC HEALTHCHECK_ON_UNIT_ACTIVE_SEC HEALTHCHECK_SERVICE_NAME \
    > "/etc/systemd/system/${HEALTHCHECK_TIMER_NAME}"

  systemctl daemon-reload
  systemctl enable --now "${HEALTHCHECK_TIMER_NAME}" >/dev/null 2>&1 || true
  echo "Health check timer enabled: ${HEALTHCHECK_TIMER_NAME} (boot delay ${HEALTHCHECK_ON_BOOT_SEC}, interval ${HEALTHCHECK_ON_UNIT_ACTIVE_SEC})"
}
