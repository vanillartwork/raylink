#!/usr/bin/env bash
# Users: one primary user plus optional extra users.
#
# The primary user is the node's original identity: the UUID in reality.env
# and the subscription token in subscription.env. Install, the health check
# and every printed link keep working on the primary user exactly as before.
# Extra users each get their own UUID, subscription link, traffic counter
# and an optional traffic quota; `raylink user ...` manages them on the
# server.
#
# Store: ${USERS_DB}, one tab-separated line per user ("#" lines are comments):
#   name  uuid  token  role  enabled  quota  up  down  reason
#   role    = primary | user
#   enabled = 1 | 0
#   quota   = bytes, 0 = unlimited (the primary user is never limited)
#   up/down = bytes counted since the last reset
#   reason  = - | manual | quota   (why a user is disabled)
#   token   = subscription token, "-" if none

# ---------------------------------------------------------------- store ----

_users_db_exists() { [ -s "${USERS_DB:-}" ]; }

# Serialize every writer (install, health check, the traffic timer, user
# commands). Re-entrant within one process; released when the process exits.
users_lock() {
  [ -n "${USERS_LOCKED:-}" ] && return 0
  command -v flock >/dev/null 2>&1 || return 0
  mkdir -p "$(dirname "${USERS_DB}")"
  exec 9>"$(dirname "${USERS_DB}")/users.lock"
  if ! flock -w 120 9; then
    echo "Error: another RayLink user operation is still running." >&2
    exit 1
  fi
  USERS_LOCKED=1
}

users_primary_name() {
  _users_db_exists || return 1
  awk -F'\t' '$4 == "primary" { print $1; exit }' "${USERS_DB}"
}

# "name<TAB>uuid" for every enabled extra user.
users_enabled_extra() {
  _users_db_exists || return 0
  awk -F'\t' '$4 == "user" && $5 == "1" { print $1 "\t" $2 }' "${USERS_DB}"
}

# users_get NAME: sets U_NAME U_UUID U_TOKEN U_ROLE U_ENABLED U_QUOTA U_UP U_DOWN U_REASON.
users_get() {
  local line
  _users_db_exists || return 1
  line="$(awk -F'\t' -v n="$1" '!/^#/ && $1 == n { print; exit }' "${USERS_DB}")"
  [ -n "${line}" ] || return 1
  IFS=$'\t' read -r U_NAME U_UUID U_TOKEN U_ROLE U_ENABLED U_QUOTA U_UP U_DOWN U_REASON <<< "${line}"
}

# Rewrite the store through an awk program (comment lines pass through).
# Usage: _users_rewrite 'PROGRAM' [-v k=v ...]
_users_rewrite() {
  local prog="$1" tmp
  shift
  tmp="$(mktemp "${USERS_DB}.XXXXXX")"
  awk -F'\t' -v OFS='\t' "$@" "/^#/ { print; next } ${prog}" "${USERS_DB}" > "${tmp}"
  chmod 600 "${tmp}"
  mv -f "${tmp}" "${USERS_DB}"
}

_users_col() {
  case "$1" in
    name) echo 1 ;; uuid) echo 2 ;; token) echo 3 ;; role) echo 4 ;; enabled) echo 5 ;;
    quota) echo 6 ;; up) echo 7 ;; down) echo 8 ;; reason) echo 9 ;;
  esac
}

# users_set NAME FIELD VALUE
users_set() {
  _users_rewrite '$1 == n { $c = v } { print }' -v n="$1" -v c="$(_users_col "$2")" -v v="$3"
}

# Create the store with the primary user (UUID / SUB_TOKEN of this node).
users_init_store() {
  _users_db_exists && return 0
  [ -n "${UUID:-}" ] || return 0
  local token="${SUB_TOKEN:-}"
  if [ -z "${token}" ] && [ -f "${SUB_ENV_FILE}" ]; then
    token="$(load_kv_file_var "${SUB_ENV_FILE}" SUB_TOKEN 2>/dev/null || true)"
  fi
  mkdir -p "$(dirname "${USERS_DB}")"
  {
    printf '# RayLink users (tab-separated): name uuid token role enabled quota_bytes up_bytes down_bytes reason\n'
    printf '%s\t%s\t%s\tprimary\t1\t0\t0\t0\t-\n' "${PRIMARY_USER_NAME:-main}" "${UUID}" "${token:--}"
  } > "${USERS_DB}"
  chmod 600 "${USERS_DB}"
}

# Keep the primary row in step with reality.env / subscription.env (they
# change on RESET_REALITY_CREDENTIALS / RESET_SUB_TOKEN). Called by install
# and the health check.
users_sync_primary() {
  [ -n "${UUID:-}" ] || return 0
  users_lock
  users_init_store
  local name
  name="$(users_primary_name)" || return 0
  users_get "${name}" || return 0
  if [ "${U_UUID}" != "${UUID}" ]; then
    users_set "${name}" uuid "${UUID}"
  fi
  if [ -n "${SUB_TOKEN:-}" ] && [ "${U_TOKEN}" != "${SUB_TOKEN}" ]; then
    users_set "${name}" token "${SUB_TOKEN}"
  fi
}

