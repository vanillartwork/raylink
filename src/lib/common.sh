#!/usr/bin/env bash
# RayLink shared helpers. Sourced by the raylink dispatcher.
# Generic, role-agnostic functions reused by exit and (future) relay.

is_true() {
  case "${1:-}" in
    true|TRUE|yes|YES|1|on|ON) return 0 ;;
    *) return 1 ;;
  esac
}

require_root() {
  if [ "$(id -u)" -ne 0 ]; then
    echo "Please run this command as root, for example:"
    echo "  sudo raylink ${RAYLINK_COMMAND:-exit}"
    exit 1
  fi
}

valid_ipv4() {
  local ip="${1:-}"
  local a b c d
  [[ "${ip}" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
  IFS=. read -r a b c d <<< "${ip}"
  for n in "$a" "$b" "$c" "$d"; do
    [[ "${n}" =~ ^[0-9]+$ ]] || return 1
    [ "${n}" -ge 0 ] && [ "${n}" -le 255 ] || return 1
  done
}

valid_public_ipv4() {
  local ip="${1:-}"
  local a b c d
  valid_ipv4 "${ip}" || return 1
  IFS=. read -r a b c d <<< "${ip}"

  # Reject private, reserved, and non-routable IPv4 ranges.
  [ "${a}" -eq 0 ] && return 1
  [ "${a}" -eq 10 ] && return 1
  [ "${a}" -eq 127 ] && return 1
  [ "${a}" -eq 169 ] && [ "${b}" -eq 254 ] && return 1
  [ "${a}" -eq 172 ] && [ "${b}" -ge 16 ] && [ "${b}" -le 31 ] && return 1
  [ "${a}" -eq 192 ] && [ "${b}" -eq 168 ] && return 1
  [ "${a}" -eq 100 ] && [ "${b}" -ge 64 ] && [ "${b}" -le 127 ] && return 1
  [ "${a}" -eq 192 ] && [ "${b}" -eq 0 ] && [ "${c}" -eq 2 ] && return 1
  [ "${a}" -eq 198 ] && { [ "${b}" -eq 18 ] || [ "${b}" -eq 19 ]; } && return 1
  [ "${a}" -eq 198 ] && [ "${b}" -eq 51 ] && [ "${c}" -eq 100 ] && return 1
  [ "${a}" -eq 203 ] && [ "${b}" -eq 0 ] && [ "${c}" -eq 113 ] && return 1
  [ "${a}" -ge 224 ] && return 1

  return 0
}

detect_public_ipv4() {
  if [ -n "${PUBLIC_IP:-}" ]; then
    printf '%s\n' "${PUBLIC_IP}"
    return 0
  fi

  local url ip
  for url in \
    "https://api.ipify.org" \
    "https://ipv4.icanhazip.com" \
    "https://checkip.amazonaws.com" \
    "https://ident.me" \
    "https://ipinfo.io/ip" \
    "https://ifconfig.me" \
    "http://ip.sb" \
    "http://4.ipw.cn"; do
    ip="$(curl -4 -fsS -m 6 "${url}" 2>/dev/null | tr -d ' \r\n\t' | head -c 64 || true)"
    if valid_public_ipv4 "${ip}"; then
      printf '%s\n' "${ip}"
      return 0
    fi
  done

  return 1
}

valid_public_ipv6() {
  local ip="${1:-}"
  local colons
  ip="${ip%%%*}"                                    # strip a %zone-id suffix
  ip="$(printf '%s' "${ip}" | tr 'A-F' 'a-f')"
  # Only hex digits and colons.
  printf '%s' "${ip}" | grep -Eq '^[0-9a-f:]+$' || return 1
  # No group may exceed 4 hex digits.
  printf '%s' "${ip}" | grep -Eq '[0-9a-f]{5,}' && return 1
  # Structural sanity: a '::' compressed form (2-7 colons) or a full 8-group
  # form (exactly 7 colons). This rejects junk like "abc:def".
  colons="$(printf '%s' "${ip}" | tr -cd ':' | wc -c | tr -d ' ')"
  if printf '%s' "${ip}" | grep -q '::'; then
    { [ "${colons}" -ge 2 ] && [ "${colons}" -le 7 ]; } || return 1
  else
    [ "${colons}" -eq 7 ] || return 1
  fi
  # Reject non-global ranges (loopback, unspecified, link-local, ULA, multicast,
  # documentation, IPv4-mapped, NAT64 well-known prefix).
  case "${ip}" in
    ::1|::) return 1 ;;
    fe8*|fe9*|fea*|feb*) return 1 ;;                # fe80::/10 link-local
    fc*|fd*) return 1 ;;                            # fc00::/7 unique local
    ff*) return 1 ;;                                # ff00::/8 multicast
    2001:db8:*|2001:0db8:*) return 1 ;;            # 2001:db8::/32 documentation
    ::ffff:*) return 1 ;;                           # ::ffff:0:0/96 IPv4-mapped
    64:ff9b:*) return 1 ;;                          # 64:ff9b::/96 NAT64
  esac
  return 0
}

