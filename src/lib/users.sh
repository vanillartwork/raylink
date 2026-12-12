#!/usr/bin/env bash
# Users: everyone who can connect to this node, each with their own UUID,
# subscription link, traffic counter and optional quota.
#
# The node itself (reality.env) only holds shared settings: REALITY keys,
# camouflage target, ports. Every user identity lives in the user store, and
# all users are rendered the same way. One user is the "primary" user: that
# is only a pointer to whose links the installer, server-info.txt and
# `raylink info` show. The primary user has no quota and cannot be disabled
# or deleted.
#
# Files (root-only):
#   ${USERS_FILE}  declared state, changed only by install and `raylink user`:
#     { "version": 1, "primary": "main", "reset_day": 0, "last_reset": "",
#       "users": { "main": { "uuid": "...", "token": "...", "enabled": true,
#                            "quota": 0, "created": 1765000000 } } }
#     reset_day:  monthly counter reset day (1-28), 0 = never
#     last_reset: YYYY-MM of the last monthly reset
#     quota:      bytes, 0 = unlimited
#   ${USAGE_FILE}  traffic counters, rewritten by the traffic timer:
#     { "main": { "up": 0, "down": 0 } }
#
# A user's status is derived, never stored:
#   active      the primary user, or enabled and under quota
#   disabled    turned off by hand (`raylink user disable`)
#   over_quota  quota reached (back to active once the quota is raised or the
#               counters are reset)
#
# Every change goes through users_reconcile, which brings Xray, the
# per-user subscription files, the nginx traffic map and the primary user's
# outputs in line with the store.

# ---------------------------------------------------------------- store ----

_users_store_exists() { [ -s "${USERS_FILE:-}" ]; }

# Serialize every writer (install, health check, the traffic timer, user
# commands). Re-entrant within one process; released when the process exits.
users_lock() {
  [ -n "${USERS_LOCKED:-}" ] && return 0
  command -v flock >/dev/null 2>&1 || return 0
  mkdir -p "$(dirname "${USERS_FILE}")"
  exec 9>"$(dirname "${USERS_FILE}")/users.lock"
  if ! flock -w 120 9; then
    echo "Error: another RayLink user operation is still running." >&2
    exit 1
  fi
  USERS_LOCKED=1
}

# _json_update FILE FILTER [jq args...]: rewrite FILE through jq, atomically.
_json_update() {
  local file="$1" filter="$2" tmp
  shift 2
  tmp="$(mktemp "${file}.XXXXXX")"
  if ! jq "$@" "${filter}" "${file}" > "${tmp}"; then
    rm -f "${tmp}"
    echo "Error: failed to update ${file}." >&2
    exit 1
  fi
  chmod 600 "${tmp}"
  mv -f "${tmp}" "${file}"
}

_users_update() { _json_update "${USERS_FILE}" "$@"; }

_usage_update() {
  if [ ! -s "${USAGE_FILE}" ]; then
    printf '{}\n' > "${USAGE_FILE}"
    chmod 600 "${USAGE_FILE}"
  fi
  _json_update "${USAGE_FILE}" "$@"
}