# --------------------------------------------------------------- helpers ----

_users_valid_name() {
  printf '%s' "$1" | grep -Eq '^[A-Za-z0-9_-]{1,32}$'
}

_users_new_uuid() {
  if [ -r /proc/sys/kernel/random/uuid ]; then
    cat /proc/sys/kernel/random/uuid
  else
    "${XRAY_BIN}" uuid
  fi
}

# Fresh UUID + subscription token in NEW_UUID / NEW_TOKEN. Never returns an
# empty value: the store is tab-separated and `read` collapses consecutive
# tabs, so an empty field would shift the whole row.
_users_new_credentials() {
  NEW_UUID="$(_users_new_uuid 2>/dev/null || true)"
  NEW_TOKEN="$(openssl rand -hex 24)"
  if ! printf '%s' "${NEW_UUID}" | grep -Eq '^[0-9a-fA-F-]{36}$' || ! validate_subscription_token "${NEW_TOKEN}"; then
    echo "Error: could not generate a UUID / token for $1." >&2
    exit 1
  fi
}

# "100G", "1.5T", "500MB", "0", "unlimited" -> bytes (binary units).
_users_parse_size() {
  local v
  v="$(printf '%s' "$1" | tr '[:lower:]' '[:upper:]')"
  case "${v}" in
    0|UNLIMITED|NONE|OFF) echo 0; return 0 ;;
  esac
  printf '%s' "${v}" | grep -Eq '^[0-9]+(\.[0-9]+)?([KMGT](I?B)?|B)?$' || return 1
  awk -v s="${v}" 'BEGIN {
    n = s + 0; u = s; sub(/^[0-9.]+/, "", u); u = substr(u, 1, 1)
    m = 1
    if (u == "K") m = 1024; else if (u == "M") m = 1024^2
    else if (u == "G") m = 1024^3; else if (u == "T") m = 1024^4
    printf "%.0f\n", n * m
  }'
}

_users_fmt_bytes() {
  awk -v b="${1:-0}" 'BEGIN {
    split("B KiB MiB GiB TiB PiB", u, " ")
    i = 1
    while (b >= 1024 && i < 6) { b /= 1024; i++ }
    if (i == 1) printf "%d %s", b, u[i]; else printf "%.2f %s", b, u[i]
  }'
}

_users_reload_nginx() {
  command -v nginx >/dev/null 2>&1 || return 0
  systemctl is-active --quiet nginx || return 0
  nginx -t >/dev/null 2>&1 && systemctl reload nginx
}

# --------------------------------------------------- subscription output ----

# Extra users' subscription files, derived from the primary user's freshly
# generated client files by swapping in each user's UUID. Runs after the
# primary outputs are (re)generated, so IP / Reality changes reach everyone.
write_user_subscriptions() {
  is_true "${ENABLE_SUBSCRIPTION:-false}" || return 0
  _users_db_exists || return 0
  [ -f "${CLASH_FILE}" ] && [ -f "${VLESS_FILE}" ] || return 0

  local primary_uuid vless_uri name uuid token role dir
  primary_uuid="${UUID:-$(load_kv_file_var "${REALITY_ENV_FILE}" UUID)}"
  [ -n "${primary_uuid}" ] || return 0
  vless_uri="$(head -n 1 "${VLESS_FILE}")"

  while IFS=$'\t' read -r name uuid token role _; do
    case "${name}" in '#'*|'') continue ;; esac
    [ "${role}" = user ] || continue
    validate_subscription_token "${token}" || continue
    dir="${SUB_ROOT}/sub/${token}"
    mkdir -p "${dir}"
    sed "s/${primary_uuid}/${uuid}/g" "${CLASH_FILE}" > "${dir}/clash.yaml"
    { printf '%s\n' "${vless_uri//${primary_uuid}/${uuid}}" | base64_one_line; printf '\n'; } > "${dir}/vless"
    cp "${dir}/vless" "${dir}/vless.txt"
    chmod 644 "${dir}/clash.yaml" "${dir}/vless" "${dir}/vless.txt"
    chmod 755 "${dir}"
  done < "${USERS_DB}"
}

