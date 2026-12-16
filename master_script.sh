#!/usr/bin/env bash
# =============================================================================
#  master_script.sh — guided, gated server setup for Ubuntu Server 24.04 / 26.04
#
#  Components : Jitsi Meet (Docker) · ownCloud 10 (Docker) · OpenVPN (angristan)
#               WireGuard (wg-easy, Docker) · Nginx + Let's Encrypt front proxy
#  Hardening  : UFW · fail2ban · SSH · unattended-upgrades · Docker/UFW leak fix
#
#  Usage      : sudo bash master_script.sh            (interactive menu)
#               sudo bash master_script.sh --status   (dashboard only)
#               bash master_script.sh --help
# =============================================================================

MS_VERSION="1.1.0"

# ---- paths (overridable for testing) ----------------------------------------
MS_ETC="${MS_ETC:-/etc/master_script}"
MS_OPT="${MS_OPT:-/opt/master_script}"
MS_LOG="${MS_LOG:-/var/log/master_script.log}"
MS_STATE="$MS_ETC/state.conf"
MS_GATES="$MS_ETC/gates"
MS_BACKUP="$MS_ETC/backup"
MS_ACME_ROOT="/var/www/ms-acme"
MS_OVPN_CLIENTS="/root/ovpn-clients"
MS_SYSCTL="/etc/sysctl.d/99-master-script.conf"

STAGES=(preflight base harden proxy domains jitsi owncloud openvpn wireguard)
APPS=(jitsi owncloud openvpn wireguard)

declare -A STAGE_TITLE=(
  [preflight]="Pre-flight checks"      [base]="Base system + Docker"
  [harden]="Hardening (UFW, fail2ban, SSH)" [proxy]="Nginx + certbot proxy"
  [domains]="Domains & certificates"   [jitsi]="Jitsi Meet"
  [owncloud]="ownCloud 10"             [openvpn]="OpenVPN"
  [wireguard]="WireGuard (wg-easy)"
)
# Stages that must have passed before a stage unlocks
declare -A STAGE_DEPS=(
  [preflight]=""            [base]="preflight"     [harden]="base"
  [proxy]="harden"          [domains]="proxy"      [jitsi]="domains"
  [owncloud]="domains"      [openvpn]="harden"     [wireguard]="domains"
)

# ---- colours ------------------------------------------------------------------
if [[ -t 1 && -z "${NO_COLOR:-}" ]]; then
  C_R=$'\e[31m'; C_G=$'\e[32m'; C_Y=$'\e[33m'; C_B=$'\e[34m'
  C_C=$'\e[36m'; C_W=$'\e[97m'; C_D=$'\e[2m'; C_BOLD=$'\e[1m'; C_0=$'\e[0m'
else
  C_R=""; C_G=""; C_Y=""; C_B=""; C_C=""; C_W=""; C_D=""; C_BOLD=""; C_0=""
fi

# ---- output helpers -----------------------------------------------------------
_ts()    { date '+%F %T'; }
log()    { mkdir -p "$(dirname "$MS_LOG")" 2>/dev/null; printf '%s %s\n' "$(_ts)" "$*" >>"$MS_LOG" 2>/dev/null || true; }
info()   { printf '%s➜%s %s\n' "$C_C" "$C_0" "$*"; log "INFO  $*"; }
ok()     { printf '%s✔%s %s\n' "$C_G" "$C_0" "$*"; log "OK    $*"; }
warn()   { printf '%s⚠%s  %s\n' "$C_Y" "$C_0" "$*"; log "WARN  $*"; }
err()    { printf '%s✖%s %s\n' "$C_R" "$C_0" "$*" >&2; log "ERROR $*"; }
hr()     { printf '%s%s%s\n' "$C_D" "────────────────────────────────────────────────────────────" "$C_0"; }
title()  { echo; printf '%s%s %s %s\n' "$C_B$C_BOLD" "▌" "$*" "$C_0"; hr; }
pause()  { echo; read -r -p "  Press Enter to continue… " _ || true; }

# run "description" cmd args…  → output goes to the log; prints ✔ or ✖
run() {
  local desc="$1"; shift
  printf '  %s…%s %s' "$C_D" "$C_0" "$desc"
  log "RUN   $desc :: $*"
  if "$@" >>"$MS_LOG" 2>&1; then
    printf '\r  %s✔%s %s\n' "$C_G" "$C_0" "$desc"; return 0
  else
    local rc=$?
    printf '\r  %s✖%s %s %s(exit %s, see log)%s\n' "$C_R" "$C_0" "$desc" "$C_D" "$rc" "$C_0"
    log "FAIL  $desc (exit $rc)"; return "$rc"
  fi
}

