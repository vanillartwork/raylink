#!/usr/bin/env bash
# Import page: what someone sees when they open their subscription link in a
# web browser instead of a proxy client (nginx detects the browser and serves
# /sub/<token>/index.html). One static file per user, no external resources:
#   - a QR code of the link (scan it with the client app on a phone)
#   - the link with a copy button
#   - one-tap import buttons for common clients (custom URL schemes)
#   - the user's status, traffic, quota and expiry
# Text follows the browser language (Chinese or English). The page is only
# reachable with the user's token, like the subscription itself.

# Replacements are quoted: since bash 5.2 an unquoted "&" in the replacement
# stands for the matched text (patsub_replacement).
html_escape() {
  local s="${1-}"
  s="${s//&/"&amp;"}"
  s="${s//</"&lt;"}"
  s="${s//>/"&gt;"}"
  s="${s//\"/"&quot;"}"
  s="${s//\'/"&#39;"}"
  printf '%s' "${s}"
}

# Inline SVG QR code for $1, or nothing when qrencode is not installed.
_import_qr_svg() {
  command -v qrencode >/dev/null 2>&1 || return 0
  local svg
  svg="$(qrencode -t SVG -m 2 -o - "$1" 2>/dev/null | sed '/^<?xml/d; /^<!DOCTYPE/d' || true)"
  case "${svg}" in
    *"<svg"*) printf '%s' "${svg}" ;;
  esac
}

# render_import_page DIR TOKEN STATUS QUOTA UP DOWN EXPIRES
render_import_page() {
  local dir="$1" token="$2" status="$3" quota="$4" up="$5" down="$6" expires="$7"
  if ! is_true "${SUB_IMPORT_PAGE:-true}"; then
    rm -f "${dir}/index.html"
    return 0
  fi
  [ -n "${PUBLIC_URL_HOST:-}" ] || return 0

  local url clash_url name name_enc qr used status_en status_zh usage_en usage_zh
  local exp_en="" exp_zh="" b64 tmp
  url="${SUB_SCHEME:-http}://${PUBLIC_URL_HOST}:${SUB_PORT}/sub/${token}"
  clash_url="${url}/clash.yaml"
  name="${NODE_NAME:-RayLink}"
  name_enc="$(urlencode "${name}")"
  b64="$(printf '%s' "${url}" | base64_one_line)"
  qr="$(_import_qr_svg "${url}")"

  case "${status}" in
    active)     status_en="Active";     status_zh="可用" ;;
    disabled)   status_en="Disabled";   status_zh="已停用" ;;
    expired)    status_en="Expired";    status_zh="已过期" ;;
    over_quota) status_en="Over quota"; status_zh="流量已用完" ;;
    *)          status_en="${status}";  status_zh="${status}" ;;
  esac
  used="$(_users_fmt_bytes "$(awk -v a="${up}" -v b="${down}" 'BEGIN { printf "%.0f", a + b }')")"
  if [ "${quota}" -gt 0 ] 2>/dev/null; then
    usage_en="Used ${used} of $(_users_fmt_bytes "${quota}")"
    usage_zh="已用 ${used} / 共 $(_users_fmt_bytes "${quota}")"
  else
    usage_en="Used ${used} (no limit)"
    usage_zh="已用 ${used}（不限量）"
  fi
  if [ "${expires}" -gt 0 ] 2>/dev/null; then
    exp_en="Valid until $(_users_fmt_time "${expires}")"
    exp_zh="有效期至 $(_users_fmt_time "${expires}")"
  fi

  # Custom URL schemes of common clients (the link itself works in all of them).
  local l_clash l_stash l_rocket l_hiddify l_v2rayng
  l_clash="clash://install-config?url=$(urlencode "${clash_url}")&name=${name_enc}"
  l_stash="stash://install-config?url=$(urlencode "${clash_url}")"
  l_rocket="shadowrocket://add/sub://${b64}?remark=${name_enc}"
  l_hiddify="hiddify://import/${url}#${name_enc}"
  l_v2rayng="v2rayng://install-config?url=$(urlencode "${url}")#${name_enc}"

  local badge=bad exp_line="" qr_block=""
  [ "${status}" = active ] && badge=ok
  if [ -n "${exp_en}" ]; then
    exp_line="    <div class=\"meta\" data-zh=\"$(html_escape "${exp_zh}")\">$(html_escape "${exp_en}")</div>"
  fi
  if [ -n "${qr}" ]; then
    qr_block="    <div class=\"qr\">${qr}</div>
    <p class=\"meta center\" data-zh=\"用手机上的代理客户端扫码导入\">Scan with the proxy app on your phone</p>"
  fi

  mkdir -p "${dir}"
  tmp="$(mktemp "${dir}/.index.XXXXXX")"
  cat > "${tmp}" <<HTML