# nginx map: subscription path -> "subscription-userinfo" header value, so
# clients show used / total traffic. Sets USERS_USERINFO_CHANGED=true when
# the file content changed (the caller reloads nginx).
write_users_userinfo_map() {
  USERS_USERINFO_CHANGED=false
  is_true "${ENABLE_SUBSCRIPTION:-false}" || return 0
  local tmp
  tmp="$(mktemp)"
  {
    echo "# Managed by RayLink: per-user traffic for the subscription-userinfo header."
    echo "map \$uri \$${SUB_LIMIT_ZONE}_userinfo {"
    echo '    default "";'
    if _users_db_exists; then
      awk -F'\t' '!/^#/ && $3 ~ /^[A-Za-z0-9_-]+$/ {
        printf "    ~^/sub/%s(/|$) \"upload=%s; download=%s; total=%s\";\n", $3, $7, $8, $6
      }' "${USERS_DB}"
    fi
    echo "}"
  } > "${tmp}"
  mkdir -p "$(dirname "${SUB_USERINFO_FILE}")"
  if [ ! -f "${SUB_USERINFO_FILE}" ] || ! cmp -s "${tmp}" "${SUB_USERINFO_FILE}"; then
    install -m 644 "${tmp}" "${SUB_USERINFO_FILE}"
    USERS_USERINFO_CHANGED=true
  fi
  rm -f "${tmp}"
}

_users_refresh_subscriptions() {
  is_true "${ENABLE_SUBSCRIPTION:-false}" || return 0
  [ -f "${SUB_ENV_FILE}" ] || return 0
  write_user_subscriptions
  write_users_userinfo_map
  if [ "${USERS_USERINFO_CHANGED}" = true ]; then
    _users_reload_nginx || true
  fi
}

# ------------------------------------------------------- traffic & quota ----

# Add Xray's per-user counters to the store and zero them in Xray.
_users_collect_stats() {
  is_true "${ENABLE_TRAFFIC_STATS:-true}" || return 0
  _users_db_exists || return 0
  [ -x "${XRAY_BIN}" ] || return 0
  systemctl is-active --quiet "${XRAY_SERVICE}" || return 0

  local raw deltas tmp
  if ! raw="$("${XRAY_BIN}" api statsquery --server="${XRAY_API_LISTEN}" -pattern 'user>>>' -reset 2>/dev/null)"; then
    echo "Warning: could not read traffic stats from Xray at ${XRAY_API_LISTEN}." >&2
    return 0
  fi
  deltas="$(printf '%s' "${raw}" | jq -r '.stat[]? | [.name, ((.value // 0) | tonumber)] | @tsv' 2>/dev/null || true)"
  [ -n "${deltas}" ] || return 0

  tmp="$(mktemp)"
  printf '%s\n' "${deltas}" > "${tmp}"
  local new
  new="$(mktemp "${USERS_DB}.XXXXXX")"
  # Stat names look like: user>>>NAME@raylink>>>traffic>>>uplink
  awk -F'\t' -v OFS='\t' '
    NR == FNR {
      split($1, p, ">>>"); n = p[2]; sub(/@raylink$/, "", n)
      if (p[4] == "uplink") up[n] += $2; else if (p[4] == "downlink") dn[n] += $2
      next
    }
    /^#/ { print; next }
    { $7 = sprintf("%.0f", $7 + up[$1]); $8 = sprintf("%.0f", $8 + dn[$1]); print }
  ' "${tmp}" "${USERS_DB}" > "${new}"
  chmod 600 "${new}"
  mv -f "${new}" "${USERS_DB}"
  rm -f "${tmp}"
}

# Monthly reset (TRAFFIC_RESET_DAY) and quota enforcement. Returns 0 when
# the set of enabled users changed, 1 otherwise, and lists the names in
# USERS_NEWLY_ENABLED / USERS_NEWLY_DISABLED (space-separated).
_users_reconcile() {
  USERS_NEWLY_ENABLED=""
  USERS_NEWLY_DISABLED=""
  _users_db_exists || return 1
  local before after day period last n
  before="$(users_enabled_extra | cut -f1)"

  day="$(load_kv_file_var "${USERS_ENV_FILE}" TRAFFIC_RESET_DAY 2>/dev/null || true)"
  if printf '%s' "${day}" | grep -Eq '^[1-9][0-9]?$'; then
    period="$(date +%Y-%m)"
    last="$(load_kv_file_var "${USERS_ENV_FILE}" LAST_RESET_PERIOD 2>/dev/null || true)"
    if [ "$(date +%-d)" -ge "${day}" ] && [ "${last}" != "${period}" ]; then
      echo "Monthly traffic reset (day ${day})."
      _users_rewrite '{ $7 = 0; $8 = 0; print }'
      _users_env_set LAST_RESET_PERIOD "${period}"
    fi
  fi

  # Disable users over quota; re-enable quota-disabled users back under it.
  _users_rewrite '
    $4 == "user" && $5 == "1" && $6 > 0 && $7 + $8 >= $6 { $5 = 0; $9 = "quota" }
    $4 == "user" && $5 == "0" && $9 == "quota" && ($6 == 0 || $7 + $8 < $6) { $5 = 1; $9 = "-" }
    { print }'

  after="$(users_enabled_extra | cut -f1)"
  for n in ${after}; do
    printf '%s\n' "${before}" | grep -qxF "${n}" || USERS_NEWLY_ENABLED="${USERS_NEWLY_ENABLED:+${USERS_NEWLY_ENABLED} }${n}"
  done
  for n in ${before}; do
    printf '%s\n' "${after}" | grep -qxF "${n}" || USERS_NEWLY_DISABLED="${USERS_NEWLY_DISABLED:+${USERS_NEWLY_DISABLED} }${n}"
  done
  [ -n "${USERS_NEWLY_ENABLED}${USERS_NEWLY_DISABLED}" ]
}