# ---- input helpers ------------------------------------------------------------
# ask VAR "Question" "default"
ask() {
  local __v="$1" __q="$2" __def="${3:-}" __a
  if [[ -n "$__def" ]]; then read -r -p "  $__q [$__def]: " __a || true; __a="${__a:-$__def}"
  else read -r -p "  $__q: " __a || true; fi
  __a="${__a#"${__a%%[![:space:]]*}"}"; __a="${__a%"${__a##*[![:space:]]}"}"
  printf -v "$__v" '%s' "$__a"
}
# ask_yn "Question" [Y|N default]  → 0 for yes
ask_yn() {
  local q="$1" def="${2:-N}" a hint="[y/N]"
  [[ "$def" == "Y" ]] && hint="[Y/n]"
  read -r -p "  $q $hint: " a || true
  a="${a:-$def}"; [[ "$a" =~ ^[Yy] ]]
}
# ask_secret VAR "Question"  (asks twice; empty = auto-generate)
ask_secret() {
  local __v="$1" __q="$2" __a __b
  while true; do
    read -r -s -p "  $__q (Enter = generate): " __a || true; echo
    if [[ -z "$__a" ]]; then __a="$(gen_pass 20)"; info "Generated: ${C_W}$__a${C_0}  (save it now)"; break; fi
    if (( ${#__a} < 10 )); then warn "Use at least 10 characters."; continue; fi
    read -r -s -p "  Repeat: " __b || true; echo
    [[ "$__a" == "$__b" ]] && break; warn "Passwords don't match."
  done
  printf -v "$__v" '%s' "$__a"
}
# confirm_name "thing" → user must type it exactly
confirm_name() {
  local want="$1" a
  read -r -p "  Type ${C_BOLD}$want${C_0} to confirm: " a || true
  [[ "$a" == "$want" ]] || { warn "Not confirmed, nothing changed."; return 1; }
}

gen_pass() { local n="${1:-24}"; LC_ALL=C tr -dc 'A-Za-z0-9' </dev/urandom 2>/dev/null | head -c "$n"; }

valid_domain() { [[ "$1" =~ ^([a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?\.)+[a-zA-Z]{2,63}$ ]]; }
valid_email()  { [[ "$1" =~ ^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$ ]]; }
valid_port()   { [[ "$1" =~ ^[0-9]+$ ]] && (( $1 >= 1 && $1 <= 65535 )); }
valid_user()   { [[ "$1" =~ ^[a-zA-Z0-9._-]{2,64}$ ]]; }
valid_ipcidr() { [[ "$1" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}(/[0-9]{1,2})?$ || "$1" =~ ^[0-9a-fA-F:]+(/[0-9]{1,3})?$ ]]; }

# ---- state & gates ------------------------------------------------------------
ms_init_dirs() {
  mkdir -p "$MS_ETC" "$MS_GATES" "$MS_BACKUP" "$MS_OPT"
  chmod 700 "$MS_ETC" "$MS_OPT"
  touch "$MS_STATE"; chmod 600 "$MS_STATE"
  touch "$MS_LOG" 2>/dev/null && chmod 600 "$MS_LOG"
}
state_get() { [[ -f "$MS_STATE" ]] && grep -E "^$1=" "$MS_STATE" | tail -n1 | cut -d= -f2-; }
state_set() {
  local k="$1" v="$2" tmp
  tmp="$(mktemp)"; grep -vE "^$k=" "$MS_STATE" >"$tmp" 2>/dev/null || true
  printf '%s=%s\n' "$k" "$v" >>"$tmp"; cat "$tmp" >"$MS_STATE"; rm -f "$tmp"
}
state_del() {
  local k="$1" tmp; tmp="$(mktemp)"
  grep -vE "^$k=" "$MS_STATE" >"$tmp" 2>/dev/null || true; cat "$tmp" >"$MS_STATE"; rm -f "$tmp"
}
gate_ok()    { [[ -f "$MS_GATES/$1" ]]; }
gate_pass()  { date '+%F %T' >"$MS_GATES/$1"; printf '\n  %s%s ✔ GATE PASSED %s %s\n' "$C_G" "$C_BOLD" "$C_0" "${STAGE_TITLE[$1]:-$1}"; log "GATE  PASS $1"; }
gate_fail()  { printf '\n  %s%s ✖ GATE FAILED %s %s\n' "$C_R" "$C_BOLD" "$C_0" "${STAGE_TITLE[$1]:-$1}"; [[ -n "${2:-}" ]] && printf '    %sReason:%s %s\n' "$C_Y" "$C_0" "$2"; log "GATE  FAIL $1 ${2:-}"; }
gate_clear() { rm -f "$MS_GATES/$1"; log "GATE  CLEAR $1"; }
is_skipped() { [[ "$(state_get "SKIP_$1")" == "1" ]]; }

# missing_deps stage → prints the stages that are not yet passed
missing_deps() {
  local s="$1" d out=()
  for d in ${STAGE_DEPS[$s]}; do gate_ok "$d" || out+=("${STAGE_TITLE[$d]}"); done
  # every core stage before an app must also be done
  printf '%s' "${out[*]:-}"
}
is_unlocked() { [[ -z "$(missing_deps "$1")" ]]; }

backup_file() {
  local f="$1"; [[ -e "$f" ]] || return 0
  mkdir -p "$MS_BACKUP"
  cp -a "$f" "$MS_BACKUP/$(basename "$f").$(date +%Y%m%d-%H%M%S)"
}

# ---- system facts -------------------------------------------------------------
os_id()      { . /etc/os-release 2>/dev/null; echo "${ID:-unknown}"; }
os_version() { . /etc/os-release 2>/dev/null; echo "${VERSION_ID:-0}"; }
os_codename(){ . /etc/os-release 2>/dev/null; echo "${VERSION_CODENAME:-${UBUNTU_CODENAME:-}}"; }

public_ip() {
  local ip c
  ip="$(state_get PUBLIC_IP)"; [[ -n "$ip" && "${1:-}" != "--refresh" ]] && { echo "$ip"; return; }
  for c in "https://api.ipify.org" "https://ifconfig.me/ip" "https://icanhazip.com"; do
    ip="$(curl -4 -fsS --max-time 6 "$c" 2>/dev/null | tr -d '[:space:]')"
    [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] && break; ip=""
  done
  [[ -z "$ip" ]] && ip="$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src"){print $(i+1); exit}}')"
  echo "$ip"
}

# resolve_a domain → first IPv4 address
resolve_a() {
  local d="$1" r
  if command -v dig >/dev/null 2>&1; then r="$(dig +short A "$d" @1.1.1.1 2>/dev/null | grep -E '^[0-9.]+$' | head -n1)"; fi
  [[ -z "$r" ]] && r="$(getent ahostsv4 "$d" 2>/dev/null | awk 'NR==1{print $1}')"
  echo "$r"
}

ssh_port() {
  local p
  p="$(sshd -T 2>/dev/null | awk '$1=="port"{print $2; exit}')"
  echo "${p:-22}"
}

# port_busy port proto → 0 if something listens on it
port_busy() {
  local p="$1" proto="${2:-tcp}" flag="-ltnH"
  [[ "$proto" == "udp" ]] && flag="-lunH"
  ss "$flag" "sport = :$p" 2>/dev/null | grep -q .
}

# port_owner port proto → which ms component claimed it (from state)
port_owner() {
  local p="$1" proto="$2"
  grep -E "^PORT_[a-z]+=.*\b$p/$proto\b" "$MS_STATE" 2>/dev/null | head -n1 | sed -E 's/^PORT_([a-z]+)=.*/\1/'
}
port_claim()   { local c="$1"; shift; state_set "PORT_$c" "$*"; }
port_release() { state_del "PORT_$1"; }

# check_port_free comp port proto → refuses ports used by others
check_port_free() {
  local comp="$1" p="$2" proto="$3" owner
  owner="$(port_owner "$p" "$proto")"
  if [[ -n "$owner" && "$owner" != "$comp" ]]; then err "Port $p/$proto is already claimed by $owner."; return 1; fi
  if port_busy "$p" "$proto" && [[ "$owner" != "$comp" ]]; then
    err "Port $p/$proto is already in use on this server:"; ss -lnp "sport = :$p" 2>/dev/null | sed 's/^/    /' | head -n5
    return 1
  fi
  return 0
}

# ask_port VAR comp "label" default proto
ask_port() {
  local __v="$1" __comp="$2" __label="$3" __def="$4" __proto="$5" __p
  while true; do
    ask __p "$__label port ($__proto)" "$__def"
    valid_port "$__p" || { warn "Not a valid port."; continue; }
    check_port_free "$__comp" "$__p" "$__proto" && break
    warn "Choose a different port."
  done
  printf -v "$__v" '%s' "$__p"
}

has_ipv6()   { [[ -s /proc/net/if_inet6 ]]; }
docker_ok()  { command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; }
compose()    { local comp="$1"; shift; ( cd "$MS_OPT/$comp" && docker compose -p "ms-$comp" "$@" ); }
# running containers of a compose project
ctr_running() { docker ps --filter "label=com.docker.compose.project=ms-$1" --filter status=running -q 2>/dev/null | wc -l; }
ctr_total()   { docker ps -a --filter "label=com.docker.compose.project=ms-$1" -q 2>/dev/null | wc -l; }

# http_code domain [path] → status code via local nginx
http_code() {
  curl -s --noproxy '*' -o /dev/null -w '%{http_code}' --max-time 15 --resolve "$1:443:127.0.0.1" "https://$1${2:-/}" 2>/dev/null
}

cert_days_left() {
  local f="/etc/letsencrypt/live/$1/fullchain.pem" end
  [[ -f "$f" ]] || { echo ""; return; }
  end="$(openssl x509 -enddate -noout -in "$f" 2>/dev/null | cut -d= -f2)"
  [[ -z "$end" ]] && { echo ""; return; }
  echo $(( ( $(date -d "$end" +%s) - $(date +%s) ) / 86400 ))
}

# wait_until seconds "desc" cmd… → polls every 5 s
wait_until() {
  local t="$1" desc="$2" i=0; shift 2
  printf '  %s…%s %s ' "$C_D" "$C_0" "$desc"
  while (( i < t )); do
    if "$@" >/dev/null 2>&1; then printf '\r  %s✔%s %s (%ss)      \n' "$C_G" "$C_0" "$desc" "$i"; return 0; fi
    sleep 5; i=$((i+5)); printf '.'
  done
  printf '\r  %s✖%s %s (timed out after %ss)\n' "$C_R" "$C_0" "$desc" "$t"; return 1
}

# retry N cmd… → retries with 20 s, 40 s… back-off (registry rate limits, flaky mirrors)
retry() {
  local n="$1" i=1; shift
  until "$@"; do
    (( i >= n )) && return 1
    log "RETRY $i/$n in $((i*20))s: $*"; sleep $((i*20)); i=$((i+1))
  done
}

apt_install() {
  DEBIAN_FRONTEND=noninteractive apt-get install -y -q -o Dpkg::Options::=--force-confold "$@"
}

# =============================================================================
#  UFW helpers — every rule carries the comment "ms:<component>"
# =============================================================================
ufw_active() { ufw status 2>/dev/null | grep -q '^Status: active'; }

# ufw_open comp port proto [source]
ufw_open() {
  local comp="$1" port="$2" proto="$3" src="${4:-any}"
  if [[ "$src" == "any" ]]; then
    ufw allow proto "$proto" to any port "$port" comment "ms:$comp" >>"$MS_LOG" 2>&1
  else
    ufw allow proto "$proto" from "$src" to any port "$port" comment "ms:$comp" >>"$MS_LOG" 2>&1
  fi
}
# Forward rule so a Docker-published port passes the DOCKER-USER filter
ufw_route_open() {
  local comp="$1" port="$2" proto="$3"
  ufw route allow proto "$proto" from any to any port "$port" comment "ms:$comp" >>"$MS_LOG" 2>&1
}

# ufw_rule_numbers tag → rule numbers carrying "# ms:tag", highest first
ufw_rule_numbers() {
  ufw status numbered 2>/dev/null \
    | grep -E "# ms:$1[[:space:]]*\$" \
    | sed -nE 's/^\[ *([0-9]+)\].*/\1/p' | sort -rn
}
# ufw_close comp → deletes every rule of that component (v4 + v6)
ufw_close() {
  local comp="$1" n count=0
  while true; do
    n="$(ufw_rule_numbers "$comp" | head -n1)"
    [[ -z "$n" ]] && break
    ufw --force delete "$n" >>"$MS_LOG" 2>&1 || break
    count=$((count+1)); (( count > 100 )) && break
  done
  (( count > 0 )) && ok "Removed $count firewall rule(s) tagged ms:$comp"
  return 0
}
ufw_has() { [[ -n "$(ufw_rule_numbers "$1")" ]]; }

# ---- Docker/UFW leak fix (rules in /etc/ufw/after.rules) ----------------------
DOCKER_UFW_BEGIN="# BEGIN MS-UFW-DOCKER"
DOCKER_UFW_END="# END MS-UFW-DOCKER"
docker_ufw_fix_present() { grep -q "$DOCKER_UFW_BEGIN" /etc/ufw/after.rules 2>/dev/null; }
docker_ufw_fix_apply() {
  docker_ufw_fix_present && return 0
  backup_file /etc/ufw/after.rules
  cat >>/etc/ufw/after.rules <<EOF

$DOCKER_UFW_BEGIN
# Docker publishes ports through iptables and skips UFW. These rules send
# new inbound connections to containers through UFW's forward rules, so only
# ports opened with "ufw route allow" reach a container.
*filter
:ufw-user-forward - [0:0]
:ufw-docker-logging-deny - [0:0]
:DOCKER-USER - [0:0]
-A DOCKER-USER -j ufw-user-forward
-A DOCKER-USER -m conntrack --ctstate RELATED,ESTABLISHED -j RETURN
-A DOCKER-USER -m conntrack --ctstate INVALID -j DROP
-A DOCKER-USER -i docker0 -o docker0 -j ACCEPT
-A DOCKER-USER -j RETURN -s 10.0.0.0/8
-A DOCKER-USER -j RETURN -s 172.16.0.0/12
-A DOCKER-USER -j RETURN -s 192.168.0.0/16
-A DOCKER-USER -p udp -m udp --sport 53 --dport 1024:65535 -j RETURN
-A DOCKER-USER -j ufw-docker-logging-deny -m conntrack --ctstate NEW -d 192.168.0.0/16
-A DOCKER-USER -j ufw-docker-logging-deny -m conntrack --ctstate NEW -d 10.0.0.0/8
-A DOCKER-USER -j ufw-docker-logging-deny -m conntrack --ctstate NEW -d 172.16.0.0/12
-A DOCKER-USER -j RETURN
-A ufw-docker-logging-deny -m limit --limit 3/min --limit-burst 10 -j LOG --log-prefix "[UFW DOCKER BLOCK] "
-A ufw-docker-logging-deny -j DROP
COMMIT
$DOCKER_UFW_END
EOF
  ufw reload >>"$MS_LOG" 2>&1
}
docker_ufw_fix_remove() {
  docker_ufw_fix_present || return 0
  backup_file /etc/ufw/after.rules
  sed -i "/^$DOCKER_UFW_BEGIN\$/,/^$DOCKER_UFW_END\$/d" /etc/ufw/after.rules
  ufw_active && ufw reload >>"$MS_LOG" 2>&1
  return 0
}

# ---- IP forwarding (shared by both VPNs) --------------------------------------
vpn_forwarding_sync() {
  if [[ -f /etc/openvpn/server/server.conf ]] || (( $(ctr_total wireguard) > 0 )); then
    printf 'net.ipv4.ip_forward=1\nnet.ipv6.conf.all.forwarding=1\n' >"$MS_SYSCTL"
  else
    rm -f "$MS_SYSCTL"
  fi
  sysctl --system >>"$MS_LOG" 2>&1 || true
}

# =============================================================================
#  fail2ban helpers
# =============================================================================
F2B_DIR="/etc/fail2ban/jail.d"
f2b_jails() { fail2ban-client status 2>/dev/null | sed -n 's/.*Jail list:[[:space:]]*//p' | tr ',' '\n' | sed 's/^ *//;/^$/d'; }
f2b_reload() { fail2ban-client -t >>"$MS_LOG" 2>&1 && systemctl reload-or-restart fail2ban >>"$MS_LOG" 2>&1; }

f2b_write_base() {
  local sshp bt ft mr
  sshp="$(ssh_port)"
  bt="$(state_get F2B_BANTIME)";  bt="${bt:-1h}"
  ft="$(state_get F2B_FINDTIME)"; ft="${ft:-10m}"
  mr="$(state_get F2B_MAXRETRY)"; mr="${mr:-5}"
  cat >"$F2B_DIR/ms-base.conf" <<EOF
# managed by master_script — base settings
[DEFAULT]
bantime  = $bt
findtime = $ft
maxretry = $mr
banaction = ufw
banaction_allports = ufw
EOF
  cat >"$F2B_DIR/ms-ssh.conf" <<EOF
# managed by master_script — component: ssh
[sshd]
enabled  = true
port     = $sshp
backend  = systemd
mode     = aggressive

[recidive]
enabled  = true
backend  = auto
logpath  = /var/log/fail2ban.log
bantime  = 1w
findtime = 1d
maxretry = 5
EOF
  f2b_write_ignore
}
f2b_write_ignore() {
  local ips; ips="$(state_get F2B_IGNORE)"
  printf '# managed by master_script — whitelist\n[DEFAULT]\nignoreip = 127.0.0.1/8 ::1 %s\n' "$ips" >"$F2B_DIR/ms-zz-ignore.conf"
}
f2b_write_web() {
  cat >"$F2B_DIR/ms-web.conf" <<'EOF'
# managed by master_script — component: web (nginx)
[nginx-http-auth]
enabled  = true
backend  = auto
port     = http,https
logpath  = /var/log/nginx/error.log

[nginx-botsearch]
enabled  = true
backend  = auto
port     = http,https
logpath  = /var/log/nginx/*access.log
maxretry = 10
EOF
}

# =============================================================================
#  Nginx + certificate helpers
# =============================================================================
nginx_reload() {
  if nginx -t >>"$MS_LOG" 2>&1; then systemctl reload nginx >>"$MS_LOG" 2>&1; return $?; fi
  err "nginx -t failed — configuration NOT reloaded. Check: nginx -t"; return 1
}

# ensure_cert domain → issues/keeps a Let's Encrypt cert (webroot)
ensure_cert() {
  local d="$1" email ip a
  email="$(state_get LE_EMAIL)"
  if [[ -f "/etc/letsencrypt/live/$d/fullchain.pem" ]]; then ok "Certificate for $d already present ($(cert_days_left "$d") days left)"; return 0; fi
  ip="$(public_ip)"; a="$(resolve_a "$d")"
  if [[ "$a" != "$ip" ]]; then
    err "DNS for $d points to '${a:-nothing}', but this server is $ip."
    echo "    Create an A record:  $d  →  $ip   then wait a few minutes."
    if ! ask_yn "Try anyway (e.g. this server is behind NAT)?" N; then return 1; fi
  else
    ok "DNS: $d → $a"
  fi
  run "Requesting Let's Encrypt certificate for $d" \
    certbot certonly --webroot -w "$MS_ACME_ROOT" -d "$d" --non-interactive --agree-tos \
      -m "$email" --cert-name "$d" --deploy-hook "systemctl reload nginx" || return 1
  [[ -f "/etc/letsencrypt/live/$d/fullchain.pem" ]]
}

# nginx_site comp domain upstream_port [max_body]
nginx_site() {
  local comp="$1" d="$2" port="$3" body="${4:-64m}" f="/etc/nginx/sites-available/ms-$1.conf" l1 l2 h2=""
  if nginx_supports_http2_directive; then l1="listen 443 ssl;"; l2="listen [::]:443 ssl;"; h2="http2 on;"
  else l1="listen 443 ssl http2;"; l2="listen [::]:443 ssl http2;"; fi
  has_ipv6 || l2=""
  cat >"$f" <<EOF
# managed by master_script — component: $comp
server {
    $l1
    $l2
    $h2
    server_name $d;

    ssl_certificate     /etc/letsencrypt/live/$d/fullchain.pem;
    ssl_certificate_key /etc/letsencrypt/live/$d/privkey.pem;

    include /etc/nginx/snippets/ms-ssl.conf;
    include /etc/nginx/snippets/ms-security-headers.conf;
    client_max_body_size $body;
    access_log /var/log/nginx/ms-$comp.access.log;
    error_log  /var/log/nginx/ms-$comp.error.log;

    location / {
        proxy_pass http://127.0.0.1:$port;
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto https;
        proxy_set_header X-Forwarded-Host \$host;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection \$ms_connection_upgrade;
        proxy_read_timeout 3600s;
        proxy_send_timeout 3600s;
        proxy_buffering off;
        proxy_request_buffering off;
    }
}
EOF
  ln -sf "$f" "/etc/nginx/sites-enabled/ms-$comp.conf"
  nginx_reload
}
nginx_site_remove() {
  local comp="$1"
  rm -f "/etc/nginx/sites-enabled/ms-$comp.conf" "/etc/nginx/sites-available/ms-$comp.conf"
  command -v nginx >/dev/null 2>&1 && nginx_reload
  return 0
}
cert_remove() {
  local d="$1"; [[ -z "$d" ]] && return 0
  [[ -d "/etc/letsencrypt/live/$d" ]] || return 0
  run "Deleting certificate $d" certbot delete --cert-name "$d" --non-interactive
}

# ask_domain VAR comp "label" suggestion
ask_domain() {
  local __v="$1" __comp="$2" __label="$3" __def="$4" __d __other
  while true; do
    ask __d "$__label domain (FQDN)" "$__def"
    valid_domain "$__d" || { warn "That doesn't look like a domain name."; continue; }
    __other="$(grep -E "^DOMAIN_[a-z]+=$__d\$" "$MS_STATE" | grep -v "^DOMAIN_$__comp=" | head -n1 | sed -E 's/^DOMAIN_([a-z]+)=.*/\1/')"
    [[ -n "$__other" ]] && { warn "$__d is already used by $__other. Each service needs its own subdomain."; continue; }
    break
  done
  printf -v "$__v" '%s' "$__d"
}
suggest_domain() {  # suggest_domain prefix
  local base; base="$(state_get BASE_DOMAIN)"; [[ -n "$base" ]] && echo "$1.$base"
}

# =============================================================================
#  STAGE 0 — Pre-flight
# =============================================================================
stage_preflight() {
  title "Stage 0 · Pre-flight checks"
  local fail=0 v mem cpu disk ip a

  # OS
  v="$(os_version)"
  if [[ "$(os_id)" != "ubuntu" ]]; then err "Not Ubuntu ($(os_id)). This script supports Ubuntu Server 24.04 and 26.04 only."; fail=1
  elif [[ "$v" == "24.04" || "$v" == "26.04" ]]; then ok "Ubuntu $v LTS"
  elif [[ "${v%%.*}" -ge 24 && "${v%%.*}" -le 26 ]]; then warn "Ubuntu $v is not an LTS release; supported targets are 24.04 and 26.04."; ask_yn "Continue anyway?" N || fail=1
  else err "Ubuntu $v is not supported (24.04 or 26.04 required)."; fail=1; fi

  # Resources
  mem=$(( $(awk '/MemTotal/{print $2}' /proc/meminfo) / 1024 ))
  cpu=$(nproc)
  disk=$(df -BG --output=avail / | tail -n1 | tr -dc '0-9')
  if (( mem < 1800 )); then err "RAM ${mem} MB — at least 2 GB is required."; fail=1
  elif (( mem < 3800 )); then warn "RAM ${mem} MB — Jitsi + ownCloud together need 4 GB+ (8 GB recommended)."; ask_yn "Accept and continue?" N || fail=1
  else ok "RAM ${mem} MB"; fi
  if (( cpu < 2 )); then warn "$cpu vCPU — 2+ recommended for video meetings."; else ok "$cpu vCPU"; fi
  if (( disk < 10 )); then err "Only ${disk} GB free on / — 10 GB minimum."; fail=1
  elif (( disk < 30 )); then warn "${disk} GB free on / — 40 GB+ recommended if ownCloud stores files here."
  else ok "${disk} GB free on /"; fi

  (( fail )) && { gate_fail preflight "System requirements not met."; return 1; }

  # Basic tools
  run "Refreshing package lists" apt-get update -q || { gate_fail preflight "apt-get update failed (network or mirror problem)."; return 1; }
  run "Installing basic tools (curl, dig, openssl, jq, git)" apt_install curl ca-certificates dnsutils iproute2 openssl jq git gnupg tar || { gate_fail preflight "Could not install basic tools."; return 1; }

  # Internet
  for a in https://download.docker.com https://api.github.com https://raw.githubusercontent.com https://acme-v02.api.letsencrypt.org/directory; do
    if curl -fsS -o /dev/null --max-time 10 "$a"; then ok "Reachable: $a"; else err "Cannot reach $a"; fail=1; fi
  done

  # Public IP
  ip="$(public_ip --refresh)"
  if [[ -z "$ip" ]]; then err "Could not detect the public IPv4 address."; fail=1
  else
    info "Detected public IPv4: ${C_W}$ip${C_0}"
    ask a "Public IPv4 of this server" "$ip"
    if [[ "$a" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then state_set PUBLIC_IP "$a"; ok "Public IP set to $a"; else err "Invalid IP."; fail=1; fi
  fi

  # Time sync
  if [[ "$(timedatectl show -p NTPSynchronized --value 2>/dev/null)" == "yes" ]]; then ok "Clock is synchronised (NTP)"
  else
    warn "Clock not synchronised — enabling NTP (needed for certificates and 2FA)."
    timedatectl set-ntp true >>"$MS_LOG" 2>&1 || true
  fi

  # Ports 80/443
  for a in 80 443; do
    if port_busy "$a" tcp && ! ss -ltnpH "sport = :$a" 2>/dev/null | grep -q nginx; then
      err "Port $a/tcp is used by another program:"; ss -ltnp "sport = :$a" | sed 's/^/    /'; fail=1
    else ok "Port $a/tcp is free for the proxy"; fi
  done

  (( fail )) && { gate_fail preflight "Fix the items marked ✖ and run this stage again."; return 1; }
  gate_pass preflight
}

# =============================================================================
#  STAGE 1 — Base system + Docker
# =============================================================================
stage_base() {
  title "Stage 1 · Base system + Docker"
  run "Upgrading installed packages" env DEBIAN_FRONTEND=noninteractive apt-get -y -q -o Dpkg::Options::=--force-confold full-upgrade \
    || { gate_fail base "Package upgrade failed."; return 1; }
  run "Installing helper packages" apt_install unzip lsb-release ssl-cert python3-systemd \
    || { gate_fail base "Could not install helper packages."; return 1; }

  if docker_ok && docker compose version >/dev/null 2>&1; then
    ok "Docker already installed: $(docker --version | cut -d, -f1)"
  else
    local cn repo_cn; cn="$(os_codename)"; repo_cn="$cn"
    if ! curl -fsI --max-time 10 "https://download.docker.com/linux/ubuntu/dists/$cn/Release" >/dev/null 2>&1; then
      warn "Docker has no repository for '$cn' yet — using the 24.04 (noble) repository."
      repo_cn="noble"
    fi
    install -m 0755 -d /etc/apt/keyrings
    run "Adding Docker's signing key" curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc \
      || { gate_fail base "Could not download Docker's key."; return 1; }
    chmod a+r /etc/apt/keyrings/docker.asc
    cat >/etc/apt/sources.list.d/docker.sources <<EOF
Types: deb
URIs: https://download.docker.com/linux/ubuntu
Suites: $repo_cn
Components: stable
Architectures: $(dpkg --print-architecture)
Signed-By: /etc/apt/keyrings/docker.asc
EOF
    run "Refreshing package lists" apt-get update -q || { gate_fail base "apt-get update failed after adding Docker repo."; return 1; }
    run "Installing Docker Engine + Compose plugin" apt_install docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin \
      || { gate_fail base "Docker installation failed."; return 1; }
  fi

  if [[ ! -f /etc/docker/daemon.json ]]; then
    mkdir -p /etc/docker
    printf '{\n  "log-driver": "json-file",\n  "log-opts": { "max-size": "10m", "max-file": "3" }\n}\n' >/etc/docker/daemon.json
    info "Docker log rotation configured (10 MB × 3 per container)."
  fi
  run "Enabling and starting Docker" systemctl enable --now docker
  systemctl restart docker >>"$MS_LOG" 2>&1 || true

  # Gate
  if run "Gate check: docker run hello-world" docker run --rm hello-world && docker compose version >/dev/null 2>&1; then
    docker image rm hello-world >/dev/null 2>&1 || true
    [[ -f /var/run/reboot-required ]] && warn "A reboot is recommended (kernel/library updates). You can reboot later and re-run this script."
    gate_pass base
  else
    gate_fail base "Docker is installed but cannot run containers."; return 1
  fi
}

# =============================================================================
#  STAGE 2 — Hardening
# =============================================================================
ssh_key_count() {
  local n=0 f
  for f in /root/.ssh/authorized_keys /home/*/.ssh/authorized_keys; do
    [[ -s "$f" ]] && n=$(( n + $(grep -cE '^(ssh-|ecdsa-|sk-)' "$f" 2>/dev/null || echo 0) ))
  done
  echo "$n"
}
ssh_apply() {   # writes the drop-in from state and restarts ssh safely
  local port pw f=/etc/ssh/sshd_config.d/00-ms-hardening.conf
  port="$(state_get SSH_PORT)"; port="${port:-22}"
  pw="$(state_get SSH_PASSWORD_AUTH)"; pw="${pw:-yes}"
  backup_file "$f"
  cat >"$f" <<EOF
# managed by master_script — SSH hardening
Port $port
PermitRootLogin prohibit-password
PasswordAuthentication $pw
KbdInteractiveAuthentication no
PermitEmptyPasswords no
MaxAuthTries 3
LoginGraceTime 30
X11Forwarding no
AllowAgentForwarding no
ClientAliveInterval 300
ClientAliveCountMax 2
EOF
  if ! sshd -t >>"$MS_LOG" 2>&1; then
    err "sshd config test failed — reverting."; rm -f "$f"
    local last; last="$(ls -1t "$MS_BACKUP"/00-ms-hardening.conf.* 2>/dev/null | head -n1)"
    [[ -n "$last" ]] && cp -a "$last" "$f"
    return 1
  fi
  systemctl daemon-reload
  if systemctl is-active --quiet ssh.socket; then
    systemctl restart ssh.socket >>"$MS_LOG" 2>&1; systemctl restart ssh >>"$MS_LOG" 2>&1 || true
  else
    systemctl restart ssh >>"$MS_LOG" 2>&1 || systemctl restart sshd >>"$MS_LOG" 2>&1
  fi
  sleep 2
  port_busy "$port" tcp
}
# delete one ufw rule: tag + port/proto
ufw_close_port() {
  local tag="$1" port="$2" proto="$3" n
  while n="$(ufw status numbered | grep -E "\] $port/$proto .*# ms:${tag}[[:space:]]*\$" | sed -nE 's/^\[ *([0-9]+)\].*/\1/p' | head -n1)"; [[ -n "$n" ]]; do
    ufw --force delete "$n" >>"$MS_LOG" 2>&1 || break
  done
}

harden_ssh() {
  title "SSH hardening"
  local cur new keys ip
  cur="$(ssh_port)"; info "SSH currently listens on port ${C_W}$cur${C_0}"
  ask_port new ssh "SSH" "$cur" tcp
  state_set SSH_PORT "$new"
  if [[ "$new" != "$cur" ]]; then
    ufw_open ssh "$new" tcp; ok "Firewall: allowed $new/tcp for SSH (old port $cur stays open until you confirm)."
  fi

  keys="$(ssh_key_count)"
  if (( keys == 0 )); then
    warn "No SSH public keys found in authorized_keys — password login stays ON to avoid locking you out."
    state_set SSH_PASSWORD_AUTH yes
  else
    ok "$keys SSH public key(s) found."
    if ask_yn "Turn OFF password login (key-only)?" Y; then
      echo "    ${C_Y}Open a NEW terminal now and log in with your key (keep this one open).${C_0}"
      if ask_yn "Did the key login work in the new window?" N; then state_set SSH_PASSWORD_AUTH no
      else warn "Keeping password login ON."; state_set SSH_PASSWORD_AUTH yes; fi
    else state_set SSH_PASSWORD_AUTH yes; fi
  fi

  if ! ssh_apply; then err "SSH change failed; previous settings kept."; return 1; fi
  ok "SSH hardened (root key-only, MaxAuthTries 3, no X11, password login: $(state_get SSH_PASSWORD_AUTH))"

  if [[ "$new" != "$cur" ]]; then
    echo "    ${C_Y}Test now in a NEW terminal:  ssh -p $new <user>@$(public_ip)${C_0}"
    if ask_yn "Did logging in on port $new work?" N; then
      ufw_close_port ssh "$cur" tcp; ok "Closed old SSH port $cur."
    else
      warn "Old port $cur stays open. Remove it later in Firewall menu once port $new works."
    fi
  fi
  f2b_write_base; f2b_reload
  ip="${SSH_CLIENT%% *}"
  [[ -n "$ip" ]] && info "You're connected from $ip."
  return 0
}

harden_unattended() {
  run "Installing unattended-upgrades" apt_install unattended-upgrades || return 1
  cat >/etc/apt/apt.conf.d/20auto-upgrades <<'EOF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
APT::Periodic::AutocleanInterval "7";
EOF
  local t
  ask t "Automatic reboot time when updates need it (HH:MM, empty = never)" ""
  if [[ "$t" =~ ^([01][0-9]|2[0-3]):[0-5][0-9]$ ]]; then
    printf 'Unattended-Upgrade::Automatic-Reboot "true";\nUnattended-Upgrade::Automatic-Reboot-Time "%s";\n' "$t" >/etc/apt/apt.conf.d/52ms-unattended
    ok "Security updates on; automatic reboot at $t when required."
  else
    printf 'Unattended-Upgrade::Automatic-Reboot "false";\n' >/etc/apt/apt.conf.d/52ms-unattended
    ok "Security updates on; no automatic reboot."
  fi
  systemctl enable --now unattended-upgrades >>"$MS_LOG" 2>&1 || true
}

stage_harden() {
  title "Stage 2 · Hardening"
  local sp ip
  run "Installing UFW and fail2ban" apt_install ufw fail2ban python3-systemd || { gate_fail harden "Package install failed."; return 1; }

  # UFW — SSH allowed BEFORE enabling
  sp="$(ssh_port)"
  state_set SSH_PORT "$sp"
  ufw default deny incoming >>"$MS_LOG" 2>&1
  ufw default allow outgoing >>"$MS_LOG" 2>&1
  ufw default deny routed >>"$MS_LOG" 2>&1
  ufw_has ssh || ufw_open ssh "$sp" tcp
  ok "Firewall: SSH $sp/tcp allowed (tag ms:ssh)"
  port_claim ssh "$sp/tcp"
  if ! ufw_active; then
    run "Enabling UFW" ufw --force enable || { gate_fail harden "UFW could not be enabled."; return 1; }
  fi

  if ask_yn "Apply the Docker/UFW leak fix (recommended: containers can't bypass the firewall)?" Y; then
    docker_ufw_fix_apply && ok "Docker/UFW leak fix active."; state_set DOCKER_UFW_FIX 1
  else state_set DOCKER_UFW_FIX 0; warn "Docker-published ports will bypass UFW."; fi

  # fail2ban
  ip="${SSH_CLIENT%% *}"
  if [[ -n "$ip" ]] && ask_yn "Whitelist your current IP $ip in fail2ban?" Y; then state_set F2B_IGNORE "$ip"; fi
  f2b_write_base
  systemctl enable fail2ban >>"$MS_LOG" 2>&1
  run "Starting fail2ban" systemctl restart fail2ban || { gate_fail harden "fail2ban did not start (fail2ban-client -t)."; return 1; }

  # SSH + updates
  if ask_yn "Harden SSH now (port, key-only login, limits)?" Y; then harden_ssh || true; fi
  if ask_yn "Enable automatic security updates?" Y; then harden_unattended || true; fi

  if verify_harden; then gate_pass harden; else gate_fail harden "$VERIFY_MSG"; return 1; fi
}

VERIFY_MSG=""
verify_harden() {
  local sp; sp="$(ssh_port)"
  ufw_active || { VERIFY_MSG="UFW is not active."; return 1; }
  ufw status | grep -qE "^$sp/tcp .*ALLOW" || { VERIFY_MSG="No UFW rule allows SSH port $sp."; return 1; }
  systemctl is-active --quiet fail2ban || { VERIFY_MSG="fail2ban is not running."; return 1; }
  f2b_jails | grep -qx sshd || { VERIFY_MSG="fail2ban sshd jail is not active."; return 1; }
  port_busy "$sp" tcp || { VERIFY_MSG="SSH is not listening on $sp."; return 1; }
  VERIFY_MSG="ufw on · fail2ban $(f2b_jails | wc -l) jails · ssh :$sp"
}

# =============================================================================
#  STAGE 3 — Nginx + certbot
# =============================================================================
nginx_supports_http2_directive() {
  local v; v="$(nginx -v 2>&1 | sed -nE 's#.*nginx/([0-9.]+).*#\1#p')"
  [[ -n "$v" ]] && [[ "$(printf '%s\n1.25.1\n' "$v" | sort -V | head -n1)" == "1.25.1" ]]
}
stage_proxy() {
  title "Stage 3 · Nginx + certbot"
  run "Installing Nginx, certbot and ssl-cert" apt_install nginx certbot ssl-cert || { gate_fail proxy "Package install failed."; return 1; }
  mkdir -p "$MS_ACME_ROOT/.well-known/acme-challenge"
  if [[ -e /etc/nginx/sites-enabled/default ]]; then backup_file /etc/nginx/sites-available/default; rm -f /etc/nginx/sites-enabled/default; fi

  cat >/etc/nginx/conf.d/ms-base.conf <<'EOF'
# managed by master_script (TLS settings live in snippets/ms-ssl.conf, per server,
# because Ubuntu's nginx.conf already sets ssl_protocols/ssl_prefer_server_ciphers)
server_tokens off;
map $http_upgrade $ms_connection_upgrade { default upgrade; '' close; }
EOF
  cat >/etc/nginx/snippets/ms-ssl.conf <<'EOF'
# managed by master_script
ssl_protocols TLSv1.2 TLSv1.3;
ssl_prefer_server_ciphers off;
ssl_session_cache shared:MS_SSL:10m;
ssl_session_timeout 1d;
ssl_session_tickets off;
EOF
  cat >/etc/nginx/snippets/ms-security-headers.conf <<'EOF'
# managed by master_script
add_header Strict-Transport-Security "max-age=63072000" always;
EOF
  local v6_80="" v6_443=""
  if has_ipv6; then v6_80="listen [::]:80 default_server;"; v6_443="listen [::]:443 ssl default_server;"; fi
  cat >/etc/nginx/sites-available/ms-00-default.conf <<EOF
# managed by master_script — catch-all + ACME challenges
server {
    listen 80 default_server;
    $v6_80
    server_name _;
    location ^~ /.well-known/acme-challenge/ { root $MS_ACME_ROOT; default_type text/plain; }
    location / { return 301 https://\$host\$request_uri; }
}
server {
    listen 443 ssl default_server;
    $v6_443
    server_name _;
    ssl_certificate     /etc/ssl/certs/ssl-cert-snakeoil.pem;
    ssl_certificate_key /etc/ssl/private/ssl-cert-snakeoil.key;
    include /etc/nginx/snippets/ms-ssl.conf;
    return 444;
}
EOF
  ln -sf /etc/nginx/sites-available/ms-00-default.conf /etc/nginx/sites-enabled/ms-00-default.conf
  nginx_reload || { gate_fail proxy "nginx -t failed."; return 1; }
  systemctl enable --now nginx >>"$MS_LOG" 2>&1; systemctl reload nginx >>"$MS_LOG" 2>&1
  systemctl enable --now certbot.timer >>"$MS_LOG" 2>&1 || true

  ufw_has web || { ufw_open web 80 tcp; ufw_open web 443 tcp; }
  port_claim web "80/tcp 443/tcp"
  ok "Firewall: 80/tcp and 443/tcp allowed (tag ms:web)"
  f2b_write_web; f2b_reload || warn "fail2ban reload failed — check fail2ban-client -t"

  if verify_proxy; then gate_pass proxy; else gate_fail proxy "$VERIFY_MSG"; return 1; fi
}
verify_proxy() {
  systemctl is-active --quiet nginx || { VERIFY_MSG="nginx is not running."; return 1; }
  nginx -t >/dev/null 2>&1 || { VERIFY_MSG="nginx -t reports an error."; return 1; }
  { port_busy 80 tcp && port_busy 443 tcp; } || { VERIFY_MSG="nginx is not listening on 80/443."; return 1; }
  ufw_has web || { VERIFY_MSG="UFW rules for 80/443 are missing."; return 1; }
  VERIFY_MSG="nginx $(nginx -v 2>&1 | sed -nE 's#.*nginx/([0-9.]+).*#\1#p') · 80/443 open"
}

# =============================================================================
#  STAGE 4 — Domains & certificates
# =============================================================================
stage_domains() {
  title "Stage 4 · Domains & certificates"
  local base email d comp prefix name count=0 bad=0
  echo "  Each web service gets its own subdomain with an A record → $(public_ip)."
  echo
  while true; do ask base "Your main domain (e.g. example.com)" "$(state_get BASE_DOMAIN)"; valid_domain "$base" && break; warn "Invalid domain."; done
  state_set BASE_DOMAIN "$base"
  while true; do ask email "E-mail for Let's Encrypt expiry notices" "$(state_get LE_EMAIL)"; valid_email "$email" && break; warn "Invalid e-mail."; done
  state_set LE_EMAIL "$email"

  for comp in jitsi owncloud wireguard; do
    case "$comp" in jitsi) prefix=meet; name="Jitsi Meet";; owncloud) prefix=cloud; name="ownCloud";; wireguard) prefix=vpn; name="WireGuard web UI";; esac
    echo
    if ask_yn "Will you install ${C_BOLD}$name${C_0}?" Y; then
      d="$(state_get "DOMAIN_$comp")"
      ask_domain d "$comp" "$name" "${d:-$prefix.$base}"
      state_set "DOMAIN_$comp" "$d"
      if ensure_cert "$d"; then count=$((count+1)); else bad=$((bad+1)); err "No certificate for $d yet."; fi
    else
      info "Skipping $name domain."
    fi
  done

  if (( bad > 0 )); then gate_fail domains "$bad domain(s) have no certificate. Fix DNS and run this stage again."; return 1; fi
  (( count == 0 )) && warn "No web domains chosen — only OpenVPN can be installed."
  gate_pass domains
}
verify_domains() {
  local comp d n=0 min=9999 days
  for comp in jitsi owncloud wireguard; do
    d="$(state_get "DOMAIN_$comp")"; [[ -z "$d" ]] && continue
    days="$(cert_days_left "$d")"; [[ -z "$days" ]] && { VERIFY_MSG="$d has no certificate"; return 1; }
    n=$((n+1)); (( days < min )) && min=$days
  done
  if (( n == 0 )); then VERIFY_MSG="no web domains"; return 0; fi
  VERIFY_MSG="$n cert(s), nearest expiry in $min days"
  (( min < 15 )) && return 2
  return 0
}

# =============================================================================
#  helpers shared by app stages
# =============================================================================
# set_env file KEY value → replaces "KEY=" or "#KEY=" line, else appends
set_env() {
  local f="$1" k="$2" v="$3" esc
  esc="$(printf '%s' "$v" | sed -e 's/[\/&|]/\\&/g')"
  if grep -qE "^#?[[:space:]]*$k=" "$f"; then
    sed -i -E "0,/^#?[[:space:]]*$k=.*/s|^#?[[:space:]]*$k=.*|$k=$esc|" "$f"
  else
    printf '%s=%s\n' "$k" "$v" >>"$f"
  fi
}
get_env() { grep -E "^$2=" "$1" 2>/dev/null | tail -n1 | cut -d= -f2-; }

require_unlocked() {
  local m; m="$(missing_deps "$1")"
  [[ -z "$m" ]] && return 0
  warn "🔒 ${STAGE_TITLE[$1]} is locked — finish first: $m"; return 1
}

latest_gh_tag() {  # latest_gh_tag owner/repo grep-regex
  local repo="$1" re="$2" t
  t="$(curl -fsSL --max-time 15 "https://api.github.com/repos/$repo/releases/latest" 2>/dev/null | jq -r '.tag_name // empty' 2>/dev/null)"
  if [[ -z "$t" || ! "$t" =~ $re ]]; then
    t="$(git ls-remote --tags --refs "https://github.com/$repo.git" 2>/dev/null | awk -F/ '{print $NF}' | grep -E "$re" | sort -V | tail -n1)"
  fi
  echo "$t"
}

# =============================================================================
#  STAGE 5 — Jitsi Meet (docker-jitsi-meet)
# =============================================================================
JITSI_XMPP_DOMAIN="meet.jitsi"
jitsi_prosody() { compose jitsi exec -T prosody prosodyctl --config /config/prosody.cfg.lua "$@"; }
jitsi_accounts_dir() { echo "$MS_OPT/jitsi/cfg/prosody/config/data/meet%2ejitsi/accounts"; }

jitsi_fetch_release() {  # jitsi_fetch_release tag destdir (tarball, falls back to git clone)
  local tag="$1" dst="$2" tmp; tmp="$(mktemp -d)"
  mkdir -p "$dst"
  if curl -fsSL -o "$tmp/j.tgz" "https://github.com/jitsi/docker-jitsi-meet/archive/refs/tags/$tag.tar.gz" >>"$MS_LOG" 2>&1 \
     && tar -xzf "$tmp/j.tgz" -C "$dst" --strip-components=1; then
    ok "Downloaded docker-jitsi-meet $tag"
  elif run "Downloading docker-jitsi-meet $tag (git)" git clone -q --depth 1 --branch "$tag" https://github.com/jitsi/docker-jitsi-meet.git "$tmp/src"; then
    rm -rf "$tmp/src/.git"; cp -a "$tmp/src/." "$dst/"
  else
    rm -rf "$tmp"; return 1
  fi
  rm -rf "$tmp"
}

stage_jitsi() {
  title "Stage 5 · Jitsi Meet"
  require_unlocked jitsi || return 1
  local d tag dir="$MS_OPT/jitsi" env jvb user pass tz

  d="$(state_get DOMAIN_jitsi)"; [[ -z "$d" ]] && d="$(suggest_domain meet)"
  ask_domain d jitsi "Jitsi" "$d"; state_set DOMAIN_jitsi "$d"
  ensure_cert "$d" || { gate_fail jitsi "No certificate for $d."; return 1; }
  jvb="$(state_get JITSI_JVB_PORT)"
  ask_port jvb jitsi "Jitsi media (JVB)" "${jvb:-10000}" udp
  check_port_free jitsi 8000 tcp || { gate_fail jitsi "Internal port 127.0.0.1:8000 is taken."; return 1; }

  tag="$(latest_gh_tag jitsi/docker-jitsi-meet '^stable-[0-9]+(-[0-9]+)?$')"
  [[ -z "$tag" ]] && { gate_fail jitsi "Could not find the latest stable release on GitHub."; return 1; }
  info "Latest stable release: ${C_W}$tag${C_0}"

  if [[ -f "$dir/.env" ]]; then
    warn "An existing Jitsi folder was found ($dir) — keeping its .env and config."
  else
    jitsi_fetch_release "$tag" "$dir" || { gate_fail jitsi "Download failed."; return 1; }
    cp "$dir/env.example" "$dir/.env"
    ( cd "$dir" && bash ./gen-passwords.sh ) >>"$MS_LOG" 2>&1 || { gate_fail jitsi "gen-passwords.sh failed."; return 1; }
  fi
  echo "$tag" >"$dir/.ms-release"
  env="$dir/.env"
  tz="$(timedatectl show -p Timezone --value 2>/dev/null)"; tz="${tz:-UTC}"
  set_env "$env" CONFIG "$dir/cfg"
  set_env "$env" HTTP_PORT "127.0.0.1:8000"
  set_env "$env" HTTPS_PORT "127.0.0.1:8443"
  set_env "$env" TZ "$tz"
  set_env "$env" PUBLIC_URL "https://$d"
  set_env "$env" JVB_ADVERTISE_IPS "$(public_ip)"
  set_env "$env" JVB_PORT "$jvb"
  set_env "$env" ENABLE_LETSENCRYPT 0
  set_env "$env" ENABLE_HTTP_REDIRECT 0
  set_env "$env" ENABLE_AUTH 1
  set_env "$env" AUTH_TYPE internal
  set_env "$env" ENABLE_GUESTS 1
  set_env "$env" ENABLE_LOBBY 1
  set_env "$env" ENABLE_PREJOIN_PAGE 1
  chmod 600 "$env"
  mkdir -p "$dir"/cfg/{web,transcripts,prosody/config,prosody/prosody-plugins-custom,jicofo,jvb,jigasi,jibri}

  run "Pulling Jitsi images (this can take a few minutes)" retry 3 compose jitsi pull || { gate_fail jitsi "Image pull failed."; return 1; }
  run "Starting Jitsi containers" compose jitsi up -d || { gate_fail jitsi "docker compose up failed."; return 1; }

  ufw_open jitsi "$jvb" udp
  [[ "$(state_get DOCKER_UFW_FIX)" == "1" ]] && ufw_route_open jitsi "$jvb" udp
  port_claim jitsi "$jvb/udp 8000/tcp"; state_set JITSI_JVB_PORT "$jvb"
  ok "Firewall: $jvb/udp allowed (tag ms:jitsi)"
  nginx_site jitsi "$d" 8000 16m || { gate_fail jitsi "Nginx site failed."; return 1; }

  wait_until 120 "Waiting for Jitsi web to answer" test "$(http_code "$d")" = 200 || true
  wait_until 90 "Waiting for Prosody (XMPP) to be ready" jitsi_prosody about || true

  echo; info "Create the first host account (hosts start meetings; guests join with the link)."
  while true; do ask user "Host username" "admin"; valid_user "$user" && break; warn "Letters, digits, . _ - only."; done
  ask_secret pass "Password for $user"
  if run "Creating Jitsi user $user" jitsi_prosody register "$user" "$JITSI_XMPP_DOMAIN" "$pass"; then ok "User $user created."; fi

  if verify_jitsi; then gate_pass jitsi; echo "    Open: ${C_W}https://$d${C_0}"; else gate_fail jitsi "$VERIFY_MSG"; return 1; fi
}
verify_jitsi() {
  local d n jvb; d="$(state_get DOMAIN_jitsi)"; jvb="$(state_get JITSI_JVB_PORT)"; jvb="${jvb:-10000}"
  [[ -d "$MS_OPT/jitsi" ]] || { VERIFY_MSG="not installed"; return 1; }
  n="$(ctr_running jitsi)"
  (( n >= 4 )) || { VERIFY_MSG="only $n/4 containers running"; return 1; }
  [[ "$(http_code "$d")" == 200 ]] || { VERIFY_MSG="https://$d does not answer 200"; return 1; }
  ufw_has jitsi || { VERIFY_MSG="UFW rule for $jvb/udp missing"; return 1; }
  VERIFY_MSG="$d · $n containers · $(cat "$MS_OPT/jitsi/.ms-release" 2>/dev/null)"
}

# =============================================================================
#  STAGE 6 — ownCloud 10
# =============================================================================
oc_latest_tag() {
  local tok t
  tok="$(curl -fsSL --max-time 15 "https://auth.docker.io/token?service=registry.docker.io&scope=repository:owncloud/server:pull" 2>/dev/null | jq -r .token 2>/dev/null)"
  [[ -n "$tok" ]] && t="$(curl -fsSL --max-time 20 -H "Authorization: Bearer $tok" "https://registry-1.docker.io/v2/owncloud/server/tags/list?n=5000" 2>/dev/null \
      | jq -r '.tags[]' 2>/dev/null | grep -E '^10\.[0-9]+\.[0-9]+$' | sort -V | tail -n1)"
  echo "${t:-10}"
}
occ() { compose owncloud exec -T owncloud occ "$@"; }

oc_write_compose() {
  cat >"$MS_OPT/owncloud/docker-compose.yml" <<'EOF'
# managed by master_script — ownCloud 10 (no DB/Redis ports published)
services:
  owncloud:
    image: owncloud/server:${OWNCLOUD_VERSION}
    restart: always
    depends_on:
      mariadb: { condition: service_healthy }
      redis:   { condition: service_healthy }
    ports:
      - "127.0.0.1:8080:8080"
    environment:
      - OWNCLOUD_DOMAIN=${OWNCLOUD_DOMAIN}
      - OWNCLOUD_TRUSTED_DOMAINS=${OWNCLOUD_DOMAIN},localhost
      - OWNCLOUD_OVERWRITE_CLI_URL=https://${OWNCLOUD_DOMAIN}
      - OWNCLOUD_OVERWRITE_PROTOCOL=https
      - OWNCLOUD_DB_TYPE=mysql
      - OWNCLOUD_DB_NAME=owncloud
      - OWNCLOUD_DB_USERNAME=owncloud
      - OWNCLOUD_DB_PASSWORD=${DB_PASSWORD}
      - OWNCLOUD_DB_HOST=mariadb
      - OWNCLOUD_ADMIN_USERNAME=${ADMIN_USERNAME}
      - OWNCLOUD_ADMIN_PASSWORD=${ADMIN_PASSWORD}
      - OWNCLOUD_MYSQL_UTF8MB4=true
      - OWNCLOUD_REDIS_ENABLED=true
      - OWNCLOUD_REDIS_HOST=redis
    healthcheck:
      test: ["CMD", "/usr/bin/healthcheck"]
      interval: 30s
      timeout: 10s
      retries: 5
    volumes:
      - files:/mnt/data

  mariadb:
    image: mariadb:10.11
    restart: always
    environment:
      - MYSQL_ROOT_PASSWORD=${DB_ROOT_PASSWORD}
      - MYSQL_USER=owncloud
      - MYSQL_PASSWORD=${DB_PASSWORD}
      - MYSQL_DATABASE=owncloud
      - MARIADB_AUTO_UPGRADE=1
    command: ["--max-allowed-packet=128M", "--innodb-log-file-size=64M"]
    healthcheck:
      test: ["CMD", "healthcheck.sh", "--connect", "--innodb_initialized"]
      interval: 10s
      timeout: 5s
      retries: 10
    volumes:
      - mysql:/var/lib/mysql

  redis:
    image: redis:7
    restart: always
    command: ["--databases", "1"]
    healthcheck:
      test: ["CMD", "redis-cli", "ping"]
      interval: 10s
      timeout: 5s
      retries: 5
    volumes:
      - redis:/data

volumes:
  files:
  mysql:
  redis:
EOF
}

stage_owncloud() {
  title "Stage 6 · ownCloud 10"
  require_unlocked owncloud || return 1
  local d dir="$MS_OPT/owncloud" env="$MS_OPT/owncloud/.env" ver admin pass body

  d="$(state_get DOMAIN_owncloud)"; [[ -z "$d" ]] && d="$(suggest_domain cloud)"
  ask_domain d owncloud "ownCloud" "$d"; state_set DOMAIN_owncloud "$d"
  ensure_cert "$d" || { gate_fail owncloud "No certificate for $d."; return 1; }
  check_port_free owncloud 8080 tcp || { gate_fail owncloud "Internal port 127.0.0.1:8080 is taken."; return 1; }
  body="$(state_get OC_MAX_UPLOAD)"
  ask body "Maximum upload size (e.g. 512M, 10G)" "${body:-10G}"
  [[ "$body" =~ ^[0-9]+[KkMmGg]$ ]] || body=10G
  state_set OC_MAX_UPLOAD "$body"

  mkdir -p "$dir"; chmod 700 "$dir"
  if [[ -f "$env" ]]; then
    warn "Existing ownCloud settings found — keeping database passwords and admin user."
  else
    ver="$(oc_latest_tag)"; info "Latest ownCloud 10 image: ${C_W}$ver${C_0}"
    while true; do ask admin "ownCloud admin username" "admin"; valid_user "$admin" && break; done
    ask_secret pass "Password for $admin"
    cat >"$env" <<EOF
OWNCLOUD_VERSION=$ver
OWNCLOUD_DOMAIN=$d
ADMIN_USERNAME=$admin
ADMIN_PASSWORD=$pass
DB_PASSWORD=$(gen_pass 32)
DB_ROOT_PASSWORD=$(gen_pass 32)
EOF
    chmod 600 "$env"
  fi
  set_env "$env" OWNCLOUD_DOMAIN "$d"
  oc_write_compose

  run "Pulling ownCloud, MariaDB and Redis images" retry 3 compose owncloud pull || { gate_fail owncloud "Image pull failed."; return 1; }
  run "Starting ownCloud" compose owncloud up -d || { gate_fail owncloud "docker compose up failed."; return 1; }
  wait_until 300 "Waiting for ownCloud to finish installing" oc_installed || { gate_fail owncloud "ownCloud did not become ready (see: docker compose -p ms-owncloud logs)."; return 1; }

  # security + proxy settings
  occ config:system:set overwriteprotocol --value=https >>"$MS_LOG" 2>&1
  occ config:system:set overwrite.cli.url --value="https://$d" >>"$MS_LOG" 2>&1
  # Nginx reaches ownCloud through Docker's proxy, so requests arrive from the network
  # gateway; trusting it lets brute-force protection see each visitor's real IP.
  local gw; gw="$(docker network inspect ms-owncloud_default -f '{{(index .IPAM.Config 0).Gateway}}' 2>/dev/null)"
  occ config:system:set trusted_proxies 0 --value=127.0.0.1 >>"$MS_LOG" 2>&1
  [[ -n "$gw" ]] && occ config:system:set trusted_proxies 1 --value="$gw" >>"$MS_LOG" 2>&1
  occ config:system:set auth.bruteforce.protection.enabled --value=true --type=boolean >>"$MS_LOG" 2>&1
  occ config:system:set token_auth_enforced --value=false --type=boolean >>"$MS_LOG" 2>&1
  occ background:cron >>"$MS_LOG" 2>&1 || true
  run "Enabling the Marketplace app" occ app:enable market || warn "Marketplace could not be enabled (you can retry in the ownCloud menu)."
  if ask_yn "Install two-factor authentication (TOTP) from the Marketplace?" Y; then
    run "Installing twofactor_totp" occ market:install twofactor_totp || warn "TOTP install failed — install it later from Apps → Market."
  fi
  # Drop the admin password from .env now that the install is done
  set_env "$env" ADMIN_PASSWORD ""

  nginx_site owncloud "$d" 8080 "$body" || { gate_fail owncloud "Nginx site failed."; return 1; }
  port_claim owncloud "8080/tcp"
  if verify_owncloud; then gate_pass owncloud; echo "    Open: ${C_W}https://$d${C_0}"; else gate_fail owncloud "$VERIFY_MSG"; return 1; fi
}
oc_installed() { occ status --output=json 2>/dev/null | grep -q '"installed":true'; }
verify_owncloud() {
  local d; d="$(state_get DOMAIN_owncloud)"
  [[ -d "$MS_OPT/owncloud" ]] || { VERIFY_MSG="not installed"; return 1; }
  oc_installed || { VERIFY_MSG="occ status: not installed / not running"; return 1; }
  [[ "$(http_code "$d" /status.php)" == 200 ]] || { VERIFY_MSG="https://$d/status.php does not answer 200"; return 1; }
  VERIFY_MSG="$d · $(occ status --output=json 2>/dev/null | jq -r .versionstring 2>/dev/null)"
}

# =============================================================================
#  STAGE 7 — OpenVPN (angristan/openvpn-install)
# =============================================================================
OVPN_SCRIPT="$MS_OPT/openvpn/openvpn-install.sh"
ovpn() { bash "$OVPN_SCRIPT" --no-color --log "$MS_OPT/openvpn/openvpn-install.log" "$@"; }

stage_openvpn() {
  title "Stage 7 · OpenVPN"
  require_unlocked openvpn || return 1
  local port proto dns client endpoint
  mkdir -p "$MS_OPT/openvpn" "$MS_OVPN_CLIENTS"; chmod 700 "$MS_OVPN_CLIENTS"
  run "Downloading angristan/openvpn-install" curl -fsSL -o "$OVPN_SCRIPT" https://raw.githubusercontent.com/angristan/openvpn-install/master/openvpn-install.sh \
    || { gate_fail openvpn "Download failed."; return 1; }
  bash -n "$OVPN_SCRIPT" || { gate_fail openvpn "Downloaded script has syntax errors."; return 1; }

  ask proto "Protocol (udp recommended, tcp for strict networks)" "udp"; [[ "$proto" == tcp ]] || proto=udp
  ask_port port openvpn "OpenVPN" "1194" "$proto"
  ask dns "DNS for clients (cloudflare, quad9, google, adguard, system)" "cloudflare"
  endpoint="$(public_ip)"
  ask endpoint "Address clients connect to (IP or hostname)" "$endpoint"
  while true; do ask client "First client name" "client1"; valid_user "$client" && break; done

  if [[ -f /etc/openvpn/server/server.conf ]]; then
    warn "OpenVPN is already installed — keeping the existing server."
  else
    info "Installing OpenVPN (2–5 minutes)…"
    if ! ovpn install --port "$port" --protocol "$proto" --dns "$dns" --endpoint "$endpoint" --no-client >>"$MS_LOG" 2>&1; then
      gate_fail openvpn "Installer failed — see $MS_OPT/openvpn/openvpn-install.log"; return 1
    fi
    ok "OpenVPN server installed."
  fi
  ufw_open openvpn "$port" "$proto"; port_claim openvpn "$port/$proto"
  state_set OVPN_PORT "$port"; state_set OVPN_PROTO "$proto"
  ok "Firewall: $port/$proto allowed (tag ms:openvpn)"
  vpn_forwarding_sync

  ovpn_add_client "$client" || warn "First client could not be created."
  if verify_openvpn; then gate_pass openvpn; else gate_fail openvpn "$VERIFY_MSG"; return 1; fi
}
ovpn_add_client() {
  local c="$1" pw=()
  ask_yn "Protect $c's profile with a password?" N && pw=(--password)
  if ovpn client add "$c" "${pw[@]}" --output "$MS_OVPN_CLIENTS/$c.ovpn"; then
    chmod 600 "$MS_OVPN_CLIENTS/$c.ovpn"; ok "Profile: ${C_W}$MS_OVPN_CLIENTS/$c.ovpn${C_0}"
  else return 1; fi
}
verify_openvpn() {
  local port proto; port="$(state_get OVPN_PORT)"; proto="$(state_get OVPN_PROTO)"
  [[ -f /etc/openvpn/server/server.conf ]] || { VERIFY_MSG="not installed"; return 1; }
  systemctl is-active --quiet openvpn-server@server || { VERIFY_MSG="openvpn-server@server is not running"; return 1; }
  port_busy "$port" "$proto" || { VERIFY_MSG="not listening on $port/$proto"; return 1; }
  ufw_has openvpn || { VERIFY_MSG="UFW rule for $port/$proto missing"; return 1; }
  VERIFY_MSG="$port/$proto · $(ls -1 "$MS_OVPN_CLIENTS"/*.ovpn 2>/dev/null | wc -l) profile(s)"
}

# =============================================================================
#  STAGE 8 — WireGuard (wg-easy)
# =============================================================================
WG_CIDR4="10.252.1.0/24"
WG_CIDR6="fdcc:ad94:bacf:61a4::cafe:0/112"
wg_write_compose() {
  cat >"$MS_OPT/wireguard/docker-compose.yml" <<'EOF'
# managed by master_script — wg-easy v15 (web UI only on 127.0.0.1, behind Nginx)
services:
  wg-easy:
    image: ghcr.io/wg-easy/wg-easy:${WG_EASY_VERSION}
    container_name: ms-wg-easy
    restart: unless-stopped
    env_file: .env
    networks:
      wg:
        ipv4_address: 10.42.42.42
    volumes:
      - etc_wireguard:/etc/wireguard
      - /lib/modules:/lib/modules:ro
    ports:
      - "${WG_PORT}:${WG_PORT}/udp"
      - "127.0.0.1:51821:51821/tcp"
    cap_add:
      - NET_ADMIN
      - SYS_MODULE
    sysctls:
      - net.ipv4.ip_forward=1
      - net.ipv4.conf.all.src_valid_mark=1

networks:
  wg:
    driver: bridge
    ipam:
      config:
        - subnet: 10.42.42.0/24

volumes:
  etc_wireguard:
EOF
}
wg_cli() { compose wireguard exec -T wg-easy cli "$@"; }

stage_wireguard() {
  title "Stage 8 · WireGuard (wg-easy)"
  require_unlocked wireguard || return 1
  local d dir="$MS_OPT/wireguard" env="$MS_OPT/wireguard/.env" port user pass

  d="$(state_get DOMAIN_wireguard)"; [[ -z "$d" ]] && d="$(suggest_domain vpn)"
  ask_domain d wireguard "WireGuard UI" "$d"; state_set DOMAIN_wireguard "$d"
  ensure_cert "$d" || { gate_fail wireguard "No certificate for $d."; return 1; }
  check_port_free wireguard 51821 tcp || { gate_fail wireguard "Internal port 127.0.0.1:51821 is taken."; return 1; }
  ask_port port wireguard "WireGuard" "51820" udp
  modprobe wireguard >>"$MS_LOG" 2>&1 || warn "Could not load the wireguard kernel module (wg-easy will try too)."

  mkdir -p "$dir"; chmod 700 "$dir"
  if [[ -f "$env" ]]; then
    warn "Existing wg-easy settings found — keeping them."
    set_env "$env" WG_PORT "$port"
  else
    while true; do ask user "Web UI admin username" "admin"; valid_user "$user" && break; done
    ask_secret pass "Web UI password for $user"
    cat >"$env" <<EOF
WG_EASY_VERSION=15
WG_PORT=$port
INSECURE=false
TRUSTED_PROXIES=10.42.42.1
DISABLE_IPV6=true
INIT_ENABLED=true
INIT_USERNAME=$user
INIT_PASSWORD=$pass
INIT_HOST=$d
INIT_PORT=$port
INIT_DNS=1.1.1.1,9.9.9.9
INIT_IPV4_CIDR=$WG_CIDR4
INIT_IPV6_CIDR=$WG_CIDR6
EOF
    chmod 600 "$env"
  fi
  wg_write_compose

  run "Pulling wg-easy image" retry 3 compose wireguard pull || { gate_fail wireguard "Image pull failed."; return 1; }
  run "Starting wg-easy" compose wireguard up -d || { gate_fail wireguard "docker compose up failed."; return 1; }
  ufw_open wireguard "$port" udp
  [[ "$(state_get DOCKER_UFW_FIX)" == "1" ]] && ufw_route_open wireguard "$port" udp
  port_claim wireguard "$port/udp 51821/tcp"; state_set WG_PORT "$port"
  ok "Firewall: $port/udp allowed (tag ms:wireguard)"
  vpn_forwarding_sync
  nginx_site wireguard "$d" 51821 1m || { gate_fail wireguard "Nginx site failed."; return 1; }
  wait_until 90 "Waiting for the wg-easy web UI" test "$(http_code "$d")" = 200 || true

  # Remove the initial password from .env (setup has consumed it)
  if grep -q '^INIT_PASSWORD=.' "$env"; then
    sed -i -E '/^INIT_(ENABLED|USERNAME|PASSWORD)=/d' "$env"
    compose wireguard up -d >>"$MS_LOG" 2>&1
  fi
  if verify_wireguard; then gate_pass wireguard; echo "    Open: ${C_W}https://$d${C_0}  (add peers there)"; else gate_fail wireguard "$VERIFY_MSG"; return 1; fi
}
verify_wireguard() {
  local d port; d="$(state_get DOMAIN_wireguard)"; port="$(state_get WG_PORT)"
  [[ -d "$MS_OPT/wireguard" ]] || { VERIFY_MSG="not installed"; return 1; }
  (( $(ctr_running wireguard) >= 1 )) || { VERIFY_MSG="wg-easy container not running"; return 1; }
  [[ "$(http_code "$d")" =~ ^(200|302)$ ]] || { VERIFY_MSG="https://$d does not answer"; return 1; }
  ufw_has wireguard || { VERIFY_MSG="UFW rule for $port/udp missing"; return 1; }
  VERIFY_MSG="$d · $port/udp"
}

# =============================================================================
#  STATUS DASHBOARD
# =============================================================================
ST=""; SMSG=""
comp_status() {
  local s="$1" rc
  ST=none; SMSG="not installed"
  case "$s" in
    preflight) gate_ok preflight && { ST=ok; SMSG="passed · IP $(state_get PUBLIC_IP)"; } ;;
    base)
      if gate_ok base; then
        if docker_ok; then ST=ok; SMSG="$(docker --version 2>/dev/null | cut -d, -f1)"; else ST=fail; SMSG="Docker is not running"; fi
      fi ;;
    harden)  gate_ok harden && { if verify_harden; then ST=ok; else ST=fail; fi; SMSG="$VERIFY_MSG"; } ;;
    proxy)   gate_ok proxy  && { if verify_proxy;  then ST=ok; else ST=fail; fi; SMSG="$VERIFY_MSG"; } ;;
    domains) gate_ok domains && { verify_domains; rc=$?; case $rc in 0) ST=ok;; 2) ST=warn;; *) ST=fail;; esac; SMSG="$VERIFY_MSG"; } ;;
    jitsi|owncloud|openvpn|wireguard)
      if gate_ok "$s" || [[ -d "$MS_OPT/$s" && "$s" != openvpn ]] || [[ "$s" == openvpn && -f /etc/openvpn/server/server.conf ]]; then
        if "verify_$s"; then ST=ok; else ST=fail; fi; SMSG="$VERIFY_MSG"
      elif is_skipped "$s"; then ST=skip; SMSG="skipped (install any time from its menu)"
      fi ;;
  esac
  if [[ "$ST" == none ]] && ! is_unlocked "$s"; then ST=lock; SMSG="locked — needs: $(missing_deps "$s")"; fi
}
status_line() {
  local s="$1" icon col
  comp_status "$s"
  case "$ST" in
    ok)   icon="✅"; col="$C_G" ;;  warn) icon="⚠ "; col="$C_Y" ;;
    fail) icon="⚠ "; col="$C_Y"; SMSG="DEGRADED: $SMSG" ;;
    lock) icon="🔒"; col="$C_D" ;;  skip) icon="⏭ "; col="$C_D" ;;
    *)    icon="❌"; col="$C_R" ;;
  esac
  printf '  %s %s%-32s%s %s%s%s\n' "$icon" "$col" "${STAGE_TITLE[$s]}" "$C_0" "$C_D" "$SMSG" "$C_0"
}
dashboard() {
  local host; host="$(hostname -f 2>/dev/null || hostname)"
  echo
  printf '%s╔══════════════════════════════════════════════════════════════╗%s\n' "$C_B" "$C_0"
  local head; head="$(printf 'MASTER SCRIPT v%s | Ubuntu %s | %s' "$MS_VERSION" "$(os_version)" "$host")"
  printf '%s║%s  %s%-60.60s%s%s║%s\n' "$C_B" "$C_0" "$C_BOLD$C_W" "$head" "$C_0" "$C_B" "$C_0"
  printf '%s╚══════════════════════════════════════════════════════════════╝%s\n' "$C_B" "$C_0"
  printf '  %sSTATUS%s\n' "$C_BOLD" "$C_0"
  local s; for s in "${STAGES[@]}"; do status_line "$s"; done
}