<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta name="robots" content="noindex, nofollow">
<meta name="referrer" content="no-referrer">
<title>$(html_escape "${name}")</title>
<style>
  :root { color-scheme: light dark; --bg: #f5f6f8; --card: #fff; --fg: #1d2129; --muted: #6b7280; --line: #e5e7eb; --accent: #2563eb; }
  @media (prefers-color-scheme: dark) { :root { --bg: #111318; --card: #1b1e25; --fg: #e8eaed; --muted: #9aa0aa; --line: #2c313a; --accent: #5b8cff; } }
  * { box-sizing: border-box; }
  body { margin: 0; background: var(--bg); color: var(--fg); font: 15px/1.5 -apple-system, BlinkMacSystemFont, "Segoe UI", "PingFang SC", "Microsoft YaHei", sans-serif; }
  main { max-width: 440px; margin: 0 auto; padding: 24px 16px 40px; }
  .card { background: var(--card); border: 1px solid var(--line); border-radius: 14px; padding: 20px; margin-bottom: 14px; }
  h1 { font-size: 20px; margin: 0 0 6px; word-break: break-word; }
  h2 { font-size: 15px; margin: 0 0 12px; }
  .meta { color: var(--muted); font-size: 13px; }
  .badge { display: inline-block; font-size: 12px; padding: 1px 8px; border-radius: 99px; border: 1px solid currentColor; margin-left: 6px; vertical-align: 2px; }
  .ok { color: #16a34a; } .bad { color: #dc2626; }
  .qr { background: #fff; border-radius: 10px; padding: 8px; width: 232px; margin: 4px auto 8px; }
  .qr svg { display: block; width: 100%; height: auto; }
  .center { text-align: center; }
  code { display: block; font: 12px/1.45 ui-monospace, SFMono-Regular, Menlo, Consolas, monospace; background: var(--bg); border: 1px solid var(--line); border-radius: 8px; padding: 10px; word-break: break-all; user-select: all; }
  button, .btn { display: block; width: 100%; text-align: center; font: inherit; font-weight: 600; text-decoration: none; cursor: pointer; border-radius: 10px; padding: 10px 12px; margin-top: 10px; }
  button { background: var(--accent); color: #fff; border: 0; }
  .grid { display: grid; grid-template-columns: 1fr 1fr; gap: 0 10px; }
  .btn { color: var(--accent); border: 1px solid var(--line); background: transparent; }
  details { margin-top: 12px; } summary { cursor: pointer; color: var(--muted); font-size: 13px; }
  .foot { color: var(--muted); font-size: 12px; text-align: center; margin-top: 18px; }
</style>
</head>
<body>
<main>
  <div class="card">
    <h1>$(html_escape "${name}")<span class="badge ${badge}" data-zh="${status_zh}">${status_en}</span></h1>
    <div class="meta" data-zh="$(html_escape "${usage_zh}")">$(html_escape "${usage_en}")</div>
${exp_line}
  </div>

  <div class="card">
    <h2 data-zh="订阅链接">Subscription link</h2>
${qr_block}
    <code id="sub">$(html_escape "${url}")</code>
    <button type="button" data-copy="sub" data-zh="复制订阅链接">Copy link</button>
    <p class="meta" data-zh="在客户端里选择「从 URL 导入」或「添加订阅」，粘贴这个链接即可；客户端会自动获取对应格式。">In your client, choose "import from URL" / "add subscription" and paste this link; it serves the right format to each client.</p>
  </div>

  <div class="card">
    <h2 data-zh="一键导入（需已安装客户端）">One-tap import (app must be installed)</h2>
    <div class="grid">
      <a class="btn" href="$(html_escape "${l_clash}")">Clash Verge / FlClash</a>
      <a class="btn" href="$(html_escape "${l_rocket}")">Shadowrocket</a>
      <a class="btn" href="$(html_escape "${l_hiddify}")">Hiddify</a>
      <a class="btn" href="$(html_escape "${l_v2rayng}")">v2rayNG</a>
      <a class="btn" href="$(html_escape "${l_stash}")">Stash</a>
      <a class="btn" href="$(html_escape "${l_clash}")">Mihomo Party</a>
    </div>
    <details>
      <summary data-zh="Clash 专用链接">Clash-only link</summary>
      <code id="clash">$(html_escape "${clash_url}")</code>
      <button type="button" data-copy="clash" data-zh="复制 Clash 链接">Copy Clash link</button>
    </details>
  </div>

  <p class="foot" data-zh="这个链接只属于你，请勿转发给他人。">This link is yours alone; please don't share it.</p>
  <p class="foot"><span data-zh="更新于">Updated</span> $(date '+%Y-%m-%d %H:%M %Z')</p>
</main>
<script>
(function () {
  var zh = /^zh/i.test(navigator.language || "");
  if (zh) {
    document.documentElement.lang = "zh-CN";
    var els = document.querySelectorAll("[data-zh]");
    for (var i = 0; i < els.length; i++) { els[i].textContent = els[i].getAttribute("data-zh"); }
  }
  var buttons = document.querySelectorAll("button[data-copy]");
  for (var j = 0; j < buttons.length; j++) {
    buttons[j].addEventListener("click", function () {
      var b = this, el = document.getElementById(b.getAttribute("data-copy")), text = el.textContent;
      var done = function () {
        var old = b.textContent;
        b.textContent = zh ? "已复制" : "Copied";
        setTimeout(function () { b.textContent = old; }, 1500);
      };
      // Select the text either way, so a manual copy works if both fail.
      var fallback = function () {
        var r = document.createRange(); r.selectNodeContents(el);
        var s = window.getSelection(); s.removeAllRanges(); s.addRange(r);
        try { if (document.execCommand("copy")) { done(); } } catch (e) {}
      };
      if (navigator.clipboard && window.isSecureContext) {
        navigator.clipboard.writeText(text).then(done, fallback);
      } else {
        fallback();
      }
    });
  }
})();
</script>
</body>
</html>
HTML
  chmod 644 "${tmp}"
  mv -f "${tmp}" "${dir}/index.html"
}