# Apply what _users_reconcile changed. A quota cutoff restarts Xray: removing
# a user through the API only blocks new connections, while a restart also
# ends the ones already open, so the cutoff is immediate. Users coming back
# (quota raised, counters reset) are added live without a restart.
_users_apply_reconcile() {
  if [ -n "${USERS_NEWLY_DISABLED:-}" ]; then
    echo "Quota reached: ${USERS_NEWLY_DISABLED}. Restarting Xray so the cutoff is immediate."
    users_apply_xray
  elif [ -n "${USERS_NEWLY_ENABLED:-}" ]; then
    # shellcheck disable=SC2086
    users_apply_live add ${USERS_NEWLY_ENABLED}
  fi
}

_users_env_set() {
  local key="$1" value="$2" day last
  day="$(load_kv_file_var "${USERS_ENV_FILE}" TRAFFIC_RESET_DAY 2>/dev/null || true)"
  last="$(load_kv_file_var "${USERS_ENV_FILE}" LAST_RESET_PERIOD 2>/dev/null || true)"
  case "${key}" in
    TRAFFIC_RESET_DAY) day="${value}" ;;
    LAST_RESET_PERIOD) last="${value}" ;;
  esac
  write_kv_env_file "${USERS_ENV_FILE}" TRAFFIC_RESET_DAY "${day:-0}" LAST_RESET_PERIOD "${last}"
}

_users_load_runtime() {
  load_existing_reality_credentials_for_healthcheck
  if [ -n "${UPSTREAM_ENV_FILE:-}" ]; then
    _load_saved_upstream
    _apply_upstream_defaults
  fi
  # User commands and the traffic timer do not re-detect the public IP, so
  # an unpinned LISTEN_ADDRESS would fall back to 0.0.0.0 and take an
  # IPv6-only node offline. Keep the address the live config listens on
  # (install / the health check chose it from the detected address family).
  local live_listen=""
  if [ -r "${XRAY_CONFIG}" ] && command -v jq >/dev/null 2>&1; then
    live_listen="$(jq -r --arg t "${XRAY_INBOUND_TAG}" \
      '.inbounds[]? | select(.tag == $t) | .listen // empty' "${XRAY_CONFIG}" 2>/dev/null || true)"
  fi
  if [ -n "${live_listen}" ]; then
    LISTEN_ADDRESS="${live_listen}"
  fi
}

# Rewrite the Xray config with the current user set and restart Xray.
# Counters are collected first because a restart zeroes them. Everyone
# connected drops for a moment and reconnects automatically.
users_apply_xray() {
  _users_collect_stats
  _users_load_runtime
  echo "Restarting Xray to apply user changes (connected clients reconnect automatically)..."
  restart_xray_with_current_reality_target
}

# users_apply_live add|remove|rotate NAME...
# Rewrite the Xray config file (so the change survives restarts), then add or
# remove the users on the running Xray through its HandlerService API. Other
# users' connections are untouched. A removed user cannot open new
# connections; connections they already have stay up until they close.
# Falls back to a restart when the API is unavailable or refuses.
users_apply_live() {
  local action="$1" out
  shift
  _users_load_runtime
  validate_reality_inputs
  "${XRAY_CONFIG_WRITER:-write_xray_config}"
  if ! out="$("${XRAY_BIN}" run -test -config "${XRAY_CONFIG}" 2>&1)"; then
    printf '%s\n' "${out}" >&2
    echo "Error: the generated Xray config failed validation." >&2
    exit 1
  fi

  if _users_api "${action}" "$@"; then
    echo "Applied to the running Xray without a restart."
    return 0
  fi
  echo "Could not apply the change through the Xray API; restarting Xray instead."
  _users_collect_stats
  restart_xray_with_current_reality_target
}