# One tab-separated row per user, primary first:
#   name  uuid  token  status  quota  up  down  is_primary
# Every field is non-empty (bash `read` collapses consecutive tabs).
users_table() {
  _users_store_exists || return 0
  local usage='{}'
  if [ -s "${USAGE_FILE:-}" ]; then
    usage="$(cat "${USAGE_FILE}")"
  fi
  jq -r --argjson u "${usage}" '
    .primary as $p
    | (.users | to_entries) as $all
    | ([$all[] | select(.key == $p)] + [$all[] | select(.key != $p)])[]
    | .key as $n | .value as $v
    | ($u[$n].up // 0) as $up | ($u[$n].down // 0) as $down
    | (if $n == $p then "active"
       elif ($v.enabled | not) then "disabled"
       elif (($v.quota // 0) > 0 and ($up + $down) >= $v.quota) then "over_quota"
       else "active" end) as $st
    | [$n, $v.uuid, $v.token, $st, ($v.quota // 0), $up, $down, (if $n == $p then 1 else 0 end)]
    | map(tostring) | @tsv
  ' "${USERS_FILE}"
}

users_primary_name() {
  _users_store_exists || return 1
  jq -r '.primary' "${USERS_FILE}"
}

# users_get NAME: sets U_NAME U_UUID U_TOKEN U_STATUS U_QUOTA U_UP U_DOWN U_PRIMARY.
users_get() {
  local line
  line="$(users_table | awk -F'\t' -v n="$1" '$1 == n { print; exit }')"
  [ -n "${line}" ] || return 1
  IFS=$'\t' read -r U_NAME U_UUID U_TOKEN U_STATUS U_QUOTA U_UP U_DOWN U_PRIMARY <<< "${line}"
}

# users_field NAME FIELD: one stored field (uuid, token, enabled, quota).
users_field() {
  jq -r --arg n "$1" --arg f "$2" '.users[$n][$f] // empty' "${USERS_FILE}"
}

# ------------------------------------------------- create / migrate ----

# Create the store on first use. The first user takes the node's existing
# identity, so links that already work keep working:
#   UUID:  $1 (UUID given this run) > UUID saved in reality.env > new
#   token: SUB_TOKEN saved in subscription.env > new
# A store from the earlier tab-separated format (users.db) is converted.
users_ensure_store() {
  _users_store_exists && return 0
  users_lock
  _users_store_exists && return 0
  mkdir -p "$(dirname "${USERS_FILE}")"

  if [ -s "${USERS_DB:-}" ]; then
    _users_migrate_tsv
    return 0
  fi

  local name="${PRIMARY_USER_NAME:-main}" uuid="${1:-}" token=""
  [ -n "${uuid}" ] || uuid="$(load_kv_file_var "${REALITY_ENV_FILE}" UUID 2>/dev/null || true)"
  if [ -f "${SUB_ENV_FILE}" ]; then
    token="$(load_kv_file_var "${SUB_ENV_FILE}" SUB_TOKEN 2>/dev/null || true)"
  fi
  _users_new_credentials "${name}"
  [ -n "${uuid}" ] || uuid="${NEW_UUID}"
  validate_subscription_token "${token}" || token="${NEW_TOKEN}"

  jq -n --arg n "${name}" --arg u "${uuid}" --arg t "${token}" --argjson now "$(date +%s)" '
    { version: 1, primary: $n, reset_day: 0, last_reset: "",
      users: { ($n): { uuid: $u, token: $t, enabled: true, quota: 0, created: $now } } }
  ' > "${USERS_FILE}"
  chmod 600 "${USERS_FILE}"
  if [ ! -s "${USAGE_FILE}" ]; then
    printf '{}\n' > "${USAGE_FILE}"
    chmod 600 "${USAGE_FILE}"
  fi
}

# users.db rows: name uuid token role enabled quota up down reason
_users_migrate_tsv() {
  local day last now
  day="$(load_kv_file_var "${USERS_ENV_FILE}" TRAFFIC_RESET_DAY 2>/dev/null || true)"
  last="$(load_kv_file_var "${USERS_ENV_FILE}" LAST_RESET_PERIOD 2>/dev/null || true)"
  now="$(date +%s)"
  jq -Rn --arg rd "${day:-0}" --arg lr "${last}" --argjson now "${now}" '
    [inputs | select(startswith("#") | not) | split("\t") | select(length >= 9)] as $rows
    | { version: 1,
        primary: ([$rows[] | select(.[3] == "primary") | .[0]][0] // "main"),
        reset_day: ($rd | tonumber? // 0),
        last_reset: $lr,
        users: (reduce $rows[] as $r ({};
          .[$r[0]] = { uuid: $r[1], token: $r[2],
                       enabled: (($r[4] == "1") or ($r[8] != "manual")),
                       quota: ($r[5] | tonumber), created: $now })) }
  ' < "${USERS_DB}" > "${USERS_FILE}"
  jq -Rn '
    [inputs | select(startswith("#") | not) | split("\t") | select(length >= 9)]
    | reduce .[] as $r ({}; .[$r[0]] = { up: ($r[6] | tonumber), down: ($r[7] | tonumber) })
  ' < "${USERS_DB}" > "${USAGE_FILE}"
  chmod 600 "${USERS_FILE}" "${USAGE_FILE}"

  # The old format allowed "-" for a primary user without a token.
  local p
  p="$(users_primary_name)"
  if ! validate_subscription_token "$(users_field "${p}" token)"; then
    _users_new_credentials "${p}"
    _users_update '.users[$n].token = $t' --arg n "${p}" --arg t "${NEW_TOKEN}"
  fi
  mv -f "${USERS_DB}" "${USERS_DB}.migrated"
  echo "Converted ${USERS_DB} to ${USERS_FILE}."
}

# Install-time inputs that target the primary user: UUID=..., SUB_TOKEN=...,
# RESET_SUB_TOKEN=true. ($1 = UUID given this run, $2 = SUB_TOKEN given.)
users_apply_install_inputs() {
  local p
  p="$(users_primary_name)"
  if [ -n "${1:-}" ]; then
    _users_update '.users[$n].uuid = $u' --arg n "${p}" --arg u "$1"
  fi
  if [ -n "${2:-}" ]; then
    if ! validate_subscription_token "$2"; then
      echo "Invalid SUB_TOKEN. Use 24-128 characters: A-Z, a-z, 0-9, underscore, hyphen." >&2
      exit 1
    fi
    _users_update '.users[$n].token = $t' --arg n "${p}" --arg t "$2"
  elif is_true "${RESET_SUB_TOKEN:-false}"; then
    _users_new_credentials "${p}"
    _users_update '.users[$n].token = $t' --arg n "${p}" --arg t "${NEW_TOKEN}"
    echo "Subscription token of the primary user (${p}) regenerated."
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

# Fresh UUID + subscription token in NEW_UUID / NEW_TOKEN; never empty.
_users_new_credentials() {
  NEW_UUID="$(_users_new_uuid 2>/dev/null | tr -d ' \r\n\t' || true)"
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

# ---------------------------------------------------------- node state ----

# Everything rendering needs, without re-detecting the public IP: node keys
# (reality.env), the primary user's UUID, the upstream (relay), and the
# client-facing host / listen address / DNS profile the last install or
# health check detected (runtime.env).
_users_load_runtime() {
  # Always re-read: a command may just have changed the primary user.
  UUID=""
  load_existing_reality_credentials_for_healthcheck
  if [ -n "${UPSTREAM_ENV_FILE:-}" ]; then
    _load_saved_upstream
    _apply_upstream_defaults
  fi
  load_runtime_env
  if [ -f "${SUB_ENV_FILE}" ]; then
    local v
    v="$(load_kv_file_var "${SUB_ENV_FILE}" SUB_PORT)"; [ -n "${v}" ] && SUB_PORT="${v}"
    v="$(load_kv_file_var "${SUB_ENV_FILE}" SUB_TLS)"; [ -n "${v}" ] && SUB_TLS="${v}"
    SUB_TLS_IDENTIFIER="$(load_kv_file_var "${SUB_ENV_FILE}" SUB_TLS_IDENTIFIER)"
  fi
  SUB_TOKEN="$(users_field "$(users_primary_name)" token)"
}

# ------------------------------------------------------- traffic & quota ----

# Add Xray's per-user counters to usage.json and zero them in Xray.
_users_collect_stats() {
  is_true "${ENABLE_TRAFFIC_STATS:-true}" || return 0
  _users_store_exists || return 0
  [ -x "${XRAY_BIN}" ] || return 0
  systemctl is-active --quiet "${XRAY_SERVICE}" || return 0
  users_lock

  local raw deltas
  if ! raw="$("${XRAY_BIN}" api statsquery --server="${XRAY_API_LISTEN}" -pattern 'user>>>' -reset 2>/dev/null)"; then
    echo "Warning: could not read traffic stats from Xray at ${XRAY_API_LISTEN}." >&2
    return 0
  fi
  # Stat names look like: user>>>NAME@raylink>>>traffic>>>uplink
  deltas="$(printf '%s' "${raw}" | jq -c '
    [ .stat[]? | (.name | split(">>>")) as $p
      | select($p[0] == "user" and ($p[1] | endswith("@raylink")))
      | { n: ($p[1] | sub("@raylink$"; "")),
          k: (if $p[3] == "uplink" then "up" else "down" end),
          v: ((.value // 0) | tonumber) } ]
    | reduce .[] as $s ({}; .[$s.n][$s.k] += $s.v)
  ' 2>/dev/null || true)"
  case "${deltas}" in ''|'{}') return 0 ;; esac
  _usage_update '
    reduce ($d | to_entries[]) as $e (.;
      .[$e.key].up = ((.[$e.key].up // 0) + ($e.value.up // 0))
      | .[$e.key].down = ((.[$e.key].down // 0) + ($e.value.down // 0)))
  ' --argjson d "${deltas}"
}

# Zero every counter once a month on reset_day.
_users_monthly_reset() {
  local day last period
  day="$(jq -r '.reset_day // 0' "${USERS_FILE}")"
  [ "${day}" -gt 0 ] 2>/dev/null || return 0
  period="$(date +%Y-%m)"
  last="$(jq -r '.last_reset // ""' "${USERS_FILE}")"
  if [ "$(date +%-d)" -ge "${day}" ] && [ "${last}" != "${period}" ]; then
    echo "Monthly traffic reset (day ${day})."
    _usage_update 'map_values({ up: 0, down: 0 })'
    _users_update '.last_reset = $p' --arg p "${period}"
  fi
}

# --------------------------------------------------------------- render ----

# Every user's subscription files under SUB_ROOT/sub/<token>/, rendered the
# same way; directories of tokens no longer in the store (deleted or rotated
# users) are removed; the nginx traffic map is rewritten (nginx reloaded only
# when it changed).
users_render_outputs() {
  is_true "${ENABLE_SUBSCRIPTION:-false}" || return 0
  _users_store_exists || return 0
  users_lock

  local rows name uuid token tokens=" " d b
  rows="$(users_table)"
  if [ -z "${rows}" ]; then
    echo "Warning: no users in ${USERS_FILE}; subscription files left untouched." >&2
    return 0
  fi
  mkdir -p "${SUB_ROOT}/sub"
  chmod 755 "${SUB_ROOT}" "${SUB_ROOT}/sub"

  while IFS=$'\t' read -r name uuid token _; do
    validate_subscription_token "${token}" || continue
    render_user_subscription_files "${uuid}" "${SUB_ROOT}/sub/${token}"
    tokens+="${token} "
  done <<< "${rows}"

  for d in "${SUB_ROOT}/sub"/*; do
    [ -d "${d}" ] || continue
    b="$(basename "${d}")"
    validate_subscription_token "${b}" || continue
    case "${tokens}" in
      *" ${b} "*) ;;
      *) rm -rf "${SUB_ROOT:?}/sub/${b}" ;;
    esac
  done

  write_users_userinfo_map
  if [ "${USERS_USERINFO_CHANGED}" = true ]; then
    _users_reload_nginx || true
  fi
}

# nginx map: subscription path -> "subscription-userinfo" header value, so
# clients show used (and total, when there is a quota) traffic. Sets
# USERS_USERINFO_CHANGED=true when the file content changed.
write_users_userinfo_map() {
  USERS_USERINFO_CHANGED=false
  is_true "${ENABLE_SUBSCRIPTION:-false}" || return 0
  local tmp name token quota up down
  tmp="$(mktemp)"
  {
    echo "# Managed by RayLink: per-user traffic for the subscription-userinfo header."
    echo "map \$uri \$${SUB_LIMIT_ZONE}_userinfo {"
    echo '    default "";'
    while IFS=$'\t' read -r name _ token _ quota up down _; do
      [ -n "${name}" ] || continue
      validate_subscription_token "${token}" || continue
      if [ "${quota}" -gt 0 ] 2>/dev/null; then
        printf '    ~^/sub/%s(/|$) "upload=%s; download=%s; total=%s";\n' "${token}" "${up}" "${down}" "${quota}"
      else
        printf '    ~^/sub/%s(/|$) "upload=%s; download=%s";\n' "${token}" "${up}" "${down}"
      fi
    done <<< "$(users_table)"
    echo "}"
  } > "${tmp}"
  mkdir -p "$(dirname "${SUB_USERINFO_FILE}")"
  if [ ! -f "${SUB_USERINFO_FILE}" ] || ! cmp -s "${tmp}" "${SUB_USERINFO_FILE}"; then
    install -m 644 "${tmp}" "${SUB_USERINFO_FILE}"
    USERS_USERINFO_CHANGED=true
  fi
  rm -f "${tmp}"
}

# ------------------------------------------------------------ reconcile ----

# Bring Xray, every user's subscription files, the nginx traffic map and the
# primary user's outputs in line with the store. Commands only change the
# store and then call this. --restart forces an Xray restart (ends every
# open connection).
users_reconcile() {
  local force_restart=false
  [ "${1:-}" = --restart ] && force_restart=true
  _users_load_runtime
  _users_monthly_reset
  _users_reconcile_xray "${force_restart}"
  users_render_outputs
  refresh_primary_outputs
}

# Clients ("email<TAB>id") of the client-facing inbound in an Xray config.
_users_config_clients() {
  jq -r --arg t "${XRAY_INBOUND_TAG}" \
    '.inbounds[]? | select(.tag == $t) | .settings.clients[]? | "\(.email // "")\t\(.id)"' "$1" 2>/dev/null | sort
}

# Everything except the client list, for spotting non-user changes.
_users_config_rest() {
  jq -S --arg t "${XRAY_INBOUND_TAG}" \
    '(.inbounds[]? | select(.tag == $t) | .settings.clients) |= []' "$1" 2>/dev/null
}

_users_install_config() {
  cp "$1" "${XRAY_CONFIG}"
  chown root:"${XRAY_SERVICE_GROUP}" "${XRAY_CONFIG}" 2>/dev/null || true
  chmod 640 "${XRAY_CONFIG}"
}

_users_restart_xray() {
  _users_collect_stats
  systemctl restart "${XRAY_SERVICE}"
  sleep 1
  if ! systemctl is-active --quiet "${XRAY_SERVICE}"; then
    echo "Error: Xray failed to start." >&2
    journalctl -u "${XRAY_SERVICE}" -n 40 --no-pager >&2 || true
    exit 1
  fi
}

# Render the Xray config from the store and apply the difference to the
# running Xray: users added, removed or re-keyed go through the API, so
# nobody else is disconnected (a removed user's open connections end on
# their own). A restart is used when it must end open connections (quota
# reached, --disconnect), when something other than the user list changed,
# or when the API is unavailable.
_users_reconcile_xray() {
  local force_restart="$1" new out old_clients new_clients line email name reason=""
  local -a removed=() added=()
  validate_reality_inputs
  new="$(mktemp)"
  "${XRAY_CONFIG_RENDERER:-render_exit_xray_config}" "${new}"
  if ! out="$("${XRAY_BIN}" run -test -config "${new}" 2>&1)"; then
    printf '%s\n' "${out}" >&2
    rm -f "${new}"
    echo "Error: the generated Xray config failed validation; nothing was changed." >&2
    exit 1
  fi

  if [ ! -f "${XRAY_CONFIG}" ] || ! systemctl is-active --quiet "${XRAY_SERVICE}"; then
    _users_install_config "${new}"
    rm -f "${new}"
    echo "Starting Xray with the updated user list..."
    _users_restart_xray
    return 0
  fi
  if cmp -s "${new}" "${XRAY_CONFIG}" && [ "${force_restart}" != true ]; then
    rm -f "${new}"
    return 0
  fi

  old_clients="$(_users_config_clients "${XRAY_CONFIG}")"
  new_clients="$(_users_config_clients "${new}")"
  while IFS= read -r line; do
    [ -n "${line}" ] || continue
    printf '%s\n' "${new_clients}" | grep -qxF "${line}" || removed+=("${line%%$'\t'*}")
  done <<< "${old_clients}"
  while IFS= read -r line; do
    [ -n "${line}" ] || continue
    printf '%s\n' "${old_clients}" | grep -qxF "${line}" || added+=("${line%%$'\t'*}")
  done <<< "${new_clients}"

  if [ "${force_restart}" = true ]; then
    reason="requested (--disconnect)"
  elif [ "$(_users_config_rest "${new}")" != "$(_users_config_rest "${XRAY_CONFIG}")" ]; then
    reason="node settings changed"
  else
    for email in "${removed[@]}"; do
      name="${email%@raylink}"
      if users_get "${name}" && [ "${U_STATUS}" = over_quota ]; then
        reason="quota reached: ${name}"
        break
      fi
    done
  fi

  _users_install_config "${new}"
  rm -f "${new}"

  if [ -n "${reason}" ]; then
    echo "Restarting Xray (${reason}); connected clients reconnect automatically..."
    _users_restart_xray
    return 0
  fi
  # Same users, only their order changed (e.g. a new primary user).
  if [ "${#removed[@]}" -eq 0 ] && [ "${#added[@]}" -eq 0 ]; then
    return 0
  fi
  if { [ "${#removed[@]}" -eq 0 ] || _users_api remove "${removed[@]%@raylink}"; } \
     && { [ "${#added[@]}" -eq 0 ] || _users_api add "${added[@]%@raylink}"; }; then
    echo "Applied to the running Xray without a restart."
    return 0
  fi
  echo "Could not apply the change through the Xray API; restarting Xray instead."
  _users_restart_xray
}

# Add / remove users on the running Xray. Returns non-zero on any failure.
_users_api() {
  local action="$1" name tmp out rc=0
  shift
  is_true "${ENABLE_TRAFFIC_STATS:-true}" || return 1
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
  rotate NAME [--disconnect] New UUID and link for NAME; the old ones stop working
  primary NAME               Make NAME the primary user (whose links the node shows)
  quota NAME SIZE|0          Set a traffic quota (e.g. 100G, 1.5T; 0 = unlimited)
  reset NAME|--all           Zero traffic counters
  disable NAME / enable NAME Turn a user off / back on
  reset-day DAY|0            Reset all counters monthly on DAY (1-28); 0 = never
  sync                       Collect traffic and apply quotas (run by a timer)

SIZE uses binary units: K, M, G, T (e.g. 500M, 100G). The primary user has
no quota and cannot be disabled or deleted; make another user primary first.
USAGE
}

_users_require() {
  if ! users_get "$1"; then
    echo "Error: no such user: $1 (see: sudo raylink user list)" >&2
    exit 1
  fi
}

_users_not_primary() {
  if [ "${U_PRIMARY}" = 1 ]; then
    echo "Error: ${U_NAME} is the primary user; $1. Make another user primary first." >&2
    exit 1
  fi
}

_users_status_text() {
  case "$1" in
    active) echo "active" ;;
    disabled) echo "disabled" ;;
    over_quota) echo "over quota" ;;
    *) echo "$1" ;;
  esac
}

users_print_links() {
  _users_require "$1"
  if is_true "${ENABLE_SUBSCRIPTION:-false}" && [ -n "${PUBLIC_URL_HOST:-}" ]; then
    local base="${SUB_SCHEME:-http}://${PUBLIC_URL_HOST}:${SUB_PORT}/sub/${U_TOKEN}"
    echo "Universal Subscription URL:"
    echo "    ${base}"
    echo "Clash Subscription URL:"
    echo "    ${base}/clash.yaml"
  fi
  echo "Direct VLESS Link:"
  echo "    $(vless_uri_for "${U_UUID}")"
}

users_cmd_list() {
  _users_collect_stats
  printf '%-20s %-8s %-12s %s\n' NAME ROLE STATUS "USED / QUOTA"
  local name uuid token status quota up down primary quota_s
  while IFS=$'\t' read -r name uuid token status quota up down primary; do
    [ -n "${name}" ] || continue
    if [ "${quota}" = 0 ]; then quota_s=unlimited; else quota_s="$(_users_fmt_bytes "${quota}")"; fi
    printf '%-20s %-8s %-12s %s / %s\n' "${name}" "$( [ "${primary}" = 1 ] && echo primary || echo user)" \
      "$(_users_status_text "${status}")" \
      "$(_users_fmt_bytes "$(awk -v a="${up}" -v b="${down}" 'BEGIN { printf "%.0f", a + b }')")" "${quota_s}"
  done <<< "$(users_table)"
}

users_cmd_show() {
  [ -n "${1:-}" ] || { users_usage >&2; exit 1; }
  _users_collect_stats
  _users_require "$1"
  _users_load_runtime
  _users_require "$1"
  echo "User:      ${U_NAME}$( [ "${U_PRIMARY}" = 1 ] && echo ' (primary)')"
  echo "Status:    $(_users_status_text "${U_STATUS}")"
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
  _users_update '.users[$n] = { uuid: $u, token: $t, enabled: true, quota: $q, created: $now }' \
    --arg n "${name}" --arg u "${NEW_UUID}" --arg t "${NEW_TOKEN}" \
    --argjson q "${quota}" --argjson now "$(date +%s)"
  _usage_update '.[$n] = { up: 0, down: 0 }' --arg n "${name}"

  users_reconcile
  echo ""
  echo "Added user ${name}$( [ "${quota}" != 0 ] && printf ' (quota %s)' "$(_users_fmt_bytes "${quota}")")."
  users_print_links "${name}"
}

users_cmd_del() {
  [ -n "${1:-}" ] || { users_usage >&2; exit 1; }
  _users_require "$1"
  _users_not_primary "it cannot be deleted"
  _users_update 'del(.users[$n])' --arg n "$1"
  _usage_update 'del(.[$n])' --arg n "$1"
  users_reconcile
  echo "Deleted user $1."
}

users_cmd_primary() {
  [ -n "${1:-}" ] || { users_usage >&2; exit 1; }
  _users_require "$1"
  if [ "${U_PRIMARY}" = 1 ]; then
    echo "${U_NAME} is already the primary user."
    return 0
  fi
  local old
  old="$(users_primary_name)"
  # The primary user is never limited.
  _users_update '.primary = $n | .users[$n].enabled = true | .users[$n].quota = 0' --arg n "$1"
  users_reconcile
  echo ""
  echo "Primary user is now $1 (${old} is a regular user and keeps its own link)."
  users_print_links "$1"
}

# New UUID and subscription token for one user (the primary user included),
# e.g. after their link leaked. The old link and UUID stop working; traffic
# history, quota and everyone else are kept. The REALITY keys are shared and
# not a credential on their own, so they stay unchanged.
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
  local active=false
  [ "${U_STATUS}" = active ] && active=true
  _users_new_credentials "${name}"
  _users_update '.users[$n].uuid = $u | .users[$n].token = $t' \
    --arg n "${name}" --arg u "${NEW_UUID}" --arg t "${NEW_TOKEN}"

  if [ "${disconnect}" = true ]; then
    users_reconcile --restart
  else
    users_reconcile
  fi
  echo ""
  echo "Rotated ${name}: the old link and UUID no longer work."
  if [ "${active}" = true ] && [ "${disconnect}" != true ]; then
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
  _users_update '.users[$n].quota = $q' --arg n "$1" --argjson q "${bytes}"
  users_reconcile
  if [ "${bytes}" = 0 ]; then echo "Quota for $1: unlimited."; else echo "Quota for $1: $(_users_fmt_bytes "${bytes}")."; fi
}

users_cmd_reset() {
  [ -n "${1:-}" ] || { users_usage >&2; exit 1; }
  _users_collect_stats
  if [ "$1" = --all ]; then
    _usage_update 'map_values({ up: 0, down: 0 })'
  else
    _users_require "$1"
    _usage_update '.[$n] = { up: 0, down: 0 }' --arg n "$1"
  fi
  users_reconcile
  echo "Traffic counters reset: $1"
}

users_cmd_enable() {
  [ -n "${1:-}" ] || { users_usage >&2; exit 1; }
  _users_require "$1"
  if [ "$(users_field "$1" enabled)" = true ]; then
    echo "${U_NAME} is already enabled."
    return 0
  fi
  _users_update '.users[$n].enabled = true' --arg n "$1"
  users_reconcile
  echo "Enabled user $1."
  if users_get "$1" && [ "${U_STATUS}" = over_quota ]; then
    echo "Note: $1 is over quota, so they still cannot connect. Raise the quota"
    echo "(raylink user quota) or reset the counters (raylink user reset)."
  fi
}

users_cmd_disable() {
  [ -n "${1:-}" ] || { users_usage >&2; exit 1; }
  _users_require "$1"
  _users_not_primary "it cannot be disabled"
  if [ "$(users_field "$1" enabled)" = false ]; then
    echo "${U_NAME} is already disabled."
    return 0
  fi
  _users_update '.users[$n].enabled = false' --arg n "$1"
  users_reconcile
  echo "Disabled user $1."
}

users_cmd_reset_day() {
  local day="${1:-}"
  if ! printf '%s' "${day}" | grep -Eq '^([0-9]|1[0-9]|2[0-8])$'; then
    echo "Error: reset-day takes 1-28, or 0 to turn monthly resets off." >&2
    exit 1
  fi
  day=$((10#${day}))
  _users_update '.reset_day = $d' --argjson d "${day}"
  if [ "${day}" = 0 ]; then
    echo "Monthly traffic reset turned off."
    return 0
  fi
  # Start counting from the next reset day rather than wiping counters now.
  if [ "$(date +%-d)" -ge "${day}" ]; then
    _users_update '.last_reset = $p' --arg p "$(date +%Y-%m)"
  fi
  echo "Traffic counters will reset on day ${day} of every month."
}

# Timer entry point.
users_cmd_sync() {
  _users_collect_stats
  users_reconcile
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
  command -v jq >/dev/null 2>&1 || { echo "Error: jq is required (apt-get install -y jq)." >&2; exit 1; }
  users_lock
  # Nodes set up before runtime.env existed: record the detected state once.
  if [ ! -f "${RUNTIME_ENV_FILE}" ]; then
    echo "First run after an update: refreshing node state (health check)..."
    RAYLINK_MODE="health"
    "${HEALTHCHECK_RUNNER:-run_healthcheck_mode}"
    RAYLINK_MODE="user"
  fi
  users_ensure_store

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
  echo "Traffic accounting timer enabled: ${TRAFFIC_TIMER_NAME} (every 5 minutes)"
}
