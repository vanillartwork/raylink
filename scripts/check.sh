#!/usr/bin/env bash
set -euo pipefail

# Lint and sanity-check the RayLink sources.
#   - bash -n syntax check on every shell script
#   - shellcheck (if installed)
#   - a template render dry-run using sample values

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SRC_DIR="${REPO_ROOT}/src"

rc=0

echo "== bash -n syntax check =="
# while-read instead of mapfile: also works with macOS's bash 3.2. (The
# render checks below still need GNU date / base64 / envsubst.)
scripts=()
while IFS= read -r s; do
  scripts+=("${s}")
done < <(
  {
    printf '%s\n' "${REPO_ROOT}/install.sh"
    printf '%s\n' "${SRC_DIR}/raylink"
    find "${SRC_DIR}/lib" "${SRC_DIR}/commands" -type f -name '*.sh'
    find "${REPO_ROOT}/scripts" -type f -name '*.sh'
  } 2>/dev/null
)
for s in "${scripts[@]}"; do
  [ -f "${s}" ] || continue
  if bash -n "${s}"; then
    echo "  ok: ${s#"${REPO_ROOT}"/}"
  else
    echo "  FAIL: ${s#"${REPO_ROOT}"/}"
    rc=1
  fi
done

echo ""
echo "== shellcheck =="
if command -v shellcheck >/dev/null 2>&1; then
  # lib/commands files are sourced, so external/unassigned vars are expected.
  shellcheck -S warning -e SC1090,SC1091,SC2034,SC2154 "${scripts[@]}" || rc=1
else
  echo "  shellcheck not installed; skipping."
fi

echo ""
echo "== template render dry-run =="
# Git Bash would rewrite "/CN=..." in openssl -subj into a Windows path.
export MSYS2_ARG_CONV_EXCL="/CN="
# First interpreter that actually runs (on Windows, "python3" can be a Store
# stub that exits with an error).
PYTHON=""
for _py in python3 python; do
  if command -v "${_py}" >/dev/null 2>&1 && "${_py}" -c 'import json' >/dev/null 2>&1; then
    PYTHON="$(command -v "${_py}")"
    break
  fi