# Add / remove users on the running Xray. Returns non-zero on any failure.
_users_api() {
  local action="$1" name tmp out rc=0
  shift
  is_true "${ENABLE_TRAFFIC_STATS:-true}" || return 1
  systemctl is-active --quiet "${XRAY_SERVICE}" || return 1
  case "${action}" in
    add)
      for name in "$@"; do
        users_get "${name}" || return 1
        tmp="$(mktemp)"
        # Only the inbound tag, protocol and the user matter to `adu`.
        printf '{"inbounds":[{"tag":"%s","port":%s,"protocol":"vless","settings":{"decryption":"none","clients":[{"id":"%s","flow":"%s","email":"%s@raylink"}]}}]}\n' \
          "${XRAY_INBOUND_TAG}" "${PORT}" "${U_UUID}" "${FLOW}" "${U_NAME}" > "${tmp}"
        out="$("${XRAY_BIN}" api adu --server="${XRAY_API_LISTEN}" "${tmp}" 2>&1)" || rc=1
        # Treat a reported error as failure even if the exit code is 0.
        printf '%s' "${out}" | grep -qiE 'error|fail' && rc=1
        rm -f "${tmp}"
        [ "${rc}" -eq 0 ] || return 1
      done
      ;;
    remove)
      local -a emails=()
      for name in "$@"; do emails+=("${name}@raylink"); done
      out="$("${XRAY_BIN}" api rmu --server="${XRAY_API_LISTEN}" -tag="${XRAY_INBOUND_TAG}" "${emails[@]}" 2>&1)" || return 1
      if printf '%s' "${out}" | grep -qiE 'error|fail'; then return 1; fi
      ;;
    rotate)
      # Same email, new UUID: drop the old identity, add the new one.
      _users_api remove "$@" && _users_api add "$@" || return 1
      ;;
    *) return 1 ;;
  esac
}

# ------------------------------------------------------------- commands ----

users_usage() {
  cat <<USAGE
Usage: sudo raylink user <command> [args]

  list                       All users, status and traffic (default)
  show NAME                  A user's subscription / VLESS links and traffic
  add NAME [--quota SIZE]    Add a user with their own UUID and link
  del NAME                   Delete a user (their link stops working)
  primary NAME               Make NAME the primary user (the node's main link)
  rotate NAME [--disconnect] New UUID and link for NAME; the old ones stop working
  quota NAME SIZE|0          Set a traffic quota (e.g. 100G, 1.5T; 0 = unlimited)
  reset NAME|--all           Zero traffic counters (re-enables quota-disabled users)
  disable NAME / enable NAME Turn a user off / back on
  reset-day DAY|0            Reset all counters monthly on DAY (1-28); 0 = never
  sync                       Collect traffic and apply quotas (run by a timer)

SIZE uses binary units: K, M, G, T (e.g. 500M, 100G). The primary user has
no quota and cannot be disabled; make another user primary first.
USAGE
}

_users_require() {
  if ! users_get "$1"; then
    echo "Error: no such user: $1 (see: sudo raylink user list)" >&2
    exit 1
  fi
}

_users_not_primary() {
  if [ "${U_ROLE}" = primary ]; then
    echo "Error: ${U_NAME} is the primary user; $1. Make another user primary first." >&2
    exit 1
  fi
}

users_print_links() {
  _users_require "$1"
  local sub_uni primary_token primary_uuid vless
  if [ -f "${SUB_ENV_FILE}" ] && is_true "${ENABLE_SUBSCRIPTION:-false}"; then
    sub_uni="$(load_kv_file_var "${SUB_ENV_FILE}" SUBSCRIPTION_URL_UNIVERSAL)"
    primary_token="$(load_kv_file_var "${SUB_ENV_FILE}" SUB_TOKEN)"
    if [ -n "${sub_uni}" ] && [ -n "${primary_token}" ] && [ "${U_TOKEN}" != "-" ]; then
      echo "Universal Subscription URL:"
      echo "    ${sub_uni//${primary_token}/${U_TOKEN}}"
      echo "Clash Subscription URL:"
      echo "    ${sub_uni//${primary_token}/${U_TOKEN}}/clash.yaml"
    fi
  fi
  primary_uuid="$(load_kv_file_var "${REALITY_ENV_FILE}" UUID)"
  if [ -f "${VLESS_FILE}" ] && [ -n "${primary_uuid}" ]; then
    vless="$(head -n 1 "${VLESS_FILE}")"
    echo "Direct VLESS Link:"
    echo "    ${vless//${primary_uuid}/${U_UUID}}"
  fi
}

users_cmd_list() {
  _users_collect_stats
  printf '%-20s %-8s %-16s %s\n' NAME ROLE STATUS "USED / QUOTA"
  local name uuid token role enabled quota up down reason status quota_s
  while IFS=$'\t' read -r name uuid token role enabled quota up down reason; do
    case "${name}" in '#'*|'') continue ;; esac
    if [ "${enabled}" = 1 ]; then status=active; else status="disabled(${reason})"; fi
    if [ "${quota}" = 0 ]; then quota_s=unlimited; else quota_s="$(_users_fmt_bytes "${quota}")"; fi
    printf '%-20s %-8s %-16s %s / %s\n' "${name}" "${role}" "${status}" \
      "$(_users_fmt_bytes "$(awk -v a="${up}" -v b="${down}" 'BEGIN { printf "%.0f", a + b }')")" "${quota_s}"
  done < "${USERS_DB}"
}