# =============================================================================
#  INSTALL / CONTINUE (gated)
# =============================================================================
next_stage() {
  local s
  for s in "${STAGES[@]}"; do
    gate_ok "$s" && continue
    is_skipped "$s" && continue
    echo "$s"; return
  done
}
is_app() { [[ " ${APPS[*]} " == *" $1 "* ]]; }

run_stage() {   # run_stage name → retry/log/back loop on failure
  local s="$1" c
  require_unlocked "$s" || return 1
  while true; do
    if "stage_$s"; then state_del "SKIP_$s"; return 0; fi
    echo; echo "  ${C_BOLD}r${C_0}) retry   ${C_BOLD}l${C_0}) view log   ${C_BOLD}b${C_0}) back"
    read -r -p "  Choose [r/l/b]: " c || c=b
    case "$c" in r|R) continue ;; l|L) view_log ;; *) return 1 ;; esac
  done
}

menu_install() {
  local s c
  while true; do
    s="$(next_stage)"
    if [[ -z "$s" ]]; then title "Setup complete"; ok "Every stage has passed or was skipped."; pause; return; fi
    title "Next stage: ${STAGE_TITLE[$s]}"
    stage_blurb "$s"
    if is_app "$s"; then echo; echo "  ${C_BOLD}i${C_0}) install   ${C_BOLD}s${C_0}) skip (install later from its menu)   ${C_BOLD}b${C_0}) back"; read -r -p "  Choose [i/s/b]: " c || c=b
    else echo; echo "  ${C_BOLD}i${C_0}) run this stage   ${C_BOLD}b${C_0}) back"; read -r -p "  Choose [i/b]: " c || c=b; fi
    case "$c" in
      i|I) run_stage "$s" || { pause; return; } ; echo; ask_yn "Continue with the next stage?" Y || return ;;
      s|S) if is_app "$s"; then state_set "SKIP_$s" 1; info "Skipped ${STAGE_TITLE[$s]}."; fi ;;
      *) return ;;
    esac
  done
}
stage_blurb() {
  case "$1" in
    preflight) echo "  Checks OS, RAM/CPU/disk, internet, public IP, clock and ports 80/443. Installs curl/dig/jq/git." ;;
    base)      echo "  Upgrades packages and installs Docker Engine + Compose from Docker's repository." ;;
    harden)    echo "  UFW (SSH allowed first), Docker/UFW leak fix, fail2ban, SSH hardening, automatic security updates." ;;
    proxy)     echo "  Nginx as the single HTTPS entry point (80/443) with certbot for Let's Encrypt." ;;
    domains)   echo "  Asks your domain + e-mail, checks DNS → $(public_ip), and issues a certificate per subdomain." ;;
    jitsi)     echo "  Latest stable docker-jitsi-meet. Hosts log in; guests join with the link. Opens UDP 10000." ;;
    owncloud)  echo "  ownCloud 10 with MariaDB + Redis, Marketplace, brute-force protection. No extra ports." ;;
    openvpn)   echo "  OpenVPN via angristan/openvpn-install (ECDSA, tls-crypt-v2). Opens UDP 1194 (or your choice)." ;;
    wireguard) echo "  wg-easy with web UI behind Nginx. Opens UDP 51820." ;;
  esac
}