done
if command -v envsubst >/dev/null 2>&1 && [ -n "${PYTHON}" ]; then
  # Run in a subshell so the sourced libraries and sample values stay local.
  # The real render functions are used (not hand-copied variable lists) so a
  # placeholder added to a template without its renderer is caught here.
  (
    set +e
    RAYLINK_TEMPLATES="${SRC_DIR}/templates"
    # shellcheck source=/dev/null
    . "${SRC_DIR}/lib/common.sh"
    # shellcheck source=/dev/null
    . "${SRC_DIR}/lib/xray.sh"
    # shellcheck source=/dev/null
    . "${SRC_DIR}/lib/dns.sh"
    # shellcheck source=/dev/null
    . "${SRC_DIR}/lib/users.sh"
    # shellcheck source=/dev/null
    . "${SRC_DIR}/lib/subscription.sh"
    # shellcheck source=/dev/null
    . "${SRC_DIR}/lib/client_outputs.sh"
    # shellcheck source=/dev/null
    . "${SRC_DIR}/lib/import_page.sh"

    PORT=443 ENABLE_TFO=true LISTEN_ADDRESS=0.0.0.0
    UUID=11111111-1111-1111-1111-111111111111 FLOW=xtls-rprx-vision
    REALITY_DEST=www.cloudflare.com:443 REALITY_SERVER_NAME=www.cloudflare.com
    PRIVATE_KEY=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa SHORT_ID=0123456789abcdef
    UPSTREAM_ADDRESS=2001:db8::10 UPSTREAM_PORT=443 UPSTREAM_UUID=22222222-2222-2222-2222-222222222222
    UPSTREAM_FLOW=xtls-rprx-vision UPSTREAM_SERVER_NAME=www.apple.com UPSTREAM_FINGERPRINT=safari
    UPSTREAM_PUBLIC_KEY=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb UPSTREAM_SHORT_ID=abcdef0123456789
    SUB_PORT=8080 SUB_ROOT=/opt/x/public SUB_RATE_LIMIT=30r/m SUB_RATE_BURST=10
    SUB_LIMIT_ZONE=cloud_xray_sub_limit NGINX_LISTEN_DIRECTIVE="listen 8080;"
    tmp="$(mktemp)"
    sub_rc=0

    # pass LABEL: print ok, or FAIL and remember it.
    report() {
      if [ "$1" -eq 0 ]; then echo "  ok: $2"; else echo "  FAIL: $2"; sub_rc=1; fi
    }
    # No ${VAR} placeholder may survive rendering.
    no_leftovers() { ! grep -q '\${[A-Z_]*}' "$1"; }

    for ENABLE_XRAY_METRICS in false true; do
      for ENABLE_TRAFFIC_STATS in true false; do
        render_exit_xray_config "${tmp}" && "${PYTHON}" -m json.tool "${tmp}" >/dev/null && no_leftovers "${tmp}"
        report $? "exit xray config is valid JSON (metrics=${ENABLE_XRAY_METRICS}, stats=${ENABLE_TRAFFIC_STATS})"
        render_relay_xray_config "${tmp}" && "${PYTHON}" -m json.tool "${tmp}" >/dev/null && no_leftovers "${tmp}"
        report $? "relay xray config is valid JSON (metrics=${ENABLE_XRAY_METRICS}, stats=${ENABLE_TRAFFIC_STATS})"
      done
    done
    ENABLE_TRAFFIC_STATS=true ENABLE_XRAY_METRICS=false

    # Valid JSON is not enough: Xray rejects some values (e.g. an IPv4-mapped
    # IPv6 range in routing). With a real xray binary around, ask it.
    XRAY_FOR_CHECK="$(command -v xray || ls /usr/local/bin/xray 2>/dev/null || true)"
    if [ -n "${XRAY_FOR_CHECK}" ]; then
      xcfg="$(mktemp /tmp/raylink-check.XXXXXX.json)"   # Xray needs the .json suffix
      render_exit_xray_config "${xcfg}" && "${XRAY_FOR_CHECK}" run -test -config "${xcfg}" >/dev/null 2>&1
      report $? "exit xray config accepted by $("${XRAY_FOR_CHECK}" version | awk 'NR==1 {print $1, $2}')"
      render_relay_xray_config "${xcfg}" && "${XRAY_FOR_CHECK}" run -test -config "${xcfg}" >/dev/null 2>&1
      report $? "relay xray config accepted by xray"
      rm -f "${xcfg}"
    else
      echo "  xray not installed; skipping xray run -test of the generated configs."
    fi

    # ---- users: JSON store, derived status, Xray clients, per-user files ----
    if command -v jq >/dev/null 2>&1; then
      users_tmp="$(mktemp -d)"
      USERS_FILE="${users_tmp}/users.json" USAGE_FILE="${users_tmp}/usage.json"
      USERS_DB="${users_tmp}/users.db" USERS_ENV_FILE="${users_tmp}/users.env"
      REALITY_ENV_FILE="${users_tmp}/reality.env" SUB_ENV_FILE="${users_tmp}/subscription.env"
      # A node from before the user store: identity in reality.env / subscription.env.
      printf "UUID='%s'\n" "${UUID}" > "${REALITY_ENV_FILE}"
      printf "SUB_TOKEN='primarytoken0123456789abcdef'\n" > "${SUB_ENV_FILE}"
      users_ensure_store
      [ "$(users_primary_name)" = main ] && [ "$(users_field main uuid)" = "${UUID}" ] \
        && [ "$(users_field main token)" = primarytoken0123456789abcdef ]
      report $? "user store: first user takes the node's existing UUID and token"

      now="$(date +%s)"
      _users_update '.users.alice = {uuid: "33333333-3333-3333-3333-333333333333", token: "alicetoken0123456789abcdef", enabled: true, quota: 0, created: $now}
        | .users.bob = {uuid: "44444444-4444-4444-4444-444444444444", token: "bobtoken0123456789abcdefgh", enabled: true, quota: 1000, created: $now}
        | .users.carol = {uuid: "55555555-5555-5555-5555-555555555555", token: "caroltoken0123456789abcdef", enabled: false, quota: 0, created: $now}' \
        --argjson now "${now}"
      _usage_update '.bob = {up: 600, down: 500} | .alice = {up: 5, down: 5}'
      [ "$(users_table | cut -f1,4,8 | tr '\t\n' ': ')" = "main:active:1 alice:active:0 bob:over_quota:0 carol:disabled:0 " ]
      report $? "status is derived: active / over_quota / disabled, primary first"

      render_exit_xray_config "${tmp}" \
        && "${PYTHON}" -c 'import json,sys; c=json.load(open(sys.argv[1])); cl=c["inbounds"][0]["settings"]["clients"]; assert [x["email"] for x in cl]==["main@raylink","alice@raylink"], cl; assert "HandlerService" in c["api"]["services"] and c["policy"]["levels"]["0"]["statsUserUplink"]' "${tmp}"
      report $? "Xray clients: only active users, primary first, with stats API"
      _users_update '.users.bob.quota = 0'
      users_get bob && [ "${U_STATUS}" = active ]
      report $? "raising the quota makes the user active again (nothing to flip)"
      _users_update '.users.bob.quota = 1000'

      # Config diff used by reconcile: only the client list may differ.
      cp "${tmp}" "${users_tmp}/old.json"
      _users_update '.users.bob.quota = 0'
      render_exit_xray_config "${users_tmp}/new.json"
      XRAY_INBOUND_TAG=vless-reality-in
      [ "$(_users_config_rest "${users_tmp}/old.json")" = "$(_users_config_rest "${users_tmp}/new.json")" ] \
        && [ "$(_users_config_clients "${users_tmp}/new.json" | cut -f1 | tr '\n' ' ')" = "alice@raylink bob@raylink main@raylink " ]
      report $? "reconcile diff: user changes touch only the client list"
      _users_update '.users.bob.quota = 1000'

      # Per-user files, orphan cleanup, traffic map.
      ENABLE_SUBSCRIPTION=true SUB_ROOT="${users_tmp}/public" SUB_USERINFO_FILE="${users_tmp}/userinfo.conf"
      PUBLIC_IP=203.0.113.10 PUBLIC_CLASH_HOST=203.0.113.10 PUBLIC_URI_HOST=203.0.113.10 PUBLIC_IP_FAMILY=4
      PUBLIC_URL_HOST=203.0.113.10 SUB_SCHEME=https SUB_PORT=8080
      NODE_NAME=RayLink CLIENT_FINGERPRINT=chrome PUBLIC_KEY=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
      DNS_EFFECTIVE_PROFILE=mixed
      mkdir -p "${SUB_ROOT}/sub/oldtoken0123456789abcdefgh" "${SUB_ROOT}/sub/not-a-token"
      users_render_outputs
      grep -q 'uuid: "33333333-3333-3333-3333-333333333333"' "${SUB_ROOT}/sub/alicetoken0123456789abcdef/clash.yaml" \
        && base64 -d "${SUB_ROOT}/sub/alicetoken0123456789abcdef/vless" | grep -q '^vless://33333333-3333-3333-3333-333333333333@203.0.113.10:443?' \
        && grep -q "uuid: \"${UUID}\"" "${SUB_ROOT}/sub/primarytoken0123456789abcdef/clash.yaml" \
        && [ -f "${SUB_ROOT}/sub/caroltoken0123456789abcdef/vless" ] \
        && [ ! -e "${SUB_ROOT}/sub/oldtoken0123456789abcdefgh" ] && [ -d "${SUB_ROOT}/sub/not-a-token" ]
      report $? "every user rendered the same way; orphaned token dirs removed"

      # Browser import page.
      page="${SUB_ROOT}/sub/bobtoken0123456789abcdefgh/index.html"
      [ -f "${page}" ] \
        && grep -qF '<code id="sub">https://203.0.113.10:8080/sub/bobtoken0123456789abcdefgh</code>' "${page}" \
        && grep -qF 'clash://install-config?url=https%3A%2F%2F203.0.113.10%3A8080%2Fsub%2Fbobtoken0123456789abcdefgh%2Fclash.yaml&amp;name=RayLink' "${page}" \
        && grep -qF "shadowrocket://add/sub://$(printf '%s' 'https://203.0.113.10:8080/sub/bobtoken0123456789abcdefgh' | base64_one_line)" "${page}" \
        && grep -qF 'Over quota' "${page}" \
        && ! grep -qiE '<(script|link|img|iframe)[^>]+(src|href)=' "${page}" \
        && { command -v qrencode >/dev/null 2>&1 || ! grep -q '<svg' "${page}"; }
      report $? "import page: link, deep links, status; no external resources; no QR without qrencode"
      NODE_NAME='<b>Bob & "Co"</b>' users_render_outputs
      grep -qF '<title>&lt;b&gt;Bob &amp; &quot;Co&quot;&lt;/b&gt;</title>' "${page}" && ! grep -qF '<b>Bob' "${page}"
      report $? "import page escapes the node name"
      qr_bin="${users_tmp}/bin"; mkdir -p "${qr_bin}"
      printf '#!/bin/sh\nprintf "<?xml version=\\"1.0\\"?>\\n<svg viewBox=\\"0 0 25 25\\"><rect/></svg>\\n"\n' > "${qr_bin}/qrencode"
      chmod +x "${qr_bin}/qrencode"
      PATH="${qr_bin}:${PATH}" users_render_outputs
      grep -qF '<div class="qr"><svg viewBox="0 0 25 25"><rect/></svg></div>' "${page}" && ! grep -qF '<?xml' "${page}"
      report $? "import page embeds the QR code as inline SVG"
      SUB_IMPORT_PAGE=false users_render_outputs
      [ ! -e "${page}" ] && [ -f "${SUB_ROOT}/sub/bobtoken0123456789abcdefgh/vless.txt" ]
      report $? "SUB_IMPORT_PAGE=false removes the page (browsers fall back to vless.txt)"
      grep -qF 'map $uri $cloud_xray_sub_limit_userinfo {' "${SUB_USERINFO_FILE}" \
        && grep -qF '~^/sub/bobtoken0123456789abcdefgh(/|$) "upload=600; download=500; total=1000";' "${SUB_USERINFO_FILE}" \
        && grep -qF '~^/sub/alicetoken0123456789abcdef(/|$) "upload=5; download=5";' "${SUB_USERINFO_FILE}"
      report $? "traffic map: total only for users with a quota"

      # Expiry and notes.
      now="$(date +%s)"
      [ "$(_users_parse_expiry never)" = 0 ] \
        && [ "$(_users_parse_expiry 7d)" -ge $((now + 604800)) ] && [ "$(_users_parse_expiry 7d)" -le $((now + 604802)) ] \
        && [ "$(_users_parse_expiry 12h)" -ge $((now + 43200)) ] \
        && [ "$(_users_parse_expiry +1d $((now + 86400)))" -ge $((now + 172800)) ] \
        && [ "$(_users_parse_expiry +1d $((now - 999)))" -le $((now + 86402)) ] \
        && [ "$(_users_parse_expiry 2027-01-31)" = "$(date -d '2027-02-01' +%s)" ] \
        && ! _users_parse_expiry 30x >/dev/null 2>&1 && ! _users_parse_expiry 2027-13-45 >/dev/null 2>&1 \
        && [ "$(_users_fmt_time "$(date -d '2027-02-01' +%s)")" = "2027-01-31 23:59 $(date -d '2027-01-31' +%Z)" ] \
        && ! _users_parse_expiry 0d >/dev/null 2>&1 && ! _users_parse_expiry +0h >/dev/null 2>&1 \
        && [ "$(_users_parse_expiry 08d)" -ge $((now + 691200)) ] && [ "$(_users_parse_expiry 09h)" -ge $((now + 32400)) ]
      report $? "expiry parsing: never / 7d / 12h / 08d / +1d extends / dates / 0d and invalid rejected"
      _users_update '.users.alice.expires = $e | .users.alice.note = "室友的手机 phone"' --argjson e $((now - 60))
      users_get alice && [ "${U_STATUS}" = expired ] && [ "${U_EXPIRES}" = $((now - 60)) ]
      report $? "past expiry makes a user expired"
      render_exit_xray_config "${tmp}" \
        && [ "$(jq -r '.inbounds[0].settings.clients[].email' "${tmp}" | tr '\n' ' ')" = "main@raylink " ]
      report $? "expired users are left out of Xray"
      write_users_userinfo_map
      grep -qF "~^/sub/alicetoken0123456789abcdef(/|\$) \"upload=5; download=5; expire=$((now - 60))\";" "${SUB_USERINFO_FILE}"
      report $? "traffic map carries expire= for users with an expiry"
      _users_update '.users.alice.expires = 0'
      [ "$(_users_clean_note "$(printf ' Bob\tphone\nline2 ')")" = "Bob phone line2" ] \
        && [ "$(_users_clean_note "$(printf '%070d' 0)" | wc -c | tr -d ' ')" = 64 ] \
        && users_get alice && [ "${U_STATUS}" = active ] && [ "${U_NOTE}" = "室友的手机 phone" ]
      report $? "notes are cleaned to one line of 64 chars; expiry removable"

      _users_update '.reset_day = 1 | .last_reset = "2000-01"'
      _users_monthly_reset >/dev/null
      [ "$(jq -r '.bob.up + .bob.down' "${USAGE_FILE}")" = 0 ] && [ "$(jq -r '.last_reset' "${USERS_FILE}")" = "$(date +%Y-%m)" ]
      report $? "monthly reset zeroes counters once per period"

      # Conversion from the earlier tab-separated store.
      mig="${users_tmp}/mig"; mkdir -p "${mig}"
      USERS_FILE="${mig}/users.json" USAGE_FILE="${mig}/usage.json" USERS_DB="${mig}/users.db" USERS_ENV_FILE="${mig}/users.env"
      {
        printf '# header\n'
        printf 'main\t%s\tprimarytoken0123456789abcdef\tprimary\t1\t0\t7\t8\t-\n' "${UUID}"
        printf 'dave\t66666666-6666-6666-6666-666666666666\tdavetoken0123456789abcdefg\tuser\t0\t100\t60\t50\tquota\n'
        printf 'erin\t77777777-7777-7777-7777-777777777777\terintoken0123456789abcdefg\tuser\t0\t0\t0\t0\tmanual\n'
      } > "${USERS_DB}"
      printf "TRAFFIC_RESET_DAY='5'\nLAST_RESET_PERIOD='2026-11'\n" > "${USERS_ENV_FILE}"
      users_ensure_store >/dev/null
      [ "$(users_table | cut -f1,4 | tr '\t\n' ': ')" = "main:active dave:over_quota erin:disabled " ] \
        && [ "$(jq -r '.reset_day' "${USERS_FILE}")" = 5 ] && [ "$(jq -r '.main.down' "${USAGE_FILE}")" = 8 ] \
        && [ -f "${USERS_DB}.migrated" ]
      report $? "users.db (tab-separated) converts to users.json + usage.json"

      rm -rf "${users_tmp}"
      unset ENABLE_SUBSCRIPTION USERS_FILE
    else
      echo "  jq not installed; skipping user store checks."
    fi

    [ "$(_users_parse_size 100G)" = 107374182400 ] && [ "$(_users_parse_size 1.5t)" = 1649267441664 ] \
      && [ "$(_users_parse_size 500MB)" = 524288000 ] && [ "$(_users_parse_size 0)" = 0 ] \
      && ! _users_parse_size 12X >/dev/null && [ "$(_users_fmt_bytes 1610612736)" = "1.50 GiB" ]
    report $? "size parsing and formatting"

    kv_tmp="$(mktemp)"
    printf "A='1'\nB='2'\n" > "${kv_tmp}"
    set_kv_file_var "${kv_tmp}" A "it's"
    [ "$(load_kv_file_var "${kv_tmp}" A)" = "it'\\''s" ] || [ "$(load_kv_file_var "${kv_tmp}" A)" = "it's" ]
    report $? "set_kv_file_var updates one key"
    rm -f "${kv_tmp}"
    SUB_USERINFO_FILE=/opt/x/nginx-userinfo.conf
    SUB_ROOT=/opt/x/public

    # shellcheck source=/dev/null
    . "${SRC_DIR}/lib/subscription_tls.sh"
    # shellcheck source=/dev/null
    . "${SRC_DIR}/lib/subscription.sh"
    # A name with quotes, spaces, '#' and non-ASCII must stay header-safe.
    NODE_NAME="Bob's \"node\" #1 节点"
    render_nginx_site() {
      set_subscription_profile_name
      render_template "${RAYLINK_TEMPLATES}/nginx/subscription.conf.tmpl" \
        SUB_LIMIT_ZONE SUB_RATE_LIMIT NGINX_ACME_BLOCK NGINX_LISTEN_DIRECTIVE NGINX_TLS_BLOCK \
        SUB_ROOT SUB_RATE_BURST SUB_PROFILE_FILENAME SUB_PROFILE_TITLE_B64 SUB_USERINFO_FILE > "${tmp}"
    }

    ENABLE_SUBSCRIPTION=true SUB_TLS=off
    prepare_subscription_tls && render_nginx_site \
      && grep -q 'binary_remote_addr' "${tmp}" && no_leftovers "${tmp}" \
      && [ "$(grep -c '^server {' "${tmp}")" -eq 1 ] && ! grep -q 'ssl' "${tmp}" \
      && [ "$(grep -c "server_tokens off;" "${tmp}")" -eq 1 ]
    report $? "nginx site (plain HTTP) renders and keeps nginx \$variables"

    want_b64="$(printf '%s' "${NODE_NAME}" | base64_one_line)"
    grep -qF "profile-title \"base64:${want_b64}\"" "${tmp}" \
      && grep -qF "filename*=UTF-8''Bob%27s%20%22node%22%20%231%20%E8%8A%82%E7%82%B9" "${tmp}" \
      && ! grep -qF "Bob's" "${tmp}"
    report $? "nginx profile-title / filename* headers carry an escaped NODE_NAME"
    grep -qF 'rewrite "^(/sub/[A-Za-z0-9_-]{24,128})/+$" $1 last;' "${tmp}" \
      && grep -qF 'error_page 403 404 497 503 = @raylink_drop;' "${tmp}" \
      && ! grep -q 'return 404' "${tmp}"
    report $? "nginx accepts a trailing slash and silently drops probes"

    # The format map, replayed against real User-Agent / Accept pairs.
    "${PYTHON}" - "${tmp}" <<'PYMAP'
import re, sys
conf = open(sys.argv[1]).read()
body = re.search(r'map "\$http_user_agent\|\$http_accept" \$\w+_format \{(.*?)\n\}', conf, re.S).group(1)
rules = []
for line in body.strip().splitlines():
    key, val = line.strip().rstrip(';').rsplit(None, 1)
    rules.append((key.strip('"'), val))
def fmt(ua, accept):
    s = ua + "|" + accept
    for key, val in rules:
        if key.startswith("~*") and re.search(key[2:], s, re.I):
            return val
    return dict(rules)["default"]
html = "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8"
cases = [
    ("Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 Mobile/15E148 MicroMessenger/8.0", html, "html"),
    ("Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 Chrome/131.0 Safari/537.36", html, "html"),
    ("clash-verge/v2.2.3", "*/*", "clash"),
    ("mihomo.party/v1.7 (clash.meta)", "*/*", "clash"),
    ("FlClash/v0.8.80 clash-verge Platform/android", "*/*", "clash"),
    ("HiddifyNext/2.5.7 (android) like ClashMeta v2ray sing-box", "*/*", "vless"),
    ("Shadowrocket/2070 CFNetwork/1568 Darwin/24.0", "*/*", "vless"),
    ("v2rayN/7.10.0", "*/*", "vless"),
    ("curl/8.5.0", "*/*", "vless"),
    ("Go-http-client/1.1", "", "vless"),
    ("Mozilla/5.0 (compatible; v2rayNG/1.9)", html, "vless"),
    ("Mozilla/5.0 Chrome/131.0", "*/*", "vless"),
]
bad = [(ua, got, want) for ua, acc, want in cases if (got := fmt(ua, acc)) != want]
for ua, got, want in bad:
    print("    %s -> %s (want %s)" % (ua, got, want))
sys.exit(1 if bad else 0)
PYMAP
    report $? "format map: browsers get the page, clients keep their formats"
    grep -qF 'location ~ "^(/sub/[A-Za-z0-9_-]{24,128})/index\.html$" {' "${tmp}" \
      && grep -qF 'try_files $uri $1/vless.txt =404;' "${tmp}" \
      && grep -qF "Content-Security-Policy \"default-src 'none'" "${tmp}"
    report $? "nginx serves the import page with a strict CSP and a text fallback"

    ok_v6=0
    while read -r in out; do
      [ "$(canonical_ipv6 "${in}")" = "${out}" ] || { echo "    canonical_ipv6 ${in} -> $(canonical_ipv6 "${in}") (want ${out})"; ok_v6=1; }
    done <<'V6'
2001:DB8:0:0:0:0:0:01 2001:db8::1
2001:0db8:0000:0000:0001:0000:0000:0001 2001:db8::1:0:0:1
2001:db8:0:1:1:1:1:1 2001:db8:0:1:1:1:1:1
2606:4700:4700::1111 2606:4700:4700::1111
2001:db8:: 2001:db8::
V6
    report "${ok_v6}" "IPv6 addresses are normalized to RFC 5952 form"

    tls_tmp="$(mktemp -d)"
    SUB_TLS=acme SUB_PORT=8443 ACME_WEBROOT="${tls_tmp}/web" SUB_TLS_DIR="${tls_tmp}/tls"
    for fam in 4 6; do
      if [ "${fam}" = 4 ]; then PUBLIC_IP=203.0.113.10; want='server_name 203.0.113.10;'
      else PUBLIC_IP=2001:db8::1; want='server_name [2001:db8::1];'; fi
      PUBLIC_IP_FAMILY="${fam}"
      NGINX_LISTEN_DIRECTIVE="listen 8443 ssl;"
      prepare_subscription_tls && render_nginx_site && no_leftovers "${tmp}" \
        && [ "${SUB_SCHEME}" = https ] \
        && grep -q 'ssl_certificate_key' "${tmp}" \
        && grep -qF "${want}" "${tmp}" \
        && grep -q 'acme-challenge' "${tmp}" \
        && grep -qx '    listen 80;' "${tmp}" \
        && { ! _host_has_ipv6 || grep -qx '    listen \[::\]:80;' "${tmp}"; } \
        && [ "$(grep -c '^server {' "${tmp}")" -eq 2 ] \
        && [ "$(grep -c "server_tokens off;" "${tmp}")" -eq 2 ]
      report $? "nginx site (HTTPS, IPv${fam}) renders ACME + TLS blocks"
    done
    openssl x509 -noout -in "${tls_tmp}/tls/fullchain.pem" >/dev/null 2>&1
    report $? "placeholder certificate is generated"

    # SUB_TLS modes: default auto; auto degrades to plain HTTP when HTTPS is
    # impossible instead of aborting.
    ( unset SUB_TLS; [ "$(sub_tls_mode)" = auto ] ) \
      && ( SUB_TLS=ACME; [ "$(sub_tls_mode)" = acme ] ) \
      && ( SUB_TLS=off; ! sub_tls_enabled ) \
      && ! ( SUB_TLS=bogus; sub_tls_mode >/dev/null 2>&1 )
    report $? "SUB_TLS mode parsing (auto / acme / off / invalid)"
    ( SUB_TLS=auto SUB_PORT=80; prepare_subscription_tls >/dev/null \
        && [ "${SUB_SCHEME}" = http ] && [ "${SUB_TLS}" = off ] && [ -z "${NGINX_ACME_BLOCK}" ] )
    report $? "SUB_TLS=auto falls back to HTTP when port 80 is the subscription port"
    ( SUB_TLS=acme SUB_PORT=80; prepare_subscription_tls >/dev/null 2>&1 ); [ $? -ne 0 ]
    report $? "SUB_TLS=acme refuses SUB_PORT=80"
    for f in "${SRC_DIR}"/defaults/exit.env "${SRC_DIR}"/defaults/relay.env; do
      grep -q '^: "${SUB_TLS:=auto}"' "${f}" && grep -q '^: "${ACME_WEBROOT:=/var/lib/raylink/acme-webroot}"' "${f}"
      report $? "$(basename "${f}") defaults: SUB_TLS=auto, shared ACME webroot"
    done
    rm -rf "${tls_tmp}"
    for unit in cert-renew.service cert-renew.timer; do
      NODE_ROLE=Exit INSTALL_DIR=/opt/x ACME_HOME=/opt/x/acme SUB_ENV_FILE=/opt/x/subscription.env \
      CERT_RENEW_EXEC="/usr/local/bin/raylink exit --renew-cert" CERT_RENEW_SERVICE_NAME=x.service \
      render_template "${RAYLINK_TEMPLATES}/systemd/${unit}.tmpl" \
        NODE_ROLE INSTALL_DIR ACME_HOME SUB_TLS_DIR SUB_ENV_FILE CERT_RENEW_EXEC CERT_RENEW_SERVICE_NAME > "${tmp}" \
        && no_leftovers "${tmp}"
      report $? "systemd ${unit} renders"
    done

    for DNS_EFFECTIVE_PROFILE in mixed foreign domestic minimal; do
      CLASH_IPV6=true
      write_dns_config > "${tmp}" && grep -q 'ipv6: true' "${tmp}" && no_leftovers "${tmp}"
      report $? "clash dns profile '${DNS_EFFECTIVE_PROFILE}' renders"
    done

    rm -f "${tmp}"
    exit "${sub_rc}"
  ) || rc=1
else
  echo "  envsubst not installed; skipping."
fi

echo ""
if [ "${rc}" -eq 0 ]; then
  echo "All checks passed."
else
  echo "Some checks failed."
fi
exit "${rc}"