users_cmd_show() {
  [ -n "${1:-}" ] || { users_usage >&2; exit 1; }
  _users_collect_stats
  _users_require "$1"
  echo "User:      ${U_NAME} (${U_ROLE})"
  if [ "${U_ENABLED}" = 1 ]; then echo "Status:    active"; else echo "Status:    disabled (${U_REASON})"; fi
  echo "Upload:    $(_users_fmt_bytes "${U_UP}")"
  echo "Download:  $(_users_fmt_bytes "${U_DOWN}")"
  if [ "${U_QUOTA}" = 0 ]; then echo "Quota:     unlimited"; else echo "Quota:     $(_users_fmt_bytes "${U_QUOTA}")"; fi
  echo ""
  users_print_links "$1"
}

users_cmd_add() {
  local name="${1:-}" quota=0
  [ -n "${name}" ] || { users_usage >&2; exit 1; }
  shift
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --quota)
        quota="$(_users_parse_size "${2:-}")" || { echo "Error: invalid size: ${2:-}" >&2; exit 1; }
        shift 2 ;;
      *) echo "Error: unknown option: $1" >&2; exit 1 ;;
    esac
  done
  if ! _users_valid_name "${name}"; then
    echo "Error: user names use 1-32 characters: A-Z a-z 0-9 _ -" >&2
    exit 1
  fi
  if users_get "${name}"; then
    echo "Error: user ${name} already exists." >&2
    exit 1
  fi

  _users_new_credentials "${name}"
  printf '%s\t%s\t%s\tuser\t1\t%s\t0\t0\t-\n' "${name}" "${NEW_UUID}" "${NEW_TOKEN}" "${quota}" >> "${USERS_DB}"

  users_apply_live add "${name}"
  _users_refresh_subscriptions
  echo ""
  echo "Added user ${name}$( [ "${quota}" != 0 ] && printf ' (quota %s)' "$(_users_fmt_bytes "${quota}")")."
  users_print_links "${name}"
}

users_cmd_del() {
  [ -n "${1:-}" ] || { users_usage >&2; exit 1; }
  _users_require "$1"
  _users_not_primary "the primary user cannot be deleted"
  local was_enabled="${U_ENABLED}" token="${U_TOKEN}"
  _users_rewrite '$1 != n { print }' -v n="$1"
  if validate_subscription_token "${token}"; then
    rm -rf "${SUB_ROOT:?}/sub/${token}"
  fi
  if [ "${was_enabled}" = 1 ]; then
    users_apply_live remove "$1"
  fi
  _users_refresh_subscriptions
  echo "Deleted user $1."
}

users_cmd_primary() {
  [ -n "${1:-}" ] || { users_usage >&2; exit 1; }
  _users_require "$1"
  if [ "${U_ROLE}" = primary ]; then
    echo "${U_NAME} is already the primary user."
    return 0
  fi
  if [ "${U_TOKEN}" = "-" ]; then
    echo "Error: ${U_NAME} has no subscription token." >&2
    exit 1
  fi
  local new="${U_NAME}" new_uuid="${U_UUID}" new_token="${U_TOKEN}" was_enabled="${U_ENABLED}" old
  old="$(users_primary_name)"

  _users_collect_stats
  # The primary user is never limited.
  _users_rewrite '
    $1 == o { $4 = "user" }
    $1 == n { $4 = "primary"; $5 = 1; $6 = 0; $9 = "-" }
    { print }' -v o="${old}" -v n="${new}"
  set_kv_file_var "${REALITY_ENV_FILE}" UUID "${new_uuid}"
  if [ -f "${SUB_ENV_FILE}" ]; then
    set_kv_file_var "${SUB_ENV_FILE}" SUB_TOKEN "${new_token}"
  fi

  # Swapping roles keeps the same set of users in Xray (emails do not depend
  # on the role), so only a previously disabled new primary must be added.
  # Then rebuild every output from the saved files, as the health check does.
  UUID=""
  SUB_TOKEN=""
  if [ "${was_enabled}" = 1 ]; then
    users_apply_live add
  else
    users_apply_live add "${new}"
  fi
  RAYLINK_MODE="health"
  "${HEALTHCHECK_RUNNER:-run_healthcheck_mode}"
  echo ""
  echo "Primary user is now ${new} (${old} is a regular user and keeps its own link)."
  users_print_links "${new}"
}