# =============================================================================
#  APP MENUS
# =============================================================================
app_guard() {   # app_guard comp → 0 if installed, else offers install
  local s="$1"
  if gate_ok "$s" || [[ -d "$MS_OPT/$s" && "$s" != openvpn ]] || [[ "$s" == openvpn && -f /etc/openvpn/server/server.conf ]]; then return 0; fi
  warn "${STAGE_TITLE[$s]} is not installed."
  if is_unlocked "$s"; then ask_yn "Install it now?" Y && run_stage "$s"; else require_unlocked "$s"; fi
  pause; return 1
}
menu_header() { title "$1"; comp_status "$2"; printf '  Status: %s\n' "$( [[ $ST == ok ]] && echo "${C_G}✅ $SMSG${C_0}" || echo "${C_Y}⚠ $SMSG${C_0}")"; echo; }

menu_jitsi() {
  app_guard jitsi || return
  local c u p dir="$MS_OPT/jitsi"
  while true; do
    menu_header "Jitsi Meet › $(state_get DOMAIN_jitsi)" jitsi
    cat <<EOF
  1) Add user                 5) Guests allowed on/off (now: $( [[ "$(get_env "$dir/.env" ENABLE_GUESTS)" == 1 ]] && echo on || echo off))
  2) Delete user              6) Restart / stop / start
  3) Change password          7) Container status & logs
  4) List users               8) Upgrade to latest stable release
  0) Back
