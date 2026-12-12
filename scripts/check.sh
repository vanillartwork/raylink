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
mapfile -t scripts < <(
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

    # ---- users: store, Xray clients, quotas, per-user subscriptions ----
    users_tmp="$(mktemp -d)"
    USERS_DB="${users_tmp}/users.db" USERS_ENV_FILE="${users_tmp}/users.env"
    SUB_ENV_FILE="${users_tmp}/subscription.env" SUB_TOKEN=primarytoken0123456789abcdef
    users_init_store
    printf '%s\t%s\t%s\tuser\t1\t%s\t%s\t%s\t-\n' \
      alice 33333333-3333-3333-3333-333333333333 alicetoken0123456789abcdef 0 5 5 \
      bob 44444444-4444-4444-4444-444444444444 bobtoken0123456789abcdefgh 1000 600 500 \
      >> "${USERS_DB}"
    [ "$(users_primary_name)" = main ] && [ "$(users_enabled_extra | wc -l | tr -d ' ')" = 2 ]
    report $? "user store: primary 'main' plus extra users"

    render_exit_xray_config "${tmp}" \
      && "${PYTHON}" -c 'import json,sys; c=json.load(open(sys.argv[1])); cl=c["inbounds"][0]["settings"]["clients"]; assert [x["email"] for x in cl]==["main@raylink","alice@raylink","bob@raylink"], cl; assert c["api"]["listen"] and "HandlerService" in c["api"]["services"] and c["policy"]["levels"]["0"]["statsUserUplink"]' "${tmp}"
    report $? "Xray clients: primary first, then enabled users, with stats API"

    _users_reconcile; [ $? -eq 0 ] && users_get bob && [ "${U_ENABLED}" = 0 ] && [ "${U_REASON}" = quota ] \
      && [ "$(users_enabled_extra | cut -f1)" = alice ]
    report $? "quota: user over quota is disabled"
    users_set bob quota 0
    _users_reconcile; [ $? -eq 0 ] && users_get bob && [ "${U_ENABLED}" = 1 ] && [ "${U_REASON}" = - ]
    report $? "quota: raising the quota re-enables the user"
    users_sync_primary
    users_get main && [ "${U_UUID}" = "${UUID}" ] && [ "${U_TOKEN}" = "${SUB_TOKEN}" ]
    report $? "primary row follows UUID / SUB_TOKEN"

    [ "$(_users_parse_size 100G)" = 107374182400 ] && [ "$(_users_parse_size 1.5t)" = 1649267441664 ] \
      && [ "$(_users_parse_size 500MB)" = 524288000 ] && [ "$(_users_parse_size 0)" = 0 ] \
      && ! _users_parse_size 12X >/dev/null && [ "$(_users_fmt_bytes 1610612736)" = "1.50 GiB" ]
    report $? "size parsing and formatting"

    ENABLE_SUBSCRIPTION=true SUB_ROOT="${users_tmp}/public" SUB_USERINFO_FILE="${users_tmp}/userinfo.conf"
    CLASH_FILE="${users_tmp}/clash.yaml" VLESS_FILE="${users_tmp}/vless-uri.txt"
    printf 'proxies:\n  - uuid: "%s"\n' "${UUID}" > "${CLASH_FILE}"
    printf 'vless://%s@203.0.113.10:443?security=reality#n\n' "${UUID}" > "${VLESS_FILE}"
    write_user_subscriptions
    grep -q 33333333-3333-3333-3333-333333333333 "${SUB_ROOT}/sub/alicetoken0123456789abcdef/clash.yaml" \
      && base64 -d "${SUB_ROOT}/sub/alicetoken0123456789abcdef/vless" | grep -q '^vless://33333333-3333-3333-3333-333333333333@' \
      && [ ! -e "${SUB_ROOT}/sub/${SUB_TOKEN}" ]
    report $? "per-user subscription files carry the user's own UUID"
    write_users_userinfo_map
    grep -qF 'map $uri $cloud_xray_sub_limit_userinfo {' "${SUB_USERINFO_FILE}" \
      && grep -qF '~^/sub/bobtoken0123456789abcdefgh(/|$) "upload=600; download=500; total=0";' "${SUB_USERINFO_FILE}" \
      && [ "${USERS_USERINFO_CHANGED}" = true ]
    report $? "subscription-userinfo map lists every user"

    printf "A='1'\nB='2'\n" > "${users_tmp}/kv.env"
    set_kv_file_var "${users_tmp}/kv.env" A "it's"
    [ "$(load_kv_file_var "${users_tmp}/kv.env" A)" = "it'\\''s" ] || [ "$(load_kv_file_var "${users_tmp}/kv.env" A)" = "it's" ]
    report $? "set_kv_file_var updates one key"
    rm -rf "${users_tmp}"
    unset ENABLE_SUBSCRIPTION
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
      && grep -qF 'error_page 403 404 497 = @raylink_drop;' "${tmp}" \
      && ! grep -q 'return 404' "${tmp}"
    report $? "nginx accepts a trailing slash and silently drops probes"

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