# rotate NAME [--disconnect]: new UUID and subscription token for one user
# (the primary user included), e.g. after their link leaked. The old link
# and UUID stop working; traffic history, quota and everyone else are kept.
# The REALITY keys are shared and are not a credential on their own, so
# they stay unchanged.
users_cmd_rotate() {
  local name="${1:-}" disconnect=false
  [ -n "${name}" ] || { users_usage >&2; exit 1; }
  shift
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --disconnect) disconnect=true; shift ;;
      *) echo "Error: unknown option: $1" >&2; exit 1 ;;
    esac
  done
  _users_require "${name}"
  local role="${U_ROLE}" enabled="${U_ENABLED}" old_token="${U_TOKEN}" new_token
  _users_new_credentials "${name}"
  new_token="-"
  validate_subscription_token "${old_token}" && new_token="${NEW_TOKEN}"

  _users_collect_stats
  _users_rewrite '$1 == n { $2 = u; $3 = t } { print }' -v n="${name}" -v u="${NEW_UUID}" -v t="${new_token}"
  if validate_subscription_token "${old_token}"; then
    rm -rf "${SUB_ROOT:?}/sub/${old_token}"
  fi
  if [ "${role}" = primary ]; then
    # The primary user's identity lives in reality.env / subscription.env.
    set_kv_file_var "${REALITY_ENV_FILE}" UUID "${NEW_UUID}"
    if [ "${new_token}" != "-" ] && [ -f "${SUB_ENV_FILE}" ]; then
      set_kv_file_var "${SUB_ENV_FILE}" SUB_TOKEN "${new_token}"
    fi
    UUID=""
    SUB_TOKEN=""
  fi

  if [ "${enabled}" = 1 ]; then
    if [ "${disconnect}" = true ]; then
      # A restart also ends connections opened with the old UUID.
      users_apply_xray
    else
      users_apply_live rotate "${name}"
    fi
  fi

  if [ "${role}" = primary ]; then
    # New primary UUID: regenerate every output (and the extra users' files
    # derived from it), as the health check does.
    RAYLINK_MODE="health"
    "${HEALTHCHECK_RUNNER:-run_healthcheck_mode}"
  else
    _users_refresh_subscriptions
  fi

  echo ""
  echo "Rotated ${name}: the old link and UUID no longer work."
  if [ "${enabled}" = 1 ] && [ "${disconnect}" != true ]; then
    echo "Connections already open with the old UUID stay up until they close;"
    echo "add --disconnect to end them now (restarts Xray; everyone reconnects automatically)."
  fi
  users_print_links "${name}"
}

users_cmd_quota() {
  [ -n "${1:-}" ] && [ -n "${2:-}" ] || { users_usage >&2; exit 1; }
  _users_require "$1"
  _users_not_primary "it has no quota"
  local bytes
  bytes="$(_users_parse_size "$2")" || { echo "Error: invalid size: $2" >&2; exit 1; }
  _users_collect_stats
  users_set "$1" quota "${bytes}"
  _users_reconcile || true
  _users_apply_reconcile
  _users_refresh_subscriptions
  if [ "${bytes}" = 0 ]; then echo "Quota for $1: unlimited."; else echo "Quota for $1: $(_users_fmt_bytes "${bytes}")."; fi
}

users_cmd_reset() {
  [ -n "${1:-}" ] || { users_usage >&2; exit 1; }
  _users_collect_stats
  if [ "$1" = --all ]; then
    _users_rewrite '{ $7 = 0; $8 = 0; print }'
  else
    _users_require "$1"
    _users_rewrite '$1 == n { $7 = 0; $8 = 0 } { print }' -v n="$1"
  fi
  _users_reconcile || true
  _users_apply_reconcile
  _users_refresh_subscriptions
  echo "Traffic counters reset: $1"
}

users_cmd_enable() {
  [ -n "${1:-}" ] || { users_usage >&2; exit 1; }
  _users_require "$1"
  if [ "${U_ENABLED}" = 1 ]; then
    echo "${U_NAME} is already enabled."
    return 0
  fi
  if [ "${U_QUOTA}" != 0 ] && [ "$(awk -v a="${U_UP}" -v b="${U_DOWN}" -v q="${U_QUOTA}" 'BEGIN { print (a + b >= q) ? 1 : 0 }')" = 1 ]; then
    echo "Error: ${U_NAME} is over quota. Raise it (raylink user quota) or reset the counters (raylink user reset)." >&2
    exit 1
  fi
  _users_rewrite '$1 == n { $5 = 1; $9 = "-" } { print }' -v n="$1"
  users_apply_live add "$1"
  _users_refresh_subscriptions
  echo "Enabled user $1."
}

users_cmd_disable() {
  [ -n "${1:-}" ] || { users_usage >&2; exit 1; }
  _users_require "$1"
  _users_not_primary "it cannot be disabled"
  if [ "${U_ENABLED}" = 0 ]; then
    users_set "$1" reason manual
    echo "${U_NAME} is already disabled."
    return 0
  fi
  _users_rewrite '$1 == n { $5 = 0; $9 = "manual" } { print }' -v n="$1"
  users_apply_live remove "$1"
  _users_refresh_subscriptions
  echo "Disabled user $1."
}