EOF
    read -r -p "  Choose: " c || return
    case "$c" in
      1) while true; do ask u "New username"; valid_user "$u" && break; warn "Letters, digits, . _ - only."; done
         ask_secret p "Password for $u"; run "Creating $u" jitsi_prosody register "$u" "$JITSI_XMPP_DOMAIN" "$p"; pause ;;
      2) jitsi_list_users; ask u "Username to delete"; [[ -n "$u" ]] && confirm_name "$u" && run "Deleting $u" jitsi_prosody deluser "$u@$JITSI_XMPP_DOMAIN"; pause ;;
      3) jitsi_list_users; ask u "Username"; [[ -n "$u" ]] && { ask_secret p "New password for $u"; run "Changing password for $u" jitsi_prosody register "$u" "$JITSI_XMPP_DOMAIN" "$p"; }; pause ;;
      4) jitsi_list_users; pause ;;
      5) if [[ "$(get_env "$dir/.env" ENABLE_GUESTS)" == 1 ]]; then set_env "$dir/.env" ENABLE_GUESTS 0; else set_env "$dir/.env" ENABLE_GUESTS 1; fi
         run "Applying guest setting" compose jitsi up -d; pause ;;
      6) ask u "restart / stop / start" "restart"; case "$u" in restart|stop|start) run "Jitsi $u" compose jitsi "$u";; esac; pause ;;
      7) compose jitsi ps; echo; compose jitsi logs --tail 30; pause ;;
      8) jitsi_upgrade; pause ;;
      0|b|q) return ;;
    esac
  done
}
jitsi_list_users() {
  local d; d="$(jitsi_accounts_dir)"; echo "  ${C_BOLD}Jitsi users:${C_0}"
  if compgen -G "$d/*.dat" >/dev/null; then for f in "$d"/*.dat; do echo "   • $(basename "$f" .dat | sed 's/%2e/./g;s/%2d/-/g;s/%5f/_/g')"; done
  else echo "   (none)"; fi
}
jitsi_upgrade() {
  local cur new tmp dir="$MS_OPT/jitsi"
  cur="$(cat "$dir/.ms-release" 2>/dev/null)"; new="$(latest_gh_tag jitsi/docker-jitsi-meet '^stable-[0-9]+(-[0-9]+)?$')"
  info "Installed: $cur   Latest: $new"
  [[ -z "$new" || "$new" == "$cur" ]] && { ok "Already on the latest stable release."; return; }
  ask_yn "Upgrade to $new? (.env and config are kept; containers restart)" N || return
  tar -czf "$MS_BACKUP/jitsi-cfg-$(date +%Y%m%d-%H%M%S).tgz" -C "$dir" .env cfg 2>/dev/null
  tmp="$(mktemp -d)"; jitsi_fetch_release "$new" "$tmp" || { rm -rf "$tmp"; return 1; }
  ( shopt -s dotglob; for f in "$tmp"/*; do b="$(basename "$f")"; [[ "$b" == ".env" || "$b" == "cfg" ]] && continue; rm -rf "${dir:?}/$b"; cp -a "$f" "$dir/"; done )
  rm -rf "$tmp"; echo "$new" >"$dir/.ms-release"
  run "Pulling new images" compose jitsi pull && run "Restarting Jitsi" compose jitsi up -d
  diff <(grep -oE '^#?[A-Z_]+=' "$dir/env.example" | tr -d '#=' | sort -u) <(grep -oE '^[A-Z_]+=' "$dir/.env" | tr -d '=' | sort -u) | grep '^<' | head -n 20 \
    | sed 's/^< /    new option available: /' || true
}

menu_owncloud() {
  app_guard owncloud || return
  local c u p n
  while true; do
    menu_header "ownCloud › $(state_get DOMAIN_owncloud)" owncloud
    cat <<'EOF'
  1) Add user             6) Apps: list / enable / disable / install (Market)
  2) Delete user          7) Maintenance mode on/off
  3) Reset user password  8) Run an occ command
  4) List users           9) Backup database + config
  5) Reset admin password 10) Restart / status / logs
  0) Back
EOF
    read -r -p "  Choose: " c || return
    case "$c" in
      1) while true; do ask u "New username"; valid_user "$u" && break; done; ask n "Display name" "$u"; ask_secret p "Password for $u"
         OC_PASS="$p" run "Creating $u" compose owncloud exec -T -e OC_PASS owncloud occ user:add --password-from-env --display-name="$n" "$u"; pause ;;
      2) occ user:list; ask u "Username to delete"; [[ -n "$u" ]] && confirm_name "$u" && run "Deleting $u (and their files)" occ user:delete "$u"; pause ;;
      3|5) if [[ "$c" == 5 ]]; then u="$(get_env "$MS_OPT/owncloud/.env" ADMIN_USERNAME)"; else occ user:list; ask u "Username"; fi
         [[ -n "$u" ]] && { ask_secret p "New password for $u"; OC_PASS="$p" run "Resetting password for $u" compose owncloud exec -T -e OC_PASS owncloud occ user:resetpassword --password-from-env "$u"; }; pause ;;
      4) occ user:list; pause ;;
      6) oc_apps_menu ;;
      7) if occ maintenance:mode 2>/dev/null | grep -q enabled; then run "Maintenance mode OFF" occ maintenance:mode --off; else run "Maintenance mode ON" occ maintenance:mode --on; fi; pause ;;
      8) read -r -p "  occ " n || true; [[ -n "$n" ]] && { read -r -a args <<<"$n"; occ "${args[@]}"; }; pause ;;
      9) oc_backup; pause ;;
      10) ask u "restart / stop / start / logs" "restart"; case "$u" in restart|stop|start) run "ownCloud $u" compose owncloud "$u";; logs) compose owncloud logs --tail 40;; esac; compose owncloud ps; pause ;;
      0|b|q) return ;;
    esac
  done
}
oc_apps_menu() {
  local c a
  echo "  1) list   2) enable   3) disable   4) install from Marketplace   0) back"
  read -r -p "  Choose: " c || return
  case "$c" in
    1) occ app:list ;;
    2) ask a "App id"; [[ -n "$a" ]] && run "Enabling $a" occ app:enable "$a" ;;
    3) ask a "App id"; [[ -n "$a" ]] && run "Disabling $a" occ app:disable "$a" ;;
    4) ask a "Marketplace app id (e.g. twofactor_totp, files_texteditor)"; [[ -n "$a" ]] && run "Installing $a" occ market:install "$a" ;;
  esac
  pause
}
oc_backup() {
  local ts out dir="/root/ms-backups"; ts="$(date +%Y%m%d-%H%M%S)"; out="$dir/owncloud-$ts"; mkdir -p "$out"; chmod 700 "$dir"
  occ maintenance:mode --on >>"$MS_LOG" 2>&1
  run "Dumping database" bash -c "cd '$MS_OPT/owncloud' && docker compose -p ms-owncloud exec -T mariadb sh -c 'mariadb-dump --single-transaction -u root -p\"\$MYSQL_ROOT_PASSWORD\" owncloud' > '$out/owncloud.sql'"
  run "Copying config" bash -c "cd '$MS_OPT/owncloud' && docker compose -p ms-owncloud cp owncloud:/mnt/data/config '$out/config'"
  cp -a "$MS_OPT/owncloud/.env" "$MS_OPT/owncloud/docker-compose.yml" "$out/" 2>/dev/null
  occ maintenance:mode --off >>"$MS_LOG" 2>&1
  chmod -R go-rwx "$out"
  ok "Backup in $out (user files stay in the Docker volume ms-owncloud_files)."
}

menu_openvpn() {
  app_guard openvpn || return
  local c u
  while true; do
    menu_header "OpenVPN › $(state_get OVPN_PORT)/$(state_get OVPN_PROTO)" openvpn
    cat <<EOF
  1) Add client (.ovpn saved in $MS_OVPN_CLIENTS)
  2) Revoke client
  3) List clients
  4) Renew client certificate
  5) Service status / restart
  0) Back
EOF
    read -r -p "  Choose: " c || return
    case "$c" in
      1) while true; do ask u "Client name"; valid_user "$u" && break; done; ovpn_add_client "$u"; pause ;;
      2) ovpn client list; ask u "Client to revoke"; [[ -n "$u" ]] && confirm_name "$u" && { run "Revoking $u" ovpn client revoke "$u" && rm -f "$MS_OVPN_CLIENTS/$u.ovpn"; }; pause ;;
      3) ovpn client list; pause ;;
      4) ovpn client list; ask u "Client to renew"; [[ -n "$u" ]] && run "Renewing $u" ovpn client renew "$u"; pause ;;
      5) systemctl --no-pager status openvpn-server@server | head -n 12; ask_yn "Restart OpenVPN?" N && run "Restarting OpenVPN" systemctl restart openvpn-server@server; pause ;;
      0|b|q) return ;;
    esac
  done
}

menu_wireguard() {
  app_guard wireguard || return
  local c p
  while true; do
    menu_header "WireGuard › $(state_get DOMAIN_wireguard)" wireguard
    cat <<'EOF'
  1) Show web UI address (add / remove / disable peers there)
  2) Reset web UI admin password
  3) List peers
  4) Restart / status / logs
  0) Back
EOF
    read -r -p "  Choose: " c || return
    case "$c" in
      1) echo "    ${C_W}https://$(state_get DOMAIN_wireguard)${C_0}"; pause ;;
      2) ask_secret p "New web UI password"; run "Resetting password" wg_cli db:admin:reset --password "$p"; pause ;;
      3) wg_cli clients:list; pause ;;
      4) ask p "restart / status / logs" "status"; case "$p" in restart) run "Restarting wg-easy" compose wireguard restart;; logs) compose wireguard logs --tail 40;; esac; compose wireguard ps; pause ;;
      0|b|q) return ;;
    esac
  done
}

# =============================================================================
#  FIREWALL / FAIL2BAN / CERTIFICATES / HARDENING
# =============================================================================
menu_firewall() {
  command -v ufw >/dev/null || { warn "UFW is not installed yet (Stage 2)."; pause; return; }
  local c p proto src n line sp t out
  while true; do
    title "Firewall (UFW)"; ufw status | head -n1
    cat <<'EOF'
  1) Show all rules (numbered)      4) Delete a rule
  2) Show rules by component        5) Allow SSH only from my IP
  3) Add a rule                     6) Re-apply rules for installed components
  0) Back
EOF
    read -r -p "  Choose: " c || return
    case "$c" in
      1) ufw status numbered; pause ;;
      2) for t in ssh web jitsi openvpn wireguard custom; do printf '  %s%s%s\n' "$C_BOLD" "ms:$t" "$C_0"; out="$(ufw status numbered | grep -E "# ms:${t}[[:space:]]*\$")"; [[ -n "$out" ]] && printf '%s\n' "$out" | sed 's/^/     /' || echo "     (none)"; done; pause ;;
      3) ask p "Port"; valid_port "$p" || { warn "Invalid port."; pause; continue; }
         ask proto "Protocol (tcp/udp)" "tcp"; [[ "$proto" =~ ^(tcp|udp)$ ]] || proto=tcp
         ask src "Allowed source (any, or IP/CIDR)" "any"; [[ "$src" == any ]] || valid_ipcidr "$src" || { warn "Invalid source."; pause; continue; }
         ufw_open custom "$p" "$proto" "$src" && ok "Allowed $p/$proto from $src (tag ms:custom)"; pause ;;
      4) ufw status numbered; ask n "Rule number to delete"; [[ "$n" =~ ^[0-9]+$ ]] || { pause; continue; }
         line="$(ufw status numbered | grep -E "^\[ *$n\]")"; echo "  $line"
         sp="$(ssh_port)"
         if [[ "$line" == *" $sp/tcp "* ]] && (( $(ufw status | grep -cE "^$sp/tcp ") <= 1 )); then err "That's the only rule allowing SSH — refusing (you'd be locked out)."; pause; continue; fi
         ask_yn "Delete this rule?" N && ufw --force delete "$n"; pause ;;
      5) fw_ssh_myip; pause ;;
      6) fw_reapply; pause ;;
      0|b|q) return ;;
    esac
  done
}
fw_ssh_myip() {
  local ip sp; ip="${SSH_CLIENT%% *}"; sp="$(ssh_port)"
  ask ip "Your IP address (or CIDR)" "$ip"; valid_ipcidr "$ip" || { warn "Invalid IP."; return; }
  ufw_open ssh "$sp" tcp "$ip"; ok "Allowed SSH $sp/tcp from $ip."
  warn "Only remove the 'Anywhere' SSH rule if your IP never changes — or you'll be locked out."
  if ask_yn "Remove the SSH rule that allows everyone?" N; then
    local n; n="$(ufw status numbered | grep -E "\] $sp/tcp +ALLOW IN +Anywhere( \(v6\))? +# ms:ssh" | sed -nE 's/^\[ *([0-9]+)\].*/\1/p' | sort -rn)"
    for x in $n; do ufw --force delete "$x" >>"$MS_LOG" 2>&1; done; ok "SSH now only from $ip."
  fi
}
fw_reapply() {
  local p
  gate_ok harden && { ufw_has ssh || ufw_open ssh "$(ssh_port)" tcp; }
  gate_ok proxy && { ufw_has web || { ufw_open web 80 tcp; ufw_open web 443 tcp; }; }
  if gate_ok jitsi; then p="$(state_get JITSI_JVB_PORT)"; p="${p:-10000}"; ufw_close jitsi; ufw_open jitsi "$p" udp; [[ "$(state_get DOCKER_UFW_FIX)" == 1 ]] && ufw_route_open jitsi "$p" udp; fi
  if gate_ok openvpn; then ufw_close openvpn; ufw_open openvpn "$(state_get OVPN_PORT)" "$(state_get OVPN_PROTO)"; fi
  if gate_ok wireguard; then p="$(state_get WG_PORT)"; ufw_close wireguard; ufw_open wireguard "$p" udp; [[ "$(state_get DOCKER_UFW_FIX)" == 1 ]] && ufw_route_open wireguard "$p" udp; fi
  [[ "$(state_get DOCKER_UFW_FIX)" == 1 ]] && docker_ufw_fix_apply
  ok "Rules re-applied."; ufw status | grep '# ms:'
}