# Detect a public IPv6 address (pure detector; the PUBLIC_IP override is
# handled by the orchestrator).
detect_public_ipv6() {
  local url ip
  for url in \
    "https://api6.ipify.org" \
    "https://ipv6.icanhazip.com" \
    "https://v6.ident.me" \
    "https://ipv6.ip.sb"; do
    ip="$(curl -6 -fsS -m 6 "${url}" 2>/dev/null | tr -d ' \r\n\t' | head -c 64 || true)"
    if valid_public_ipv6 "${ip}"; then
      printf '%s\n' "${ip}"
      return 0
    fi
  done

  return 1
}

# Rewrite an IPv6 literal in RFC 5952 canonical form (lowercase, no leading
# zeros, longest run of 2+ zero groups as "::"), which is also how Let's
# Encrypt and most clients print it. e.g. 2001:DB8:0:0:0:0:0:01 -> 2001:db8::1
# Input that is not a plain 8-group IPv6 address is returned unchanged.
canonical_ipv6() {
  local ip="${1:-}" head tail i n
  local -a h=() t=() g=()
  ip="${ip%%%*}"
  ip="$(printf '%s' "${ip}" | tr 'A-F' 'a-f')"
  printf '%s' "${ip}" | grep -Eq '^[0-9a-f:]+$' || { printf '%s' "$1"; return 0; }

  if [[ "${ip}" == *::* ]]; then
    head="${ip%%::*}"
    tail="${ip#*::}"
    [ -n "${head}" ] && IFS=: read -r -a h <<< "${head}"
    [ -n "${tail}" ] && IFS=: read -r -a t <<< "${tail}"
    n=$((8 - ${#h[@]} - ${#t[@]}))
    [ "${n}" -ge 1 ] || { printf '%s' "$1"; return 0; }
    g=("${h[@]}")
    for ((i = 0; i < n; i++)); do g+=(0); done
    g+=("${t[@]}")
  else
    IFS=: read -r -a g <<< "${ip}"
  fi
  [ "${#g[@]}" -eq 8 ] || { printf '%s' "$1"; return 0; }
  for i in "${!g[@]}"; do
    [ -n "${g[i]}" ] && [ "${#g[i]}" -le 4 ] || { printf '%s' "$1"; return 0; }
    g[i]="$(printf '%x' "$((16#${g[i]}))")"
  done

  # Longest run of zero groups (first one wins a tie); only runs of 2+.
  local best=-1 best_len=0 cur=-1 cur_len=0
  for ((i = 0; i < 8; i++)); do
    if [ "${g[i]}" = 0 ]; then
      [ "${cur}" -lt 0 ] && { cur="${i}"; cur_len=0; }
      cur_len=$((cur_len + 1))
      if [ "${cur_len}" -gt "${best_len}" ]; then best="${cur}"; best_len="${cur_len}"; fi
    else
      cur=-1
    fi
  done

  local out="" sep=""
  if [ "${best_len}" -ge 2 ]; then
    for ((i = 0; i < best; i++)); do out+="${sep}${g[i]}"; sep=":"; done
    out+="::"
    sep=""
    for ((i = best + best_len; i < 8; i++)); do out+="${sep}${g[i]}"; sep=":"; done
  else
    for ((i = 0; i < 8; i++)); do out+="${sep}${g[i]}"; sep=":"; done
  fi
  printf '%s' "${out}"
}

# Bracket an IPv6 literal for use in a URI/URL authority; leave IPv4 and
# hostnames untouched. e.g. 2001:db8::1 -> [2001:db8::1]; 1.2.3.4 -> 1.2.3.4
format_host_for_uri() {
  local host="${1:-}"
  case "${host}" in
    \[*\]) printf '%s' "${host}" ;;                # already bracketed
    *:*)   printf '[%s]' "${host}" ;;              # contains ':' -> IPv6
    *)     printf '%s' "${host}" ;;
  esac
}

# True if the argument looks like a DNS hostname (not a bare IPv4/IPv6 literal).
# Used for the PUBLIC_HOST override (e.g. a DDNS or static domain).
valid_domain() {
  local domain="${1:-}"
  [ -n "${domain}" ] || return 1
  [ "${#domain}" -le 253 ] || return 1
  # Exclude bare IPv4 / IPv6 literals so they are handled as addresses.
  printf '%s' "${domain}" | grep -Eq '^[0-9.]+$' && return 1
  printf '%s' "${domain}" | grep -Eq '^[0-9a-fA-F:]+$' && return 1
  # RFC 1035-style labels: letters/digits/hyphens, 1-63 chars each, no
  # leading/trailing hyphen; one or more dot-separated labels.
  printf '%s' "${domain}" | grep -Eq \
    '^([A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?)(\.[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?)*$'
}

urlencode() {
  local old_lc="${LC_ALL:-}"
  local LC_ALL=C
  local s="$1"
  local out=""
  local i c hex

  for ((i = 0; i < ${#s}; i++)); do
    c="${s:i:1}"
    case "${c}" in
      [a-zA-Z0-9.~_-]) out+="${c}" ;;
      *) printf -v hex '%%%02X' "'${c}"; out+="${hex}" ;;
    esac
  done

  if [ -n "${old_lc}" ]; then
    LC_ALL="${old_lc}"
  else
    unset LC_ALL || true
  fi
  printf '%s' "${out}"
}

base64_one_line() {
  if printf '' | base64 -w 0 >/dev/null 2>&1; then
    base64 -w 0
  else
    base64 | tr -d '\n'
  fi
}

load_kv_file_var() {
  local file="$1"
  local key="$2"

  [ -f "${file}" ] || {
    printf '\n'
    return 0
  }

  # Parse key=value files without sourcing them.
  awk -v key="${key}" '
    BEGIN {
      sq = sprintf("%c", 39)
      dq = sprintf("%c", 34)
    }
    {
      eq = index($0, "=")
      if (eq > 0 && substr($0, 1, eq - 1) == key) {
        value = substr($0, eq + 1)

        while (length(value) >= 2) {
          first = substr(value, 1, 1)
          last = substr(value, length(value), 1)
          if ((first == sq && last == sq) || (first == dq && last == dq)) {
            value = substr(value, 2, length(value) - 2)
          } else {
            break
          }
        }

        print value
        found = 1
        exit
      }
    }
    END {
      if (!found) print ""
    }
  ' "${file}" 2>/dev/null || printf '\n'
}

write_kv_env_file() {
  local file="$1"
  shift
  : > "${file}"
  while [ "$#" -gt 0 ]; do
    local key="$1"
    local value="$2"
    shift 2
    # Strip newlines (line-based env files cannot represent them) and escape
    # embedded single quotes using the POSIX '\'' idiom so the single-quoted
    # value stays valid for shell `source`, systemd EnvironmentFile, and the
    # load_kv_file_var reader. e.g. NODE_NAME="Bob's node" -> NODE_NAME='Bob'\''s node'
    value="${value//$'\n'/ }"
    local escaped=${value//\'/\'\\\'\'}
    printf "%s='%s'\n" "${key}" "${escaped}" >> "${file}"
  done
  chmod 600 "${file}"
}

# Set one KEY in a key=value file written by write_kv_env_file, keeping the
# other keys. Same quoting rules as write_kv_env_file.
set_kv_file_var() {
  local file="$1" key="$2" value="$3" tmp escaped
  value="${value//$'\n'/ }"
  escaped=${value//\'/\'\\\'\'}
  tmp="$(mktemp "${file}.XXXXXX")"
  if [ -f "${file}" ]; then
    grep -v "^${key}=" "${file}" > "${tmp}" || true
  fi
  printf "%s='%s'\n" "${key}" "${escaped}" >> "${tmp}"
  chmod 600 "${tmp}"
  mv -f "${tmp}" "${file}"
}

validate_port_number() {
  local name="$1"
  local value="$2"

  if ! printf '%s' "${value}" | grep -Eq '^[0-9]+$'; then
    echo "Error: ${name} must be a number between 1 and 65535, got: ${value}"
    exit 1
  fi

  if [ "${value}" -lt 1 ] || [ "${value}" -gt 65535 ]; then
    echo "Error: ${name} must be a number between 1 and 65535, got: ${value}"
    exit 1
  fi
}

# Validate the node port and (when subscription is enabled) the subscription
# port. Shared by the exit and relay commands.
validate_common_ports() {
  validate_port_number PORT "${PORT}"
  if is_true "${ENABLE_SUBSCRIPTION}"; then
    validate_port_number SUB_PORT "${SUB_PORT}"
  fi

  if is_true "${ENABLE_SUBSCRIPTION}" && [ "${SUB_PORT}" = "${PORT}" ]; then
    echo "SUB_PORT must be different from PORT. Current value: ${SUB_PORT}"
    exit 1
  fi
}

select_free_local_port() {
  local preferred="${1:-10808}"
  local port

  for port in "${preferred}" 10809 18080 28080 38080; do
    if ! ss -ltn 2>/dev/null | awk '{print $4}' | grep -Eq "(^|:)${port}$"; then
      printf '%s\n' "${port}"
      return 0
    fi
  done

  port=$((30000 + RANDOM % 20000))
  printf '%s\n' "${port}"
}

# render_template TEMPLATE_PATH VAR1 VAR2 ...
#
# Substitutes only the explicitly listed ${VAR} placeholders using envsubst.
# A whitelist is mandatory so that literal shell-style tokens in the template
# (e.g. nginx variables like $binary_remote_addr) are preserved untouched.
render_template() {
  local template="$1"
  shift

  if [ ! -f "${template}" ]; then
    echo "Error: template not found: ${template}" >&2
    exit 1
  fi
  if ! command -v envsubst >/dev/null 2>&1; then
    echo "Error: envsubst not found (install gettext-base)." >&2
    exit 1
  fi

  local whitelist="" name
  for name in "$@"; do
    # Export so envsubst can see the value; config values are not secrets
    # beyond what already lives in the environment.
    export "${name?}"
    whitelist+="\${${name}} "
  done

  envsubst "${whitelist}" < "${template}"
}

# Prepend an optional proxy/mirror prefix to a URL (empty prefix = unchanged).
apply_url_prefix() {
  local prefix="${1:-}" url="${2:-}"
  if [ -n "${prefix}" ]; then printf '%s%s' "${prefix}" "${url}"; else printf '%s' "${url}"; fi
}

# curl wrapper with retry, timeouts, and stall detection. Tunable via env:
# DOWNLOAD_RETRY, DOWNLOAD_RETRY_DELAY, CONNECT_TIMEOUT, MAX_TIME, SPEED_TIME, SPEED_LIMIT.
fetch_file() {
  local url="$1" output="$2"
  local -a opts=(
    -fL
    --retry "${DOWNLOAD_RETRY:-3}"
    --retry-delay "${DOWNLOAD_RETRY_DELAY:-2}"
    --connect-timeout "${CONNECT_TIMEOUT:-15}"
    --max-time "${MAX_TIME:-180}"
    --speed-time "${SPEED_TIME:-30}"
    --speed-limit "${SPEED_LIMIT:-1}"
  )
  # --retry-all-errors needs a newer curl (>= 7.71); add it only if supported.
  if curl --help all 2>/dev/null | grep -q -- '--retry-all-errors'; then
    opts+=(--retry-all-errors)
  fi
  curl "${opts[@]}" "${url}" -o "${output}"
}

install_required_packages() {
  local packages=(ca-certificates)

  command -v curl >/dev/null 2>&1 || packages+=(curl)
  command -v openssl >/dev/null 2>&1 || packages+=(openssl)
  command -v unzip >/dev/null 2>&1 || packages+=(unzip)
  command -v ss >/dev/null 2>&1 || packages+=(iproute2)
  command -v awk >/dev/null 2>&1 || packages+=(gawk)
  command -v grep >/dev/null 2>&1 || packages+=(grep)
  command -v timeout >/dev/null 2>&1 || packages+=(coreutils)
  command -v jq >/dev/null 2>&1 || packages+=(jq)
  command -v envsubst >/dev/null 2>&1 || packages+=(gettext-base)
  command -v getent >/dev/null 2>&1 || packages+=(passwd)
  command -v useradd >/dev/null 2>&1 || packages+=(passwd)
  command -v groupadd >/dev/null 2>&1 || packages+=(passwd)

  # Install nginx only when subscription hosting is enabled.
  if is_true "${ENABLE_SUBSCRIPTION:-false}"; then
    command -v nginx >/dev/null 2>&1 || packages+=(nginx)
  fi

  if ! command -v apt-get >/dev/null 2>&1; then
    echo "Error: RayLink currently supports Debian/Ubuntu (apt) only." >&2
    echo "This system has no apt-get. Use Ubuntu 24.04+ or Debian 12+." >&2
    exit 1
  fi
  apt-get update
  DEBIAN_FRONTEND=noninteractive apt-get install -y "${packages[@]}"

  # Optional: the QR code on the browser import page. qrencode lives in
  # Ubuntu's universe component, which some minimal images leave disabled,
  # so it must never fail the install (the page just has no QR code).
  if is_true "${ENABLE_SUBSCRIPTION:-false}" && ! command -v qrencode >/dev/null 2>&1; then
    DEBIAN_FRONTEND=noninteractive apt-get install -y qrencode >/dev/null 2>&1 \
      || echo "Note: qrencode is not available; the import page will have no QR code."
  fi
}

apply_tcp_tuning() {
  cat > /etc/sysctl.d/99-cloud-xray-tuning.conf <<'SYSCTL_EOF'
net.core.default_qdisc=fq
net.ipv4.tcp_congestion_control=bbr
net.ipv4.tcp_fastopen=3
net.ipv4.tcp_mtu_probing=1
net.core.rmem_max=16777216
net.core.wmem_max=16777216
net.core.somaxconn=4096
net.ipv4.tcp_max_syn_backlog=4096
SYSCTL_EOF
  sysctl --system >/dev/null 2>&1 || true
  if ! sysctl net.ipv4.tcp_congestion_control 2>/dev/null | grep -q bbr; then
    echo "Warning: BBR not activated. Kernel may not support it or provider may restrict it."
  fi
}

# (end of common.sh)