users_cmd_reset_day() {
  local day="${1:-}"
  if ! printf '%s' "${day}" | grep -Eq '^([0-9]|1[0-9]|2[0-8])$'; then
    echo "Error: reset-day takes 1-28, or 0 to turn monthly resets off." >&2
    exit 1
  fi
  day=$((10#${day}))
  _users_env_set TRAFFIC_RESET_DAY "${day}"
  if [ "${day}" = 0 ]; then
    echo "Monthly traffic reset turned off."
    return 0
  fi
  # Start counting from the next reset day rather than wiping counters now.
  if [ "$(date +%-d)" -ge "${day}" ]; then
    _users_env_set LAST_RESET_PERIOD "$(date +%Y-%m)"
  fi
  echo "Traffic counters will reset on day ${day} of every month."
}

# Timer entry point.
users_cmd_sync() {
  _users_collect_stats
  _users_reconcile || true
  _users_apply_reconcile
  _users_refresh_subscriptions
}

run_user_command() {
  require_root
  if [ ! -f "${REALITY_ENV_FILE}" ]; then
    echo "Error: no ${NODE_ROLE:-node} installed here (${REALITY_ENV_FILE} missing)." >&2
    exit 1
  fi
  # User changes re-render the Xray config from the saved node settings.
  # Nodes installed before that file was always written (health check timer
  # disabled) do not have it; rendering from defaults would reset a custom
  # PORT, TFO, node name... So require one re-run first.
  if [ ! -f "${HEALTHCHECK_ENV_FILE}" ]; then
    echo "Error: saved node settings not found (${HEALTHCHECK_ENV_FILE})." >&2
    echo "Re-run the installer once to save them (your settings and links are kept):" >&2
    echo "  sudo raylink ${RAYLINK_COMMAND:-exit}   (with the same environment variables as before)" >&2
    exit 1
  fi
  UUID="$(load_kv_file_var "${REALITY_ENV_FILE}" UUID)"
  SUB_TOKEN="$(load_kv_file_var "${SUB_ENV_FILE}" SUB_TOKEN 2>/dev/null || true)"
  users_lock
  users_init_store

  local cmd="${1:-list}"
  shift || true
  case "${cmd}" in
    list|ls)                users_cmd_list ;;
    show|info)              users_cmd_show "$@" ;;
    add)                    users_cmd_add "$@" ;;
    del|delete|rm|remove)   users_cmd_del "$@" ;;
    primary|set-primary)    users_cmd_primary "$@" ;;
    rotate)                 users_cmd_rotate "$@" ;;
    quota)                  users_cmd_quota "$@" ;;
    reset)                  users_cmd_reset "$@" ;;
    enable)                 users_cmd_enable "$@" ;;
    disable)                users_cmd_disable "$@" ;;
    reset-day)              users_cmd_reset_day "$@" ;;
    sync)                   users_cmd_sync ;;
    help|-h|--help)         users_usage ;;
    *)
      echo "Unknown user command: ${cmd}" >&2
      users_usage >&2
      exit 1
      ;;
  esac
}

# ----------------------------------------------------------- traffic timer --

install_traffic_timer() {
  if ! is_true "${ENABLE_TRAFFIC_STATS:-true}"; then
    if [ -f "/etc/systemd/system/${TRAFFIC_TIMER_NAME}" ]; then
      systemctl disable --now "${TRAFFIC_TIMER_NAME}" >/dev/null 2>&1 || true
      rm -f "/etc/systemd/system/${TRAFFIC_TIMER_NAME}" "/etc/systemd/system/${TRAFFIC_SERVICE_NAME}"
      systemctl daemon-reload
    fi
    return 0
  fi
  TRAFFIC_EXEC="${RAYLINK_CLI} ${RAYLINK_COMMAND:-exit} user sync"
  render_template "${RAYLINK_TEMPLATES}/systemd/traffic.service.tmpl" \
    NODE_ROLE XRAY_SERVICE HEALTHCHECK_ENV_FILE TRAFFIC_EXEC \
    > "/etc/systemd/system/${TRAFFIC_SERVICE_NAME}"
  render_template "${RAYLINK_TEMPLATES}/systemd/traffic.timer.tmpl" \
    NODE_ROLE TRAFFIC_SERVICE_NAME \
    > "/etc/systemd/system/${TRAFFIC_TIMER_NAME}"
  systemctl daemon-reload
  systemctl enable --now "${TRAFFIC_TIMER_NAME}" >/dev/null 2>&1 || true
  echo "Traffic accounting timer enabled: ${TRAFFIC_TIMER_NAME} (every 5 min)"
}