menu_fail2ban() {
  command -v fail2ban-client >/dev/null || { warn "fail2ban is not installed yet (Stage 2)."; pause; return; }
  local c j ip v ips
  while true; do
    title "fail2ban"; printf '  Jails: %s\n' "$(f2b_jails | tr '\n' ' ')"
    cat <<'EOF'
  1) Jail overview                  5) Whitelist an IP
  2) Banned IPs per jail            6) Change bantime / findtime / maxretry
  3) Unban an IP                    7) Enable / disable a jail
  4) Ban an IP manually             0) Back
EOF
    read -r -p "  Choose: " c || return
    case "$c" in
      1) fail2ban-client status; pause ;;
      2) for j in $(f2b_jails); do printf '  %s%s%s: ' "$C_BOLD" "$j" "$C_0"; fail2ban-client status "$j" | sed -n 's/.*Banned IP list:[[:space:]]*//p'; done; pause ;;
      3) ask ip "IP to unban"; [[ -n "$ip" ]] && run "Unbanning $ip everywhere" fail2ban-client unban "$ip"; pause ;;
      4) ask ip "IP to ban"; valid_ipcidr "$ip" || { pause; continue; }; ask j "Jail" "sshd"; run "Banning $ip in $j" fail2ban-client set "$j" banip "$ip"; pause ;;
      5) ask ip "IP/CIDR to whitelist"; valid_ipcidr "$ip" || { pause; continue; }
         ips="$(state_get F2B_IGNORE)"; state_set F2B_IGNORE "$(echo "$ips $ip" | xargs)"; f2b_write_ignore; run "Reloading fail2ban" f2b_reload; pause ;;
      6) v="$(state_get F2B_BANTIME)"; ask v "bantime (e.g. 1h, 1d)" "${v:-1h}"; state_set F2B_BANTIME "$v"
         v="$(state_get F2B_FINDTIME)"; ask v "findtime (e.g. 10m)" "${v:-10m}"; state_set F2B_FINDTIME "$v"
         v="$(state_get F2B_MAXRETRY)"; ask v "maxretry" "${v:-5}"; state_set F2B_MAXRETRY "$v"
         f2b_write_base; run "Reloading fail2ban" f2b_reload; pause ;;
      7) ask j "Jail name (e.g. sshd, nginx-botsearch, recidive)"; [[ -z "$j" ]] && continue
         if [[ -f "$F2B_DIR/ms-toggle-$j.local" ]]; then rm -f "$F2B_DIR/ms-toggle-$j.local"; info "Enabling $j"
         else [[ "$j" == sshd ]] && { warn "Disabling the sshd jail weakens SSH protection."; ask_yn "Sure?" N || continue; }; printf '[%s]\nenabled = false\n' "$j" >"$F2B_DIR/ms-toggle-$j.local"; info "Disabling $j"; fi
         run "Reloading fail2ban" f2b_reload; pause ;;
      0|b|q) return ;;
    esac
  done
}

menu_certs() {
  command -v certbot >/dev/null || { warn "certbot is not installed yet (Stage 3)."; pause; return; }
  local c d
  while true; do
    title "Certificates"
    for d in /etc/letsencrypt/live/*/; do [[ -d "$d" ]] || continue; d="$(basename "$d")"; [[ "$d" == README ]] && continue; printf '   • %-40s %s days left\n' "$d" "$(cert_days_left "$d")"; done
    cat <<'EOF'
  1) Full certificate details   3) Renewal test (dry-run)
  2) Renew now                  4) Add a certificate for a new subdomain
  0) Back
EOF
    read -r -p "  Choose: " c || return
    case "$c" in
      1) certbot certificates; pause ;;
      2) run "Renewing certificates" certbot renew && nginx_reload; pause ;;
      3) certbot renew --dry-run; pause ;;
      4) ask d "Subdomain (FQDN)"; valid_domain "$d" && ensure_cert "$d"; pause ;;
      0|b|q) return ;;
    esac
  done
}

menu_harden() {
  local c
  while true; do
    title "Hardening & SSH"
    if gate_ok harden; then if verify_harden; then ok "$VERIFY_MSG"; else warn "$VERIFY_MSG"; fi; fi
    printf '  SSH: port %s · password login %s · root %s\n' "$(ssh_port)" \
      "$(sshd -T 2>/dev/null | awk '$1=="passwordauthentication"{print $2}')" "$(sshd -T 2>/dev/null | awk '$1=="permitrootlogin"{print $2}')"
    printf '  Docker/UFW leak fix: %s · auto-updates: %s\n' "$(docker_ufw_fix_present && echo on || echo off)" "$(systemctl is-enabled unattended-upgrades 2>/dev/null || echo off)"
    cat <<'EOF'
  1) Re-run SSH hardening (port, key-only)    3) Automatic security updates
  2) Re-apply Docker/UFW leak fix             4) Run the Hardening stage again
  0) Back
EOF
    read -r -p "  Choose: " c || return
    case "$c" in
      1) gate_ok harden && harden_ssh; pause ;;
      2) docker_ufw_fix_apply && state_set DOCKER_UFW_FIX 1 && ok "Applied."; pause ;;
      3) harden_unattended; pause ;;
      4) run_stage harden; pause ;;
      0|b|q) return ;;
    esac
  done
}

view_log() {
  if command -v less >/dev/null && [[ -t 1 ]]; then less -R +G "$MS_LOG"; else tail -n 80 "$MS_LOG"; pause; fi
}

# =============================================================================
#  LOGS — every component's logs in one place
# =============================================================================
LOG_LINES=100

# page_out → pager on a terminal, plain output otherwise
page_out() { if [[ -t 1 ]] && command -v less >/dev/null; then less -R +G; else cat; fi; }

# follow_cmd cmd… → live view; Ctrl+C returns to the menu instead of quitting
follow_cmd() {
  info "Following live — press Ctrl+C to stop."
  trap ':' INT
  "$@"
  trap 'echo; warn "Interrupted."; exit 130' INT
  echo
}

app_present() { [[ -f "$MS_OPT/$1/docker-compose.yml" ]] && docker_ok; }
no_log() { warn "$1"; pause; }

# log_src ID → prints "kind|target|label" for each log source
log_src() {
  case "$1" in
    script)   echo "file|$MS_LOG|master_script" ;;
    jitsi)    echo "docker|jitsi|Jitsi containers" ;;
    owncloud) echo "docker|owncloud|ownCloud containers"; echo "ocfile|owncloud|ownCloud application log (owncloud.log)" ;;
    wireguard) echo "docker|wireguard|wg-easy container" ;;
    openvpn)  echo "journal|openvpn-server@server|OpenVPN service"; echo "file|/var/log/openvpn/status.log|OpenVPN connected clients"; echo "file|$MS_OPT/openvpn/openvpn-install.log|OpenVPN installer" ;;
    nginx)    local f; for f in /var/log/nginx/ms-*.log /var/log/nginx/error.log; do [[ -f "$f" ]] && echo "file|$f|$(basename "$f")"; done ;;
    fail2ban) echo "file|/var/log/fail2ban.log|fail2ban" ;;
    ufw)      if [[ -f /var/log/ufw.log ]]; then echo "file|/var/log/ufw.log|UFW"; else echo "kgrep|UFW|UFW (kernel log)"; fi
              echo "kgrep|UFW DOCKER BLOCK|Blocked by Docker/UFW fix" ;;
    ssh)      echo "journal|ssh|SSH service"; [[ -f /var/log/auth.log ]] && echo "file|/var/log/auth.log|auth.log" ;;
    certs)    echo "file|/var/log/letsencrypt/letsencrypt.log|certbot" ;;
    updates)  echo "file|/var/log/unattended-upgrades/unattended-upgrades.log|unattended-upgrades" ;;
  esac
}

# log_show kind target mode(view|follow) [lines]
log_show() {
  local kind="$1" tgt="$2" mode="$3" n="${4:-$LOG_LINES}"
  case "$kind" in
    file)
      [[ -f "$tgt" ]] || { no_log "No log yet at $tgt"; return; }
      if [[ "$mode" == follow ]]; then follow_cmd tail -n 20 -F "$tgt"; else tail -n "$n" "$tgt" | page_out; fi ;;
    journal)
      command -v journalctl >/dev/null || { no_log "journalctl is not available."; return; }
      if [[ "$mode" == follow ]]; then follow_cmd journalctl -u "$tgt" -n 20 -f --no-pager; else journalctl -u "$tgt" -n "$n" --no-pager | page_out; fi ;;
    kgrep)
      if [[ -f /var/log/kern.log ]]; then
        if [[ "$mode" == follow ]]; then follow_cmd bash -c "tail -n 0 -F /var/log/kern.log | grep --line-buffered -F '$tgt'"
        else grep -F "$tgt" /var/log/kern.log | tail -n "$n" | page_out; fi
      else
        if [[ "$mode" == follow ]]; then follow_cmd journalctl -k -f --no-pager --grep "$tgt"
        else journalctl -k -n "$n" --no-pager --grep "$tgt" | page_out; fi
      fi ;;
    docker)
      app_present "$tgt" || { no_log "${STAGE_TITLE[$tgt]} is not installed (or Docker is not running)."; return; }
      if [[ "$mode" == follow ]]; then follow_cmd compose "$tgt" logs -f --tail 20; else compose "$tgt" logs --no-color --tail "$n" 2>&1 | page_out; fi ;;
    ocfile)
      app_present owncloud || { no_log "ownCloud is not installed."; return; }
      if [[ "$mode" == follow ]]; then follow_cmd compose owncloud exec -T owncloud tail -n 20 -F /mnt/data/files/owncloud.log
      else compose owncloud exec -T owncloud tail -n "$n" /mnt/data/files/owncloud.log 2>&1 | page_out; fi ;;
  esac
}

# log_pick ID → lets you choose one source of a component, then view/follow
log_pick() {
  local id="$1" srcs=() line c i n mode kind tgt
  while IFS= read -r line; do [[ -n "$line" ]] && srcs+=("$line"); done < <(log_src "$id")
  (( ${#srcs[@]} == 0 )) && { no_log "No logs found for this component yet."; return; }
  if (( ${#srcs[@]} == 1 )); then line="${srcs[0]}"
  else
    echo; for i in "${!srcs[@]}"; do printf '   %d) %s\n' $((i+1)) "${srcs[$i]##*|}"; done; echo "   0) Back"
    read -r -p "  Which log: " c || return
    [[ "$c" =~ ^[0-9]+$ ]] && (( c >= 1 && c <= ${#srcs[@]} )) || return
    line="${srcs[$((c-1))]}"
  fi
  echo "   ${C_BOLD}v${C_0}) view last lines   ${C_BOLD}f${C_0}) follow live   ${C_BOLD}0${C_0}) back"
  read -r -p "  Choose [v/f/0]: " mode || return
  case "$mode" in
    v|V|"") ask n "How many lines" "$LOG_LINES"; [[ "$n" =~ ^[0-9]+$ ]] || n=$LOG_LINES
            IFS='|' read -r kind tgt _ <<<"$line"; log_show "$kind" "$tgt" view "$n" ;;
    f|F)    IFS='|' read -r kind tgt _ <<<"$line"; log_show "$kind" "$tgt" follow ;;
  esac
}

# log_search → one word or IP across every log (files, journal, containers)
log_search() {
  local term days f s out
  ask term "Search for (text or IP, case-insensitive)"; [[ -z "$term" ]] && return
  ask days "Search the systemd journal for the last N days" "7"; [[ "$days" =~ ^[0-9]+$ ]] || days=7
  {
    printf '=== Search for "%s" — %s ===\n' "$term" "$(date '+%F %T')"
    for f in "$MS_LOG" /var/log/nginx/*.log /var/log/fail2ban.log /var/log/ufw.log /var/log/auth.log \
             /var/log/kern.log /var/log/letsencrypt/letsencrypt.log /var/log/openvpn/status.log \
             /var/log/unattended-upgrades/unattended-upgrades.log; do
      [[ -f "$f" ]] || continue
      out="$(grep -a -i -F -- "$term" "$f" 2>/dev/null | tail -n 50)"
      [[ -n "$out" ]] && printf '\n--- %s ---\n%s\n' "$f" "$out"
    done
    if command -v journalctl >/dev/null; then
      out="$(journalctl --since "${days} days ago" --no-pager -u ssh -u openvpn-server@server -k 2>/dev/null | grep -a -i -F -- "$term" | tail -n 50)"
      [[ -n "$out" ]] && printf '\n--- journal (ssh, openvpn, kernel; last %s days) ---\n%s\n' "$days" "$out"
    fi
    for s in jitsi owncloud wireguard; do
      app_present "$s" || continue
      out="$(compose "$s" logs --no-color --since "$((days*24))h" 2>&1 | grep -a -i -F -- "$term" | tail -n 50)"
      [[ -n "$out" ]] && printf '\n--- %s containers ---\n%s\n' "$s" "$out"
    done
    printf '\n=== end of results (up to 50 lines per log) ===\n'
  } | page_out
  [[ -t 1 ]] || pause
}

menu_logs() {
  local c
  while true; do
    title "Logs"
    cat <<'EOF'
   1) master_script (every run of this script)   7) fail2ban (bans / unbans)
   2) Jitsi Meet containers                      8) UFW firewall + Docker blocks
   3) ownCloud containers + owncloud.log         9) SSH logins
   4) WireGuard (wg-easy) container             10) Certificates (certbot)
   5) OpenVPN service + connected clients       11) Security updates
   6) Nginx (per site access / error)
   s) Search all logs for a word or IP           0) Back
EOF
    read -r -p "  Choose: " c || return
    case "$c" in
      1) log_pick script ;;  2) log_pick jitsi ;;  3) log_pick owncloud ;;  4) log_pick wireguard ;;
      5) log_pick openvpn ;; 6) log_pick nginx ;;  7) log_pick fail2ban ;;  8) log_pick ufw ;;
      9) log_pick ssh ;;    10) log_pick certs ;; 11) log_pick updates ;;
      s|S) log_search ;;
      0|b|q) return ;;
    esac
  done
}

# =============================================================================
#  UNINSTALL ONE COMPONENT (others untouched)
# =============================================================================
uninstall_component() {
  local s="$1" deldata="$2" d
  d="$(state_get "DOMAIN_$s")"
  case "$s" in
    jitsi|owncloud|wireguard)
      if [[ -f "$MS_OPT/$s/docker-compose.yml" ]]; then
        if [[ "$deldata" == 1 ]]; then run "Removing $s containers, volumes and images" compose "$s" down -v --rmi all --remove-orphans
        else run "Removing $s containers (data volumes kept)" compose "$s" down --remove-orphans; fi
      fi
      nginx_site_remove "$s"
      [[ "$deldata" == 1 ]] && rm -rf "${MS_OPT:?}/$s"
      ;;
    openvpn)
      if [[ -f /etc/openvpn/server/server.conf ]]; then
        [[ -f "$OVPN_SCRIPT" ]] || curl -fsSL -o "$OVPN_SCRIPT" https://raw.githubusercontent.com/angristan/openvpn-install/master/openvpn-install.sh
        run "Uninstalling OpenVPN" ovpn uninstall --force
      fi
      [[ "$deldata" == 1 ]] && rm -rf "$MS_OVPN_CLIENTS" "${MS_OPT:?}/openvpn"
      ;;
  esac
  ufw_close "$s"
  [[ -f "$F2B_DIR/ms-$s.conf" ]] && { rm -f "$F2B_DIR/ms-$s.conf"; f2b_reload; }
  port_release "$s"; gate_clear "$s"; state_del "SKIP_$s"
  [[ "$s" == openvpn || "$s" == wireguard ]] && vpn_forwarding_sync
  if [[ -n "$d" ]] && ask_yn "Also delete the certificate for $d?" N; then cert_remove "$d"; state_del "DOMAIN_$s"; fi
}
menu_uninstall() {
  local c s list=() i=1 dd=0
  title "Uninstall one component"
  for s in "${APPS[@]}"; do
    if gate_ok "$s" || [[ -d "$MS_OPT/$s" ]] || [[ "$s" == openvpn && -f /etc/openvpn/server/server.conf ]]; then list+=("$s"); printf '  %d) %s\n' "$i" "${STAGE_TITLE[$s]}"; i=$((i+1)); fi
  done
  (( ${#list[@]} == 0 )) && { info "No app component is installed."; pause; return; }
  echo "  0) Back"; read -r -p "  Choose: " c || return
  [[ "$c" =~ ^[0-9]+$ ]] && (( c >= 1 && c <= ${#list[@]} )) || return
  s="${list[$((c-1))]}"
  echo; warn "This removes ${C_BOLD}${STAGE_TITLE[$s]}${C_0}: its containers/service, Nginx site, firewall rules (ms:$s) and gate."
  echo "    Docker, Nginx, certbot, UFW, fail2ban and every other component stay as they are."
  ask_yn "Also delete its DATA (volumes, config, VPN profiles)? This cannot be undone" N && dd=1
  confirm_name "$s" || { pause; return; }
  uninstall_component "$s" "$dd"
  ok "${STAGE_TITLE[$s]} removed."
  echo; info "Re-checking the other components:"
  for c in "${STAGES[@]}"; do [[ "$c" == "$s" ]] && continue; gate_ok "$c" && status_line "$c"; done
  pause
}

# =============================================================================
#  ERASE EVERYTHING (typed phrase + 10 s countdown, SSH kept safe)
# =============================================================================
erase_countdown() {
  local i k cancelled=0
  trap 'cancelled=1' INT
  for (( i=10; i>0; i-- )); do
    printf '\r  %sErasing in %2d s — press any key or Ctrl+C to cancel %s' "$C_R$C_BOLD" "$i" "$C_0"
    if read -r -s -n 1 -t 1 k; then cancelled=1; fi
    (( cancelled )) && break
  done
  trap 'echo; warn "Interrupted."; exit 130' INT; echo
  (( cancelled )) && { ok "Cancelled — nothing was erased."; return 1; }
  return 0
}
menu_erase() {
  local a sp
  title "${C_R}ERASE EVERYTHING${C_0}"
  sp="$(ssh_port)"
  cat <<EOF
  This permanently removes:
   • Jitsi, ownCloud and wg-easy containers, volumes, images and ALL their data
   • OpenVPN server and all client profiles
   • All ms-* Nginx sites and certificates, then Nginx and certbot
   • Docker Engine and /var/lib/docker (every container on this server)
   • fail2ban ms-* jails, the Docker/UFW leak fix, every UFW rule tagged ms:* except ms:ssh
   • $MS_ETC and $MS_OPT

  Kept so you stay connected: UFW stays ON, SSH port $sp stays allowed, SSH keeps port $sp.
  ${C_R}No backup is made. Erased data cannot be recovered.${C_0}

EOF
  read -r -p "  Confirmation 1 of 2 — type ERASE EVERYTHING: " a || return
  [[ "$a" == "ERASE EVERYTHING" ]] || { ok "Cancelled — nothing was erased."; pause; return; }
  echo "  Confirmation 2 of 2:"
  erase_countdown || { pause; return; }
  erase_all
  pause
  exit 0
}
erase_all() {
  local s d sp report="/var/log/master_script.erase.log"
  sp="$(ssh_port)"
  { echo "master_script erase — $(date)"; } >"$report"
  MS_LOG="$report"
  title "Erasing"
  for s in jitsi owncloud wireguard; do
    if [[ -f "$MS_OPT/$s/docker-compose.yml" ]] && docker_ok; then run "Removing $s" compose "$s" down -v --rmi all --remove-orphans; fi
  done
  if [[ -f /etc/openvpn/server/server.conf ]]; then
    [[ -f "$OVPN_SCRIPT" ]] || curl -fsSL -o "$OVPN_SCRIPT" https://raw.githubusercontent.com/angristan/openvpn-install/master/openvpn-install.sh
    run "Uninstalling OpenVPN" ovpn uninstall --force
  fi
  rm -rf "$MS_OVPN_CLIENTS"
  if command -v certbot >/dev/null; then
    for s in jitsi owncloud wireguard; do d="$(state_get "DOMAIN_$s")"; [[ -n "$d" ]] && cert_remove "$d"; done
  fi
  rm -f /etc/nginx/sites-enabled/ms-* /etc/nginx/sites-available/ms-* /etc/nginx/conf.d/ms-base.conf /etc/nginx/snippets/ms-security-headers.conf /etc/nginx/snippets/ms-ssl.conf
  run "Removing Nginx and certbot" env DEBIAN_FRONTEND=noninteractive apt-get purge -y -q nginx nginx-common nginx-core certbot python3-certbot
  rm -rf "$MS_ACME_ROOT"
  if command -v docker >/dev/null; then
    run "Removing Docker Engine" env DEBIAN_FRONTEND=noninteractive apt-get purge -y -q docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin docker-ce-rootless-extras
    rm -rf /var/lib/docker /var/lib/containerd /etc/docker /etc/apt/sources.list.d/docker.sources /etc/apt/keyrings/docker.asc
  fi
  rm -f "$F2B_DIR"/ms-base.conf "$F2B_DIR"/ms-web.conf "$F2B_DIR"/ms-zz-ignore.conf "$F2B_DIR"/ms-toggle-*.local
  # keep the sshd jail definition so SSH stays protected
  command -v fail2ban-client >/dev/null && { f2b_reload || true; }
  if command -v ufw >/dev/null; then
    docker_ufw_fix_remove
    for s in web jitsi openvpn wireguard custom; do ufw_close "$s"; done
    ufw status | grep -qE "^$sp/tcp .*ALLOW" || ufw allow proto tcp to any port "$sp" comment "ms:ssh" >>"$MS_LOG" 2>&1
    ok "UFW stays on; SSH $sp/tcp allowed."
  fi
  if [[ -f /etc/ssh/sshd_config.d/00-ms-hardening.conf ]]; then
    rm -f /etc/ssh/sshd_config.d/00-ms-hardening.conf
    [[ "$sp" != 22 ]] && printf '# kept by master_script erase so you stay connected\nPort %s\n' "$sp" >/etc/ssh/sshd_config.d/00-ms-port.conf
    if sshd -t >>"$MS_LOG" 2>&1; then systemctl daemon-reload; systemctl restart ssh.socket >>"$MS_LOG" 2>&1 || true; systemctl restart ssh >>"$MS_LOG" 2>&1 || true; ok "SSH settings restored (port $sp kept)."; fi
  fi
  rm -f "$MS_SYSCTL" /etc/apt/apt.conf.d/52ms-unattended; sysctl --system >/dev/null 2>&1 || true
  rm -rf "${MS_ETC:?}" "${MS_OPT:?}"
  apt-get autoremove -y -q >>"$MS_LOG" 2>&1 || true
  echo; ok "Everything was erased. Report: $report"
}

# =============================================================================
#  MAIN MENU
# =============================================================================
main_menu() {
  local c nxt
  while true; do
    dashboard
    nxt="$(next_stage)"
    printf '\n  %sMAIN MENU%s\n' "$C_BOLD" "$C_0"
    printf '   1) Install / continue setup %s\n' "$C_D(next: ${STAGE_TITLE[$nxt]:-all done})$C_0"
    cat <<EOF
   2) Jitsi Meet        – users & service
   3) ownCloud          – users, apps, backup
   4) OpenVPN           – clients
   5) WireGuard         – web UI & peers
   6) Firewall (UFW)    – rules
   7) fail2ban          – jails & bans
   8) Certificates      – list & renew
   9) Uninstall one component
   ${C_R}x) ERASE EVERYTHING${C_0}
   l) Logs (all components)
   h) Hardening / SSH   r) Refresh   q) Quit
EOF
    read -r -p "  Choose [1-9/x/h/r/l/q]: " c || exit 0
    case "$c" in
      1) menu_install ;;  2) menu_jitsi ;;  3) menu_owncloud ;;  4) menu_openvpn ;;  5) menu_wireguard ;;
      6) menu_firewall ;; 7) menu_fail2ban ;; 8) menu_certs ;; 9) menu_uninstall ;;
      x|X) menu_erase ;; h|H) menu_harden ;; l|L) menu_logs ;; r|R) : ;;
      q|Q|0) echo; ok "Bye."; exit 0 ;;
      *) warn "Unknown choice." ;;
    esac
  done
}

usage() {
  cat <<EOF
master_script.sh v$MS_VERSION — guided, gated setup for Ubuntu Server 24.04 / 26.04

  sudo bash master_script.sh            interactive menu (status dashboard first)
  sudo bash master_script.sh --status   print the status dashboard and exit
  bash master_script.sh --help          this help
  bash master_script.sh --version       print version

State: $MS_ETC   Apps: $MS_OPT   Log: $MS_LOG
EOF
}

main() {
  case "${1:-}" in
    -h|--help) usage; exit 0 ;;
    -v|--version) echo "$MS_VERSION"; exit 0 ;;
  esac
  [[ $EUID -eq 0 ]] || { err "Run as root: sudo bash $0"; exit 1; }
  [[ "$(os_id)" == ubuntu ]] || warn "This script targets Ubuntu Server 24.04 / 26.04 (detected: $(os_id) $(os_version))."
  ms_init_dirs
  trap 'echo; warn "Interrupted."; exit 130' INT
  log "==== start v$MS_VERSION ${1:-} ===="
  case "${1:-}" in
    --status) dashboard; exit 0 ;;
    "") main_menu ;;
    *) usage; exit 1 ;;
  esac
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then main "$@"; fi
