#!/usr/bin/env bash
# =============================================================================
#  master_script.sh — guided server setup for Ubuntu Server 24.04 / 26.04
#
#  Components : Jitsi Meet (Docker) · ownCloud 10 (Docker)
#               OpenVPN (angristan/openvpn-install) · WireGuard (angristan/wireguard-install)
#  Shared     : Docker · Nginx + Let's Encrypt (installed automatically when needed)
#  Security   : UFW · fail2ban · SSH hardening · automatic updates · Docker/UFW leak fix
#  Extras     : encrypted backups (age) · self-healing · logs · privacy defaults
#
#  Usage      : sudo bash master_script.sh                    (guided menu)
#               sudo bash master_script.sh --status           (status only)
#               sudo bash master_script.sh --config FILE      (unattended install)
#               bash master_script.sh --help
# =============================================================================

MS_VERSION="3.3.6"

# ---- paths (overridable for testing) ----------------------------------------
MS_ETC="${MS_ETC:-/etc/master_script}"
MS_OPT="${MS_OPT:-/opt/master_script}"
MS_LOG="${MS_LOG:-/var/log/master_script.log}"
MS_BKP="${MS_BKP:-/var/backups/master_script}"
MS_STATE="$MS_ETC/state.conf"
MS_GATES="$MS_ETC/gates"
MS_BACKUP="$MS_ETC/backup"          # copies of config files before edits
MS_ALERTS="$MS_ETC/alerts"
MS_AGE_PUB="$MS_ETC/backup.pub"     # public key only; the private key never stays here
MS_SELF="$MS_OPT/master_script.sh"  # copy used by the scheduled tasks
MS_ACME_ROOT="/var/www/ms-acme"
MS_OVPN_CLIENTS="/root/ovpn-clients"
MS_WG_CLIENTS="/root/wg-clients"
MS_SYSCTL="/etc/sysctl.d/99-master-script.conf"
MS_LOCK="/run/master_script.lock"
MS_TMUX="master_script"

# ---- pinned, tested upstream versions (change only through Upgrade) ---------
PIN_JITSI="stable-11509-2"
PIN_OWNCLOUD="10.16.8"
PIN_MARIADB="10.11"
PIN_REDIS="7"
PIN_OVPN_COMMIT="b330a02a1a3004a40698a9f3f98305e2b56dc75b"
PIN_WG_COMMIT="76c22c1f7cbd8fef329434c1ad33697bc6336bdb"

APPS=(jitsi owncloud openvpn wireguard)
WEB_APPS=(jitsi owncloud)
declare -A STAGE_TITLE=(
  [harden]="Firewall & SSH"   [base]="Docker"          [proxy]="Web proxy"
  [jitsi]="Jitsi Meet"        [owncloud]="ownCloud"    [openvpn]="OpenVPN"
  [wireguard]="WireGuard"
)

# ---- colours ------------------------------------------------------------------
if [[ -t 1 && -z "${NO_COLOR:-}" ]]; then
  C_R=$'\e[31m'; C_G=$'\e[32m'; C_Y=$'\e[33m'; C_B=$'\e[34m'
  C_C=$'\e[36m'; C_W=$'\e[97m'; C_D=$'\e[2m'; C_BOLD=$'\e[1m'; C_0=$'\e[0m'
else
  C_R=""; C_G=""; C_Y=""; C_B=""; C_C=""; C_W=""; C_D=""; C_BOLD=""; C_0=""
fi
STAR="${C_Y}★${C_0}"

# ---- output helpers -----------------------------------------------------------
_ts()    { date '+%F %T'; }
log()    { mkdir -p "$(dirname "$MS_LOG")" 2>/dev/null; printf '%s %s\n' "$(_ts)" "$*" >>"$MS_LOG" 2>/dev/null || true; }
info()   { printf '%s➜%s %s\n' "$C_C" "$C_0" "$*"; log "INFO  $*"; }
ok()     { printf '%s✔%s %s\n' "$C_G" "$C_0" "$*"; log "OK    $*"; }
warn()   { printf '%s⚠%s  %s\n' "$C_Y" "$C_0" "$*"; log "WARN  $*"; }
err()    { printf '%s✖%s %s\n' "$C_R" "$C_0" "$*" >&2; log "ERROR $*"; }
hr()     { printf '%s%s%s\n' "$C_D" "────────────────────────────────────────────────────────────" "$C_0"; }
title()  { echo; printf '%s%s %s %s\n' "$C_B$C_BOLD" "▌" "$*" "$C_0"; hr; }
pause()  { [[ -n "${MS_UNATTENDED:-}" ]] && return 0; echo; read -r -p "  Press Enter to continue… " _ || true; }

# run "description" cmd args…  → command output goes to the log, the command line
# itself is NEVER logged (it may contain passwords); prints ✔ or ✖
run() {
  local desc="$1" out rc; shift
  printf '  %s…%s %s' "$C_D" "$C_0" "$desc"
  log "RUN   $desc"
  out="$(mktemp 2>/dev/null || echo "/tmp/ms-run.$$")"
  if "$@" >"$out" 2>&1; then
    cat "$out" >>"$MS_LOG" 2>/dev/null; rm -f "$out"
    printf '\r  %s✔%s %s\n' "$C_G" "$C_0" "$desc"; return 0
  else
    rc=$?
    cat "$out" >>"$MS_LOG" 2>/dev/null
    printf '\r  %s✖%s %s %s(exit %s)%s\n' "$C_R" "$C_0" "$desc" "$C_D" "$rc" "$C_0"
    run_show_error "$out"; rm -f "$out"
    log "FAIL  $desc (exit $rc)"; return "$rc"
  fi
}
# run_show_error file → the exact error lines of a failed step (secrets masked) + what they mean
run_show_error() {
  local lines meaning
  lines="$(err_lines <"$1" | tail -n 6)"
  [[ -z "$lines" ]] && lines="$(err_mask <"$1" | grep -v '^[[:space:]]*$' | tail -n 4)"
  [[ -n "$lines" ]] && printf '%s\n' "$lines" | cut -c1-200 | sed "s/^/      ${C_Y}│${C_0} /"
  if meaning="$(err_explain "$lines")"; then printf '      %sWhat it means:%s %s\n' "$C_C" "$C_0" "$meaning"; fi
  return 0
}
err_mask() { sed -E 's/\x1b\[[0-9;]*[A-Za-z]//g; s/((pass(word)?|secret|token|key)[a-z_]*[=:][[:space:]]*)[^[:space:],;]+/\1•••/Ig'; }
err_lines() {
  err_mask | grep -iE '^E: |^Err:|^W: .*(fail|lock)|failure|fatal|error|emerg|crit|denied|not writable|failed|panic|exception|cannot|unable|refused|no space|not found|permission|could not' \
    | grep -viE 'error_log|errorlog|loglevel|log_level' | awk '!seen[$0]++' || true
}
err_explain() {   # plain-language meaning of well-known errors (apt first)
  case "$1" in
    *"Could not get lock"*|*"Unable to acquire the dpkg frontend lock"*|*"is another process using it"*)
      echo "Another program is installing packages (on a new server: Ubuntu's automatic updates). Wait a few minutes, then Retry." ;;
    *"dpkg was interrupted"*) echo "An earlier package installation was interrupted. Retry repairs it first." ;;
    *"Unable to locate package"*|*"has no installation candidate"*) echo "A package is not available from this server's package sources (Ubuntu release or sources list)." ;;
    *"Temporary failure resolving"*|*"Could not resolve"*|*"Failed to fetch"*|*"Connection timed out"*) echo "The server cannot reach the Ubuntu package mirrors (network or DNS)." ;;
    *"Unmet dependencies"*|*"held broken packages"*) echo "Installed packages conflict. Run: sudo apt-get -f install, then Retry." ;;
    *"No space left"*|*"no space left"*) echo "The disk is full: Tools › Clean up disk." ;;
    *"IPv6 support not enabled"*) echo "This server's firewall has no IPv6 (IPV6=no in /etc/default/ufw, or no IPv6 in the kernel): IPv6 rules cannot be added here." ;;
    *) declare -F hc_explain >/dev/null && hc_explain "$1" ;;
  esac
}

# ---- answers file (--config) ------------------------------------------------
declare -A ANSWERS=()
load_answers() {   # KEY=VALUE lines; never sourced, keys must be UPPER_CASE
  local f="$1" k v
  [[ -r "$f" ]] || { err "Cannot read answers file $f"; return 1; }
  while IFS='=' read -r k v; do
    [[ "$k" =~ ^[A-Z][A-Z0-9_]*$ ]] || continue
    v="${v%$'\r'}"; v="${v#\"}"; v="${v%\"}"
    ANSWERS[$k]="$v"
  done <"$f"
  MS_UNATTENDED=1
}
answer() { [[ -n "${ANSWERS[$1]+x}" ]] && { printf '%s' "${ANSWERS[$1]}"; return 0; }; return 1; }

# ---- input helpers (numbers everywhere; Enter = 0) --------------------------
# choose VAR max ["prompt"] → reads a number 0..max (Enter = 0)
choose() {
  local _ch_v="$1" _ch_max="$2" _ch_p="${3:-Choose}" _ch_a
  while true; do
    read -r -p "  $_ch_p [0]: " _ch_a || _ch_a=0
    _ch_a="${_ch_a//[[:space:]]/}"; _ch_a="${_ch_a:-0}"
    if [[ "$_ch_a" =~ ^[0-9]+$ ]] && (( 10#$_ch_a <= _ch_max )); then printf -v "$_ch_v" '%s' "$((10#$_ch_a))"; return 0; fi
    warn "Type a number from 0 to $_ch_max."
  done
}
# pick VAR KEY "Question" "Option 1" "Option 2" … → prints numbered options and
# "0) <zero-label>" (PICK_ZERO, default "Skip"); Enter = 0. Answers file: KEY=<number>
PICK_ZERO="Skip"
pick() {
  local _pk_v="$1" _pk_key="$2" _pk_q="$3"; shift 3
  local _pk_i=1 _pk_o _pk_a
  if [[ -n "$_pk_key" ]] && _pk_a="$(answer "$_pk_key")"; then printf -v "$_pk_v" '%s' "$_pk_a"; PICK_ZERO="Skip"; return 0; fi
  echo "  $_pk_q"
  for _pk_o in "$@"; do printf '    %d) %s\n' "$_pk_i" "$_pk_o"; _pk_i=$((_pk_i+1)); done
  printf '    0) %s\n' "$PICK_ZERO"
  choose _pk_a $(( _pk_i - 1 ))
  PICK_ZERO="Skip"
  printf -v "$_pk_v" '%s' "$_pk_a"
}
# yn KEY "Question" yes|no ["why"] → numbered Yes/No, ★ on the recommended one;
# 0 / Enter = skip (= No). Answers file: KEY=1|2|yes|no
yn() {
  local _yn_key="$1" _yn_q="$2" _yn_rec="$3" _yn_why="${4:-}" _yn_c _yn_y="Yes" _yn_n="No" _yn_a
  if [[ -n "$_yn_key" ]] && _yn_a="$(answer "$_yn_key")"; then [[ "$_yn_a" =~ ^(1|y|Y|yes|YES|true)$ ]]; return; fi
  if [[ "$_yn_rec" == yes ]]; then _yn_y="Yes $STAR${_yn_why:+ — $_yn_why}"; else _yn_n="No $STAR${_yn_why:+ — $_yn_why}"; fi
  pick _yn_c "" "$_yn_q" "$_yn_y" "$_yn_n"
  [[ "$_yn_c" == 1 ]]
}
# ask VAR KEY "Question" "default" → typed input; Enter = default; "0" = back (returns 1)
ask() {
  local __v="$1" __key="$2" __q="$3" __def="${4:-}" __a
  if [[ -n "$__key" ]] && __a="$(answer "$__key")"; then printf -v "$__v" '%s' "$__a"; return 0; fi
  if [[ -n "$__def" ]]; then read -r -p "  $__q (0 = back) [$__def]: " __a || __a=0; __a="${__a:-$__def}"
  else read -r -p "  $__q (0 = back): " __a || __a=0; fi
  __a="${__a#"${__a%%[![:space:]]*}"}"; __a="${__a%"${__a##*[![:space:]]}"}"
  [[ "$__a" == 0 ]] && return 1
  printf -v "$__v" '%s' "$__a"
}
# ask_secret VAR KEY "Question" → asked twice; Enter = generate (shown once, never stored)
ask_secret() {
  local __v="$1" __key="$2" __q="$3" __a __b
  if [[ -n "$__key" ]] && __a="$(answer "$__key")" && [[ -n "$__a" ]]; then printf -v "$__v" '%s' "$__a"; return 0; fi
  if [[ -n "${MS_UNATTENDED:-}" ]]; then
    __a="$(gen_pass 20)"; info "Generated password: ${C_W}$__a${C_0}  (shown once — save it now)"
    printf -v "$__v" '%s' "$__a"; return 0
  fi
  while true; do
    read -r -s -p "  $__q (Enter = generate): " __a || true; echo
    if [[ -z "$__a" ]]; then __a="$(gen_pass 20)"; info "Generated: ${C_W}$__a${C_0}  (shown once, not stored — save it now)"; break; fi
    if (( ${#__a} < 10 )); then warn "Use at least 10 characters."; continue; fi
    read -r -s -p "  Repeat: " __b || true; echo
    [[ "$__a" == "$__b" ]] && break; warn "Passwords don't match."
  done
  printf -v "$__v" '%s' "$__a"
}
# confirm_name "thing" → user must type it exactly
confirm_name() {
  local want="$1" a
  read -r -p "  Type ${C_BOLD}$want${C_0} to confirm (anything else cancels): " a || true
  [[ "$a" == "$want" ]] || { warn "Not confirmed, nothing changed."; return 1; }
}

gen_pass() { local n="${1:-24}"; LC_ALL=C tr -dc 'A-Za-z0-9' </dev/urandom 2>/dev/null | head -c "$n"; }

valid_domain() { [[ "$1" =~ ^([a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?\.)+[a-zA-Z]{2,63}$ ]]; }
valid_email()  { [[ "$1" =~ ^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$ ]]; }
valid_port()   { [[ "$1" =~ ^[0-9]+$ ]] && (( $1 >= 1 && $1 <= 65535 )); }
valid_user()   { [[ "$1" =~ ^[a-zA-Z0-9._-]{2,64}$ ]]; }
valid_ipv4()   { [[ "$1" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] && (( BASH_REMATCH[1]<256 && BASH_REMATCH[2]<256 && BASH_REMATCH[3]<256 && BASH_REMATCH[4]<256 )); }
valid_ipcidr() { [[ "$1" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}(/[0-9]{1,2})?$ || "$1" =~ ^[0-9a-fA-F:]+(/[0-9]{1,3})?$ ]]; }
is_private_ipv4() { [[ "$1" =~ ^(10\.|192\.168\.|172\.(1[6-9]|2[0-9]|3[01])\.|100\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\.|127\.) ]]; }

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
backup_file() {
  local f="$1"; [[ -e "$f" ]] || return 0
  mkdir -p "$MS_BACKUP"
  cp -a "$f" "$MS_BACKUP/$(basename "$f").$(date +%Y%m%d-%H%M%S)"
}

# ---- guided install steps (remembered so an interrupted install can resume) --
STEP_COMP=""; STEP_TOTAL=0
step() {   # step N "name"
  printf '\n  %sStep %s/%s · %s%s\n' "$C_BOLD" "$1" "$STEP_TOTAL" "$2" "$C_0"
  state_set INSTALLING "$STEP_COMP:$1:$2"
}
steps_begin() { STEP_COMP="$1"; STEP_TOTAL="$2"; state_set INSTALLING "$1:0:start"; }
steps_end()   { state_del INSTALLING; STEP_COMP=""; }

# ---- system facts -------------------------------------------------------------
os_id()      { . /etc/os-release 2>/dev/null; echo "${ID:-unknown}"; }
os_version() { . /etc/os-release 2>/dev/null; echo "${VERSION_ID:-0}"; }
os_codename(){ . /etc/os-release 2>/dev/null; echo "${VERSION_CODENAME:-${UBUNTU_CODENAME:-}}"; }

# local_ipv4 → the server's own outgoing IPv4, read from the routing table
# (privacy: no outside "what is my IP" service is ever contacted)
local_ipv4() { ip -4 route get 192.0.2.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src"){print $(i+1); exit}}'; }
public_ip() { state_get PUBLIC_IP; }

# resolve_a domain → first IPv4 address, via the server's own resolver
resolve_a() {
  local d="$1" r=""
  command -v dig >/dev/null 2>&1 && r="$(dig +short A "$d" 2>/dev/null | grep -E '^[0-9.]+$' | head -n1)"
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

# port claims: PORT_<comp>="10000/udp 8000/tcp"  (who uses which port)
port_owner() {
  local p="$1" proto="$2"
  grep -E "^PORT_[a-z]+=.*\b$p/$proto\b" "$MS_STATE" 2>/dev/null | head -n1 | sed -E 's/^PORT_([a-z]+)=.*/\1/'
}
port_claim()   { local c="$1"; shift; state_set "PORT_$c" "$*"; }
port_release() { state_del "PORT_$1"; }
# port_used_by_other comp port proto → 0 if another component still claims it
port_used_by_other() {
  local comp="$1" p="$2" proto="$3"
  grep -E "^PORT_[a-z]+=.*\b$p/$proto\b" "$MS_STATE" 2>/dev/null | grep -vqE "^PORT_$comp=" || return 1
}

# check_port_free comp port proto → refuses ports used by others
check_port_free() {
  local comp="$1" p="$2" proto="$3" owner
  owner="$(port_owner "$p" "$proto")"
  if [[ -n "$owner" && "$owner" != "$comp" ]]; then err "Port $p/$proto is already used by ${STAGE_TITLE[$owner]:-$owner}."; return 1; fi
  if port_busy "$p" "$proto" && [[ "$owner" != "$comp" ]]; then
    err "Port $p/$proto is already in use on this server:"; ss -lnp "sport = :$p" 2>/dev/null | sed 's/^/    /' | head -n5
    return 1
  fi
  return 0
}

# ask_port VAR comp KEY "label" default proto → returns 1 on "0 = back"
ask_port() {
  local __v="$1" __comp="$2" __key="$3" __label="$4" __def="$5" __proto="$6" __p
  while true; do
    ask __p "$__key" "$__label port ($__proto)" "$__def" || return 1
    valid_port "$__p" || { warn "Not a valid port."; [[ -n "${MS_UNATTENDED:-}" ]] && return 1; continue; }
    check_port_free "$__comp" "$__p" "$__proto" && break
    [[ -n "${MS_UNATTENDED:-}" ]] && return 1
    warn "Choose a different port."
  done
  printf -v "$__v" '%s' "$__p"
}

has_ipv6()   { [[ -s /proc/net/if_inet6 ]]; }
docker_ok()  { command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; }
compose()    { local comp="$1"; shift; ( cd "$MS_OPT/$comp" && docker compose -p "ms-$comp" "$@" ); }
ctr_running() { docker ps --filter "label=com.docker.compose.project=ms-$1" --filter status=running -q 2>/dev/null | wc -l; }
ctr_total()   { docker ps -a --filter "label=com.docker.compose.project=ms-$1" -q 2>/dev/null | wc -l; }

# http_code domain [path] → status code via local nginx (never via a proxy)
http_code() {
  curl -s --noproxy '*' -o /dev/null -w '%{http_code}' --max-time 15 --resolve "$1:443:127.0.0.1" "https://$1${2:-/}" 2>/dev/null
}

# https_ok domain [path] → 0 when the site answers 200 (re-checked on every call; use with wait_until)
https_ok() { [[ "$(http_code "$1" "${2:-/}")" == 200 ]]; }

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
    log "RETRY $i/$n in $((i*20))s"; sleep $((i*20)); i=$((i+1))
  done
}

# ---- apt: wait for the package lock (Ubuntu's automatic updates) instead of failing at once ----
APT_LOCK_WAIT="${APT_LOCK_WAIT:-900}"
apt_busy() { pgrep -x 'apt|apt-get|dpkg|unattended-upgr|apt.systemd.dai' >/dev/null 2>&1; }
apt_ready() {   # visible wait, before the first package step
  local t=0
  apt_busy || return 0
  log "WAIT  package lock held (automatic updates)"
  while apt_busy && (( t < APT_LOCK_WAIT )); do
    printf '\r  %s…%s Waiting for Ubuntu'"'"'s automatic updates to finish (%dm %02ds)  ' "$C_D" "$C_0" $((t/60)) $((t%60))
    sleep 5; t=$((t+5))
  done
  if apt_busy; then printf '\r  %s⚠%s  Automatic updates still running after %d min — continuing (apt waits for the lock)\n' "$C_Y" "$C_0" $((t/60))
  else printf '\r  %s✔%s Automatic updates finished (%dm %02ds)                     \n' "$C_G" "$C_0" $((t/60)) $((t%60)); fi
}
apt_update() { apt-get -o DPkg::Lock::Timeout="$APT_LOCK_WAIT" update -q; }
apt_install() {
  local o rc; o="$(mktemp 2>/dev/null || echo "/tmp/ms-apt.$$")"
  DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout="$APT_LOCK_WAIT" install -y -q -o Dpkg::Options::=--force-confold "$@" >"$o" 2>&1; rc=$?
  cat "$o"
  if (( rc != 0 )) && grep -q "dpkg was interrupted" "$o"; then
    echo "== repairing the interrupted dpkg run, then retrying once"
    DEBIAN_FRONTEND=noninteractive dpkg --configure -a
    DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout="$APT_LOCK_WAIT" install -y -q -o Dpkg::Options::=--force-confold "$@"; rc=$?
  fi
  rm -f "$o"; return "$rc"
}

# alert "text" → local alert (dashboard + SSH login message); nothing leaves the server
alert() { mkdir -p "$MS_ETC"; printf '%s %s\n' "$(_ts)" "$*" >>"$MS_ALERTS"; log "ALERT $*"; }
alerts_count() { [[ -s "$MS_ALERTS" ]] && wc -l <"$MS_ALERTS" || echo 0; }

# =============================================================================
#  SESSION — survive SSH disconnects, one copy at a time, resume after interruption
# =============================================================================
MS_SCRIPT_PATH="$(readlink -f "${BASH_SOURCE[0]:-$0}" 2>/dev/null || echo "$0")"

# ensure_tmux → installs tmux quietly if missing (needed to survive disconnects)
ensure_tmux() {
  command -v tmux >/dev/null 2>&1 && return 0
  if apt_busy; then warn "Ubuntu's automatic updates are running: starting without tmux this time (disconnect protection returns on the next start)."; return 1; fi
  DEBIAN_FRONTEND=noninteractive apt-get install -y -q tmux >>"$MS_LOG" 2>&1 \
    || { apt-get -o DPkg::Lock::Timeout=900 update -q >>"$MS_LOG" 2>&1 && DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=900 install -y -q tmux >>"$MS_LOG" 2>&1; }
  command -v tmux >/dev/null 2>&1
}

# already_running_menu → shown when another copy is running
already_running_menu() {
  local what c; what="$(cat "$MS_ETC/running" 2>/dev/null)"
  title "master_script is already running"
  echo "  ${what:-another copy is running}"
  echo
  echo "    1) Open it (reattach to the same screen) $STAR"
  echo "    2) Watch its log live (Ctrl+C to stop)"
  echo "    0) Exit"
  choose c 2
  case "$c" in
    1) if tmux has-session -t "$MS_TMUX" 2>/dev/null; then exec tmux attach -t "$MS_TMUX"
       else warn "It isn't running inside tmux (started with MS_NO_TMUX=1); wait for it to finish."; fi ;;
    2) tail -n 20 -F "$MS_LOG" ;;
  esac
  exit 0
}

# enter_tmux "$@" → re-runs this script inside tmux session "master_script"
enter_tmux() {
  [[ -n "${TMUX:-}" || -n "${MS_NO_TMUX:-}" || -n "${MS_UNATTENDED:-}" ]] && return 0
  [[ -t 0 && -t 1 ]] || return 0
  ensure_tmux || { warn "tmux could not be installed — a lost SSH connection will stop the script."; return 0; }
  if tmux has-session -t "$MS_TMUX" 2>/dev/null; then already_running_menu; fi
  local args; args="$(printf '%q ' "$@")"
  exec tmux new-session -s "$MS_TMUX" "MS_IN_TMUX=1 bash $(printf '%q' "$MS_SCRIPT_PATH") $args; echo; echo 'master_script ended.'; sleep 1"
}

# take_lock → one copy at a time; the kernel releases the lock on exit/crash/reboot
take_lock() {
  exec 9>"$MS_LOCK" || return 0
  if ! flock -n 9; then already_running_menu; fi
  printf 'started %s · %s\n' "$(date '+%F %H:%M')" "${1:-menu}" >"$MS_ETC/running"
}
running_note() { printf 'started %s · %s\n' "$(date '+%F %H:%M')" "$1" >"$MS_ETC/running" 2>/dev/null || true; }

# repair_apt → finishes an interrupted dpkg run (only if no apt/dpkg is running)
repair_apt() {
  [[ -n "$(ls -A /var/lib/dpkg/updates 2>/dev/null)" ]] || return 0
  pgrep -x 'apt|apt-get|dpkg|unattended-upgr' >/dev/null 2>&1 && return 0
  warn "A previous package installation was interrupted — repairing it."
  run "Repairing package database" dpkg --configure -a || true
}

# resume_check → offers to resume or roll back an interrupted install
resume_check() {
  local inst comp n name c
  inst="$(state_get INSTALLING)"; [[ -z "$inst" ]] && return 0
  IFS=: read -r comp n name <<<"$inst"
  [[ " ${APPS[*]} " == *" $comp "* ]] || { state_del INSTALLING; return 0; }
  title "An install was interrupted"
  echo "  ${STAGE_TITLE[$comp]} install stopped at step ${n:-0} (${name:-start})."
  echo
  PICK_ZERO="Back (decide later)"
  pick c "" "What now?" "Resume / retry the install $STAR" "Roll back the partial install"
  case "$c" in
    1) run_stage "$comp"; pause ;;
    2) rollback_comp "$comp"; state_del INSTALLING; pause ;;
  esac
}

# =============================================================================
#  UFW helpers — every rule carries the comment "ms:<component>"
# =============================================================================
ufw_active() { ufw status 2>/dev/null | grep -q '^Status: active'; }

# ufw_open comp port proto [source]
# ---- per-port allow-lists: ACL_<port>_<proto>="ip ip/cidr …" (empty = everyone)
acl_key() { local p="${1//:/-}"; echo "ACL_${p}_$2"; }
acl_get() { state_get "$(acl_key "$1" "$2")"; }
acl_set() { local k; k="$(acl_key "$1" "$2")"; if [[ -n "$3" ]]; then state_set "$k" "$3"; else state_del "$k"; fi; }

# ufw_open comp port proto [source] → with no source, honours the port's allow-list
ufw_open() {
  local comp="$1" port="$2" proto="$3" src="${4:-any}" acl ip
  if [[ "$src" == any ]]; then
    acl="$(acl_get "$port" "$proto")"
    if [[ -n "$acl" ]]; then
      for ip in $acl; do ufw allow proto "$proto" from "$ip" to any port "$port" comment "ms:$comp" >>"$MS_LOG" 2>&1; done
      return 0
    fi
    ufw allow proto "$proto" to any port "$port" comment "ms:$comp" >>"$MS_LOG" 2>&1
  else
    ufw allow proto "$proto" from "$src" to any port "$port" comment "ms:$comp" >>"$MS_LOG" 2>&1
  fi
}
# Forward rule so a Docker-published port passes the DOCKER-USER filter (allow-list aware)
ufw_route_open() {
  local comp="$1" port="$2" proto="$3" acl ip
  acl="$(acl_get "$port" "$proto")"
  if [[ -n "$acl" ]]; then
    for ip in $acl; do ufw route allow proto "$proto" from "$ip" to any port "$port" comment "ms:$comp" >>"$MS_LOG" 2>&1; done
  else
    ufw route allow proto "$proto" from any to any port "$port" comment "ms:$comp" >>"$MS_LOG" 2>&1
  fi
}

# ufw_specs tag → the rules of one component, as "ufw show added" prints them
# (works whether UFW is active or not)
ufw_specs() {
  command -v ufw >/dev/null 2>&1 || return 0
  ufw show added 2>/dev/null | grep -E "^ufw .* comment 'ms:$1'\$"
}
# ufw_delete_spec "ufw allow 80/tcp comment 'ms:web'" → removes exactly that rule
ufw_delete_spec() {
  local spec="${1#ufw }"; spec="${spec% comment *}"
  local -a words; read -r -a words <<<"$spec"
  if [[ "${words[0]}" == route ]]; then ufw route delete "${words[@]:1}" >>"$MS_LOG" 2>&1
  else ufw delete "${words[@]}" >>"$MS_LOG" 2>&1; fi
}
# ufw_close comp → deletes every rule of that component (v4 + v6, in + route)
ufw_close() {
  local comp="$1" line count=0
  while IFS= read -r line; do
    [[ -z "$line" ]] && continue
    ufw_delete_spec "$line" && count=$((count+1))
  done < <(ufw_specs "$comp")
  (( count > 0 )) && ok "Removed $count firewall rule(s) tagged ms:$comp"
  return 0
}
ufw_has() { [[ -n "$(ufw_specs "$1")" ]]; }

# spec_port "ufw allow 10000/udp comment …" → "10000/udp" (empty if no single port)
spec_port() {
  local s="$1"
  if [[ "$s" =~ (allow|deny|limit)\ ([0-9:]+)/(tcp|udp)( |$) ]]; then echo "${BASH_REMATCH[2]}/${BASH_REMATCH[3]}"
  elif [[ "$s" =~ port\ ([0-9:]+)\ proto\ (tcp|udp) ]]; then echo "${BASH_REMATCH[1]}/${BASH_REMATCH[2]}"; fi
}
# rule_parse "ufw … comment 'ms:x'" → R_ACT allow|deny|limit · R_ROUTE 0|1 · R_SRC any|ip · R_PORT n|a:b|ALL · R_PROTO · R_OWNER
rule_parse() {
  local s="${1#ufw }" pp
  R_ROUTE=0; [[ "$s" == route\ * ]] && { R_ROUTE=1; s="${s#route }"; }
  R_ACT="${s%% *}"
  R_SRC=any; [[ "$s" =~ from\ ([^ ]+) ]] && R_SRC="${BASH_REMATCH[1]}"
  pp="$(spec_port "$1")"
  if [[ -n "$pp" ]]; then R_PORT="${pp%/*}"; R_PROTO="${pp#*/}"; else R_PORT=ALL; R_PROTO=any; fi
  R_OWNER="$(sed -nE "s/.*comment 'ms:([a-z]+)'.*/\1/p" <<<"$1")"; R_OWNER="${R_OWNER:-other}"
}
# port_rule_owner port proto → owner tag of the first allow rule for that port (else custom)
port_rule_owner() {
  local line
  while IFS= read -r line; do
    rule_parse "$line"
    [[ "$R_ACT" == allow && "$R_PORT" == "$1" && "$R_PROTO" == "$2" ]] && { echo "$R_OWNER"; return; }
  done < <(ufw show added 2>/dev/null | grep '^ufw ')
  echo custom
}
# fw_apply_port owner port proto → rewrites that port's allow rules from its allow-list
fw_apply_port() {
  local owner="$1" port="$2" proto="$3" line had_route=0 specs=()
  mapfile -t specs < <(ufw_specs "$owner")
  for line in "${specs[@]}"; do
    rule_parse "$line"
    [[ "$R_ACT" == allow && "$R_PORT" == "$port" && "$R_PROTO" == "$proto" ]] || continue
    (( R_ROUTE )) && had_route=1
    ufw_delete_spec "$line"
  done
  ufw_open "$owner" "$port" "$proto"
  (( had_route )) && ufw_route_open "$owner" "$port" "$proto"
  return 0
}
my_ip() { local ip="${SSH_CLIENT%% *}"; echo "${ip:-}"; }

# ufw_close_owned comp → removes the component's rules, but KEEPS a rule whose
# port another installed component still claims; prints what it did
ufw_close_owned() {
  local comp="$1" line pp kept=0 removed=0
  while IFS= read -r line; do
    [[ -z "$line" ]] && continue
    pp="$(spec_port "$line")"
    if [[ -n "$pp" ]] && port_used_by_other "$comp" "${pp%/*}" "${pp#*/}"; then
      info "Firewall: kept ${pp} — still used by $(grep -E "^PORT_[a-z]+=.*\b${pp%/*}/${pp#*/}\b" "$MS_STATE" | grep -v "^PORT_$comp=" | sed -E 's/^PORT_([a-z]+)=.*/\1/' | head -n1)"
      kept=$((kept+1)); continue
    fi
    ufw_delete_spec "$line" && removed=$((removed+1))
  done < <(ufw_specs "$comp")
  (( removed > 0 )) && ok "Firewall: removed $removed rule(s) of ms:$comp"
  return 0
}
# web_apps_installed → how many web components (Jitsi/ownCloud) are installed
web_apps_installed() { local n=0 a; for a in "${WEB_APPS[@]}"; do app_installed "$a" && n=$((n+1)); done; echo "$n"; }
# web_ports_release → closes 80/443 when no web component is left
web_ports_release() {
  (( $(web_apps_installed) > 0 )) && { info "Firewall: kept 80/443 — still used by another web component"; return 0; }
  ufw_close web >/dev/null; port_release web
  ok "Firewall: closed 80/443 (no web component left; Nginx stays installed and idle)"
}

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
ensure_fail2ban() {
  command -v fail2ban-client >/dev/null 2>&1 && return 0
  run "Installing fail2ban" apt_install fail2ban python3-systemd || return 1
  f2b_write_base; [[ -f /etc/nginx/sites-available/ms-00-default.conf ]] && f2b_write_web
  app_installed owncloud && f2b_write_owncloud
  systemctl enable fail2ban >>"$MS_LOG" 2>&1; systemctl restart fail2ban >>"$MS_LOG" 2>&1
}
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
  # privacy: keep ban history only 3 days
  printf '# managed by master_script\n[Definition]\ndbpurgeage = 3d\n' >/etc/fail2ban/fail2ban.d/ms-privacy.local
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
# ownCloud failed logins → ban (ownCloud logs the real client IP via trusted proxy)
f2b_write_owncloud() {
  local logf
  logf="$(docker volume inspect ms-owncloud_files -f '{{.Mountpoint}}' 2>/dev/null)/files/owncloud.log"
  # the jail needs the file to exist; create it as the ownCloud user if ownCloud hasn't logged yet
  [[ -f "$logf" ]] || compose owncloud exec -T -u www-data owncloud touch /mnt/data/files/owncloud.log >>"$MS_LOG" 2>&1 || true
  cat >/etc/fail2ban/filter.d/ms-owncloud.conf <<'EOF'
# managed by master_script
[Definition]
failregex = ^.*\"remoteAddr\":\"<HOST>\".*Login failed.*$
            ^.*Login failed.*\"remoteAddr\":\"<HOST>\".*$
datepattern = ,?\s*"time"\s*:\s*"%%Y-%%m-%%dT%%H:%%M:%%S(%%z)?"
EOF
  cat >"$F2B_DIR/ms-owncloud.conf" <<EOF
# managed by master_script — component: owncloud
[owncloud]
enabled  = true
backend  = auto
port     = http,https
filter   = ms-owncloud
logpath  = $logf
maxretry = 5
EOF
}

# nginx_conf_sets directive → 0 if Ubuntu's nginx.conf already sets it (uncommented)
nginx_conf_sets() { grep -qE "^[[:space:]]*$1[[:space:]]" /etc/nginx/nginx.conf 2>/dev/null; }
# nginx_fix_duplicates → removes directives from OUR files that Nginx reports as duplicate
nginx_fix_duplicates() {
  local i line file num dir
  for i in 1 2 3 4 5; do
    line="$(nginx -t 2>&1 | grep -E '"[a-z_]+" directive is duplicate in /etc/nginx/(conf\.d|snippets|sites-available|sites-enabled)/ms-[^:]+:[0-9]+' | head -n1)"
    [[ -z "$line" ]] && return 0
    dir="$(sed -nE 's/.*"([a-z_]+)" directive is duplicate.*/\1/p' <<<"$line")"
    file="$(sed -nE 's/.* in (\/etc\/nginx\/[^:]+):([0-9]+).*/\1/p' <<<"$line")"
    num="$(sed -nE 's/.* in \/etc\/nginx\/[^:]+:([0-9]+).*/\1/p' <<<"$line")"
    [[ -f "$file" && "$num" =~ ^[0-9]+$ ]] || return 0
    sed -i "${num}d" "$(readlink -f "$file")"
    info "Removed '$dir' from $(basename "$file") — Ubuntu's nginx.conf already sets it."
  done
}
# nginx_repair → fixes what commonly breaks "nginx -t" after reinstalls or failed installs
nginx_repair() {
  local f link cert comp
  mkdir -p /etc/nginx/snippets /etc/nginx/conf.d /etc/nginx/sites-available /etc/nginx/sites-enabled "$MS_ACME_ROOT/.well-known/acme-challenge"
  # the catch-all site (serves the Let's Encrypt check on port 80) must be on, Ubuntu's default off
  if [[ -f /etc/nginx/sites-available/ms-00-default.conf ]]; then
    ln -sf /etc/nginx/sites-available/ms-00-default.conf /etc/nginx/sites-enabled/ms-00-default.conf
    [[ -e /etc/nginx/sites-enabled/default ]] && { rm -f /etc/nginx/sites-enabled/default; info "Turned off Ubuntu's default Nginx site."; }
  fi
  # broken links left behind by removed sites or modules
  for link in /etc/nginx/sites-enabled/* /etc/nginx/modules-enabled/*; do
    [[ -L "$link" && ! -e "$link" ]] && { rm -f "$link"; warn "Removed a broken Nginx link: $(basename "$link")"; }
  done
  # the default self-signed certificate used by the catch-all site
  if [[ ! -s /etc/ssl/certs/ssl-cert-snakeoil.pem || ! -s /etc/ssl/private/ssl-cert-snakeoil.key ]]; then
    command -v make-ssl-cert >/dev/null 2>&1 || apt_install ssl-cert >>"$MS_LOG" 2>&1
    make-ssl-cert generate-default-snakeoil --force-overwrite >>"$MS_LOG" 2>&1 && info "Re-created the default self-signed certificate."
  fi
  nginx_fix_duplicates
  # sites whose certificate no longer exists (e.g. after a reset of Let's Encrypt)
  for f in /etc/nginx/sites-enabled/*; do
    [[ -e "$f" ]] || continue
    cert="$(sed -nE 's/^[[:space:]]*ssl_certificate[[:space:]]+([^;]+);.*/\1/p' "$f" | head -n1)"
    [[ -z "$cert" || -s "$cert" ]] && continue
    comp="$(basename "$f" .conf)"; comp="${comp#ms-}"
    rm -f "$f"
    warn "Turned off the Nginx site '$(basename "$f")': its certificate is missing ($cert)."
    [[ " ${APPS[*]} " == *" $comp "* ]] && echo "    Reinstall ${STAGE_TITLE[$comp]:-$comp} to get a new certificate and switch it back on."
  done
}
# nginx_reload → test, repair if needed, show the real error if it still fails
nginx_reload() {
  if ! nginx -t >>"$MS_LOG" 2>&1; then
    nginx_repair
    if ! nginx -t >>"$MS_LOG" 2>&1; then
      err "Nginx rejected its configuration — not reloaded. Nginx says:"
      nginx -t 2>&1 | grep -E 'emerg|error|failed' | head -n 5 | sed 's/^/    /'
      return 1
    fi
  fi
  systemctl reload nginx >>"$MS_LOG" 2>&1 || systemctl restart nginx >>"$MS_LOG" 2>&1
  sleep 1   # let the new workers take over before anything is checked
}
# acme_selftest domain → 0 when port 80 on this server serves the challenge folder for that name
acme_selftest() {
  local d="$1" tok got
  mkdir -p "$MS_ACME_ROOT/.well-known/acme-challenge"
  tok="ms-selftest-$(gen_pass 12)"; echo "$tok" >"$MS_ACME_ROOT/.well-known/acme-challenge/$tok"
  got="$(curl -s --noproxy '*' --max-time 10 -H "Host: $d" "http://127.0.0.1/.well-known/acme-challenge/$tok" 2>/dev/null)"
  rm -f "$MS_ACME_ROOT/.well-known/acme-challenge/$tok"
  [[ "$got" == "$tok" ]]
}

# ensure_cert domain → issues/keeps a Let's Encrypt cert (webroot)
ensure_cert() {   # ensure_cert domain [skip_dns(0|1)]
  local d="$1" skipdns="${2:-0}" email ip a c
  email="$(state_get LE_EMAIL)"
  if [[ -z "$email" ]]; then
    info "Let's Encrypt asks for an e-mail address (asked once; any address works)."
    while true; do
      ask email LE_EMAIL "E-mail for Let's Encrypt" "test@test.com" || return 1
      valid_email "$email" && break; warn "Invalid e-mail."
    done
    state_set LE_EMAIL "$email"
  fi
  if [[ -f "/etc/letsencrypt/live/$d/fullchain.pem" ]]; then ok "Certificate for $d already present ($(cert_days_left "$d") days left)"; return 0; fi
  ip="$(public_ip)"
  while [[ "$skipdns" != 1 ]]; do
    a="$(resolve_a "$d")"
    [[ "$a" == "$ip" ]] && { ok "DNS: $d → $a"; break; }
    err "DNS for $d points to '${a:-nothing}', but this server is $ip."
    echo "    Create an A record:  $d  →  $ip   (changes can take a few minutes)"
    [[ -n "${MS_UNATTENDED:-}" ]] && return 1
    PICK_ZERO="Back"
    pick c "" "What now?" "Check again $STAR" "Continue anyway (server behind NAT / DNS proxy)"
    case "$c" in 1) sleep 2; continue ;; 2) break ;; *) return 1 ;; esac
  done
  if ! acme_selftest "$d"; then
    info "Port 80 does not serve the certificate check yet — repairing the web proxy…"
    nginx_reload >/dev/null 2>&1 || nginx_reload
    if ! acme_selftest "$d"; then
      err "This server's port 80 does not serve the Let's Encrypt check folder for $d."
      echo "    Not asking Let's Encrypt (it allows only 5 failed tries per hour)."
      echo "    Nginx test:"; nginx -t 2>&1 | tail -n 3 | sed 's/^/      /'
      return 1
    fi
  fi
  ok "Port 80 serves the certificate check for $d"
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
    access_log off;   # privacy: no visitor log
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
ask_domain() {   # ask_domain VAR comp KEY "label" default → returns 1 on back
  local __v="$1" __comp="$2" __key="$3" __label="$4" __def="$5" __d __other
  while true; do
    ask __d "$__key" "$__label domain (FQDN, e.g. ${__def:-sub.example.com})" "$__def" || return 1
    valid_domain "$__d" || { warn "That doesn't look like a domain name."; [[ -n "${MS_UNATTENDED:-}" ]] && return 1; continue; }
    __other="$(grep -E "^DOMAIN_[a-z]+=$__d\$" "$MS_STATE" | grep -v "^DOMAIN_$__comp=" | head -n1 | sed -E 's/^DOMAIN_([a-z]+)=.*/\1/')"
    [[ -n "$__other" ]] && { warn "$__d is already used by $__other. Each service needs its own subdomain."; [[ -n "${MS_UNATTENDED:-}" ]] && return 1; continue; }
    break
  done
  printf -v "$__v" '%s' "$__d"
}
suggest_domain() {  # suggest_domain prefix → prefix.<domain used by another component>
  local base d c; base="$(state_get BASE_DOMAIN)"
  if [[ -z "$base" ]]; then for c in jitsi owncloud wireguard; do d="$(state_get "DOMAIN_$c")"; [[ -n "$d" ]] && { base="${d#*.}"; break; }; done; fi
  [[ -n "$base" ]] && echo "$1.$base"
}

# =============================================================================
#  PRIVACY — short log retention (3 days), no visitor access logs
# =============================================================================
privacy_apply() {
  cat >/etc/logrotate.d/ms-privacy <<EOF
# managed by master_script — keep logs 3 days
$MS_LOG {
    daily
    rotate 3
    missingok
    notifempty
    compress
    create 0600 root root
}
EOF
  # Nginx logs are rotated by Ubuntu's own file: make it daily, keep 3
  if [[ -f /etc/logrotate.d/nginx ]]; then
    backup_file /etc/logrotate.d/nginx
    sed -i -E 's/^([[:space:]]*)(weekly|monthly)$/\1daily/; s/^([[:space:]]*)rotate [0-9]+/\1rotate 3/' /etc/logrotate.d/nginx
  fi
  mkdir -p /etc/systemd/journald.conf.d
  printf '# managed by master_script — privacy\n[Journal]\nMaxRetentionSec=3day\n' >/etc/systemd/journald.conf.d/ms-privacy.conf
  systemctl restart systemd-journald >>"$MS_LOG" 2>&1 || true
}
# =============================================================================
#  SHARED PARTS — installed automatically by whichever component needs them
# =============================================================================
PREFLIGHT_DONE=0
# preflight → quick checks before any install (once per run); installs basic tools
preflight() {
  (( PREFLIGHT_DONE )) && return 0
  local v mem disk ip a
  v="$(os_version)"
  if [[ "$(os_id)" != ubuntu ]]; then err "Not Ubuntu ($(os_id)). Supported: Ubuntu Server 24.04 / 26.04."; return 1; fi
  if [[ "$v" != 24.04 && "$v" != 26.04 ]]; then
    warn "Ubuntu $v is not a tested target (24.04 / 26.04)."; yn OS_ANYWAY "Continue anyway?" no || return 1
  fi
  disk=$(df -BG --output=avail / | tail -n1 | tr -dc '0-9')
  (( disk < 10 )) && { err "Only ${disk} GB free on / (10 GB minimum)."; return 1; }
  mem=$(( $(awk '/MemTotal/{print $2}' /proc/meminfo) / 1024 ))
  (( mem < 3800 )) && warn "RAM ${mem} MB: Jitsi + ownCloud together need 4 GB+ (8 GB recommended)."

  apt_ready
  run "Refreshing package lists" apt_update || { err "Could not refresh the package lists (see the error above)."; return 1; }
  run "Installing basic tools" apt_install curl ca-certificates dnsutils iproute2 openssl jq git gnupg tar ufw tmux age qrencode \
    || { err "Could not install basic tools (see the error above). Choose Retry once it is fixed."; return 1; }

  if [[ -z "$(state_get PUBLIC_IP)" ]]; then
    ip="$(local_ipv4)"
    if is_private_ipv4 "$ip"; then
      warn "This server's own address is private ($ip): it is behind NAT."
      echo "    Type the PUBLIC IPv4 that clients reach (from your provider's panel)."
      ip=""
    else
      info "This server's IPv4 (read locally, no outside service asked): ${C_W}$ip${C_0}"
    fi
    while true; do
      ask a PUBLIC_IP "Public IPv4 of this server" "$ip" || return 1
      valid_ipv4 "$a" && break; warn "Enter an IPv4 address like 203.0.113.10."
      [[ -n "${MS_UNATTENDED:-}" ]] && return 1
    done
    state_set PUBLIC_IP "$a"
  fi
  [[ "$(timedatectl show -p NTPSynchronized --value 2>/dev/null)" == yes ]] || timedatectl set-ntp true >>"$MS_LOG" 2>&1 || true
  PREFLIGHT_DONE=1
}

# ensure_docker → installs Docker Engine + Compose if missing (no questions)
ensure_docker() {
  if docker_ok && docker compose version >/dev/null 2>&1; then gate_ok base || date '+%F %T' >"$MS_GATES/base"; return 0; fi
  info "Installing Docker (needed by this component)…"
  if ! command -v docker >/dev/null 2>&1; then
    local cn repo_cn; cn="$(os_codename)"; repo_cn="$cn"
    if ! curl -fsI --max-time 10 "https://download.docker.com/linux/ubuntu/dists/$cn/Release" >/dev/null 2>&1; then
      warn "Docker has no repository for '$cn' yet; using the 24.04 (noble) repository."; repo_cn="noble"
    fi
    install -m 0755 -d /etc/apt/keyrings
    run "Adding Docker's signing key" curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc || return 1
    chmod a+r /etc/apt/keyrings/docker.asc
    cat >/etc/apt/sources.list.d/docker.sources <<EOF
Types: deb
URIs: https://download.docker.com/linux/ubuntu
Suites: $repo_cn
Components: stable
Architectures: $(dpkg --print-architecture)
Signed-By: /etc/apt/keyrings/docker.asc
EOF
    run "Refreshing package lists" apt_update || return 1
    run "Installing Docker Engine + Compose plugin" apt_install docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin || return 1
  fi
  if [[ ! -f /etc/docker/daemon.json ]]; then
    mkdir -p /etc/docker
    printf '{\n  "log-driver": "json-file",\n  "log-opts": { "max-size": "10m", "max-file": "3" }\n}\n' >/etc/docker/daemon.json
  fi
  systemctl enable docker >>"$MS_LOG" 2>&1; systemctl restart docker >>"$MS_LOG" 2>&1 || true
  if run "Checking Docker can run containers" docker run --rm hello-world; then
    docker image rm hello-world >/dev/null 2>&1 || true
    date '+%F %T' >"$MS_GATES/base"; ok "Docker is ready."
  else
    err "Docker is installed but cannot run containers."; return 1
  fi
}

# =============================================================================
#  SECURITY — UFW, fail2ban, SSH, updates (offered on first run, optional)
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
# delete the rules of one tag that open port/proto (any source)
ufw_close_port() {
  local tag="$1" port="$2" proto="$3" line
  while IFS= read -r line; do
    [[ "$line" =~ (allow ${port}/${proto}( |$)|port ${port} proto ${proto}( |$)) ]] && ufw_delete_spec "$line"
  done < <(ufw_specs "$tag")
  return 0
}

harden_ssh() {
  title "SSH hardening"
  local cur new keys ip
  cur="$(ssh_port)"; info "SSH currently listens on port ${C_W}$cur${C_0}"
  port_claim ssh "$cur/tcp"
  ask_port new ssh SSH_PORT "SSH" "$cur" tcp || return 1
  state_set SSH_PORT "$new"
  if [[ "$new" != "$cur" ]]; then
    [[ -n "$(acl_get "$cur" tcp)" ]] && acl_set "$new" tcp "$(acl_get "$cur" tcp)"   # keep who may reach SSH
    ufw_open ssh "$new" tcp; ok "Firewall: allowed $new/tcp for SSH (old port $cur stays open until you confirm)."
  fi

  keys="$(ssh_key_count)"
  if (( keys == 0 )); then
    warn "No SSH public keys found in authorized_keys — password login stays ON to avoid locking you out."
    state_set SSH_PASSWORD_AUTH yes
  else
    ok "$keys SSH public key(s) found."
    if yn SSH_KEY_ONLY "Turn OFF password login (key-only)?" yes "keys can't be guessed"; then
      echo "    ${C_Y}Open a NEW terminal now and log in with your key (keep this one open).${C_0}"
      if yn SSH_KEY_TESTED "Did the key login work in the new window?" no; then state_set SSH_PASSWORD_AUTH no
      else warn "Keeping password login ON."; state_set SSH_PASSWORD_AUTH yes; fi
    else state_set SSH_PASSWORD_AUTH yes; fi
  fi

  if ! ssh_apply; then err "SSH change failed; previous settings kept."; return 1; fi
  ok "SSH hardened (root key-only, MaxAuthTries 3, no X11, password login: $(state_get SSH_PASSWORD_AUTH))"

  if [[ "$new" != "$cur" ]]; then
    echo "    ${C_Y}Test now in a NEW terminal:  ssh -p $new <user>@$(public_ip)${C_0}"
    if yn SSH_PORT_TESTED "Did logging in on port $new work?" no; then
      ufw_close_port ssh "$cur" tcp; acl_set "$cur" tcp ""; port_claim ssh "$new/tcp"; ok "Closed old SSH port $cur."
    else
      port_claim ssh "$cur/tcp $new/tcp"
      warn "Old port $cur stays open. Remove it later in Firewall menu once port $new works."
    fi
  fi
  command -v fail2ban-client >/dev/null && { f2b_write_base; f2b_reload; }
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
  t=""
  if yn AUTO_REBOOT "Reboot automatically when an update needs it?" no "you choose when to reboot"; then
    ask t AUTO_REBOOT_TIME "Reboot time (HH:MM)" "04:00" || t=""
  fi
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
  title "Secure this server"
  local sp ip
  preflight || { gate_fail harden "Basic checks failed."; return 1; }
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

  if yn DOCKER_FIX "Apply the Docker/UFW leak fix?" yes "containers can't bypass the firewall"; then
    docker_ufw_fix_apply && ok "Docker/UFW leak fix active."; state_set DOCKER_UFW_FIX 1
    fw_reapply >/dev/null   # components installed before: give their container ports route rules
  else state_set DOCKER_UFW_FIX 0; warn "Docker-published ports will bypass UFW."; fi

  # fail2ban
  ip="${SSH_CLIENT%% *}"
  if [[ -n "$ip" ]] && yn F2B_WHITELIST_ME "Whitelist your current IP $ip in fail2ban?" yes "you can't ban yourself"; then state_set F2B_IGNORE "$ip"; fi
  f2b_write_base
  [[ -f /etc/nginx/sites-available/ms-00-default.conf ]] && f2b_write_web
  app_installed owncloud && f2b_write_owncloud
  systemctl enable fail2ban >>"$MS_LOG" 2>&1
  run "Starting fail2ban" systemctl restart fail2ban || { gate_fail harden "fail2ban did not start (fail2ban-client -t)."; return 1; }

  # SSH + updates
  if yn SSH_HARDEN "Harden SSH (port, key-only login, limits)?" yes; then harden_ssh || true; fi
  if yn AUTO_UPDATES "Enable automatic security updates?" yes; then harden_unattended || true; fi

  privacy_apply
  if health_check harden; then gate_pass harden; else gate_fail harden "$HC_FAIL"; return 1; fi
}

VERIFY_MSG=""
verify_harden() {
  local sp; sp="$(ssh_port)"
  ufw_active || { VERIFY_MSG="firewall is OFF"; return 1; }
  ufw status | grep -qE "^$sp/tcp .*ALLOW" || { VERIFY_MSG="No firewall rule allows SSH port $sp."; return 1; }
  systemctl is-active --quiet fail2ban || { VERIFY_MSG="fail2ban is not running."; return 1; }
  f2b_jails | grep -qx sshd || { VERIFY_MSG="fail2ban sshd jail is not active."; return 1; }
  port_busy "$sp" tcp || { VERIFY_MSG="SSH is not listening on $sp."; return 1; }
  VERIFY_MSG="ufw on · fail2ban $(f2b_jails | wc -l) jails · ssh :$sp"
}

# =============================================================================
#  WEB PROXY — Nginx + certbot (shared, installed on demand)
# =============================================================================
nginx_supports_http2_directive() {
  local v; v="$(nginx -v 2>&1 | sed -nE 's#.*nginx/([0-9.]+).*#\1#p')"
  [[ -n "$v" ]] && [[ "$(printf '%s\n1.25.1\n' "$v" | sort -V | head -n1)" == "1.25.1" ]]
}
proxy_present() { [[ -f /etc/nginx/sites-available/ms-00-default.conf ]] && command -v nginx >/dev/null 2>&1; }
ensure_proxy() {   # installs Nginx + certbot if missing (no questions)
  if proxy_present && systemctl is-active --quiet nginx; then
    nginx_reload || return 1                                          # repair and load OUR configuration
    ufw_has web || { ufw_open web 80 tcp; ufw_open web 443 tcp; }   # re-open if closed after the last web app left
    port_claim web "80/tcp 443/tcp"; return 0
  fi
  info "Installing the web proxy (Nginx + certbot, needed by this component)…"
  local a
  for a in 80 443; do
    if port_busy "$a" tcp && ! ss -ltnpH "sport = :$a" 2>/dev/null | grep -q nginx; then
      err "Port $a/tcp is used by another program:"; ss -ltnp "sport = :$a" | sed 's/^/    /'; return 1
    fi
  done
  run "Installing Nginx, certbot and ssl-cert" apt_install nginx certbot ssl-cert || return 1
  mkdir -p "$MS_ACME_ROOT/.well-known/acme-challenge"
  if [[ -e /etc/nginx/sites-enabled/default ]]; then backup_file /etc/nginx/sites-available/default; rm -f /etc/nginx/sites-enabled/default; fi

  # Only add what Ubuntu's nginx.conf doesn't already set (26.04 sets server_tokens itself)
  {
    echo "# managed by master_script (TLS settings live in snippets/ms-ssl.conf, per server)"
    nginx_conf_sets server_tokens || echo "server_tokens off;"
    echo "map \$http_upgrade \$ms_connection_upgrade { default upgrade; '' close; }"
  } >/etc/nginx/conf.d/ms-base.conf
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
  nginx_reload || return 1
  systemctl enable --now nginx >>"$MS_LOG" 2>&1; systemctl reload nginx >>"$MS_LOG" 2>&1
  systemctl enable --now certbot.timer >>"$MS_LOG" 2>&1 || true

  ufw_has web || { ufw_open web 80 tcp; ufw_open web 443 tcp; }
  port_claim web "80/tcp 443/tcp"; privacy_apply
  ok "Firewall: 80/tcp and 443/tcp allowed (tag ms:web)"
  if command -v fail2ban-client >/dev/null 2>&1; then f2b_write_web; f2b_reload || warn "fail2ban reload failed (fail2ban-client -t)"; fi

  if verify_proxy; then date '+%F %T' >"$MS_GATES/proxy"; ok "Web proxy is ready."; else err "$VERIFY_MSG"; return 1; fi
}
verify_proxy() {
  systemctl is-active --quiet nginx || { VERIFY_MSG="nginx is not running."; return 1; }
  nginx -t >/dev/null 2>&1 || { VERIFY_MSG="nginx -t reports an error."; return 1; }
  { port_busy 80 tcp && port_busy 443 tcp; } || { VERIFY_MSG="nginx is not listening on 80/443."; return 1; }
  ufw_has web || { VERIFY_MSG="firewall rules for 80/443 are missing (Security → Firewall → Re-apply)."; return 1; }
  VERIFY_MSG="nginx $(nginx -v 2>&1 | sed -nE 's#.*nginx/([0-9.]+).*#\1#p') · 80/443 open"
}

# =============================================================================
#  COMPONENT HELPERS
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

app_installed() {
  case "$1" in
    openvpn)   [[ -f /etc/openvpn/server/server.conf ]] || gate_ok openvpn ;;
    wireguard) [[ -f /etc/wireguard/params ]] || gate_ok wireguard ;;
    *)         gate_ok "$1" || [[ -f "$MS_OPT/$1/docker-compose.yml" ]] ;;
  esac
}
legacy_wg_easy() { [[ -f "$MS_OPT/wireguard/docker-compose.yml" ]]; }

# newest upstream tag (used only by the Upgrade check, never by install)
latest_gh_tag() {
  git ls-remote --tags --refs "https://github.com/$1.git" 2>/dev/null | awk -F/ '{print $NF}' | grep -E "$2" | sort -V | tail -n1
}
latest_oc_tag() {
  local tok
  tok="$(curl -fsSL --max-time 15 "https://auth.docker.io/token?service=registry.docker.io&scope=repository:owncloud/server:pull" 2>/dev/null | jq -r .token 2>/dev/null)"
  [[ -n "$tok" ]] && curl -fsSL --max-time 20 -H "Authorization: Bearer $tok" "https://registry-1.docker.io/v2/owncloud/server/tags/list?n=5000" 2>/dev/null \
      | jq -r '.tags[]' 2>/dev/null | grep -E '^10\.[0-9]+\.[0-9]+$' | sort -V | tail -n1
}

# prereqs_web → step "Prerequisites" of a web component (automatic, no questions)
prereqs_web() {
  preflight     || return 1
  ensure_docker || { err "Docker could not be installed."; return 1; }
  ensure_proxy  || { err "The web proxy could not be installed."; return 1; }
}
show_fw_added() { local out; out="$(ufw_specs "$1")"; [[ -n "$out" ]] && { echo "  Firewall rules added:"; printf '%s\n' "$out" | sed "s/^ufw /    /; s/ comment 'ms:.*'//"; }; return 0; }

# =============================================================================
#  QUESTIONS FIRST — every install asks everything, shows a summary, then installs
#  Each q_* function:  q_x label → its label · q_x show → its answer · q_x → asks it
# =============================================================================
Q_IP=""; Q_EMAIL=""; Q_DOMAIN=""; Q_DNS=""; Q_DNS_FORCE=0
Q_PORT=""; Q_PROTO=""; Q_USER=""; Q_PASS=""; Q_PASS_SHOW=""; Q_OPT=""; Q_UPLOAD=""; Q_VDNS=""; Q_ENDPOINT=""; Q_CLIENT=""; Q_CPW=0; Q_LOBBY=1

q_public_ip() {
  case "${1:-}" in label) echo "Server public IPv4" ;; show) echo "$Q_IP" ;;
  *) local ip a; ip="${Q_IP:-$(state_get PUBLIC_IP)}"
     if [[ -z "$ip" ]]; then
       ip="$(local_ipv4)"
       if is_private_ipv4 "$ip"; then warn "This server's own address is private ($ip): it is behind NAT."; echo "    Type the PUBLIC IPv4 that clients reach (from your provider's panel)."; ip=""
       else info "This server's IPv4 (read locally, no outside service asked): ${C_W}$ip${C_0}"; fi
     fi
     while true; do
       ask a PUBLIC_IP "Public IPv4 of this server" "$ip" || return 1
       valid_ipv4 "$a" && break; warn "Enter an IPv4 address like 203.0.113.10."; [[ -n "${MS_UNATTENDED:-}" ]] && return 1
     done
     Q_IP="$a" ;;
  esac
}
q_email() {
  case "${1:-}" in label) echo "E-mail for Let's Encrypt" ;; show) echo "$Q_EMAIL" ;;
  *) local e
     while true; do ask e LE_EMAIL "E-mail for Let's Encrypt (any address works)" "${Q_EMAIL:-test@test.com}" || return 1
       valid_email "$e" && break; warn "Invalid e-mail."; [[ -n "${MS_UNATTENDED:-}" ]] && return 1; done
     Q_EMAIL="$e" ;;
  esac
}
# dns_check domain → loop until DNS points here, or the user continues anyway / goes back
dns_check() {
  local d="$1" a c ip="${Q_IP:-$(state_get PUBLIC_IP)}"
  Q_DNS_FORCE=0
  while true; do
    a="$(resolve_a "$d")"
    if [[ "$a" == "$ip" ]]; then ok "DNS: $d → $a"; Q_DNS="✔ points to $a"; return 0; fi
    err "DNS for $d points to '${a:-nothing}', but this server is $ip."
    echo "    Create an A record:  $d  →  $ip   (changes can take a few minutes)"
    [[ -n "${MS_UNATTENDED:-}" ]] && { Q_DNS="✖ not pointing here"; return 1; }
    PICK_ZERO="Back"
    pick c "" "What now?" "Check again $STAR" "Continue anyway (server behind NAT / DNS proxy)"
    case "$c" in 1) sleep 2 ;; 2) Q_DNS="⚠ not pointing here yet — continuing anyway"; Q_DNS_FORCE=1; return 0 ;; *) return 1 ;; esac
  done
}
q_domain_for() {   # q_domain_for comp KEY prefix label
  local comp="$1" key="$2" prefix="$3" label="$4" d
  d="${Q_DOMAIN:-$(state_get "DOMAIN_$comp")}"; [[ -z "$d" ]] && d="$(suggest_domain "$prefix")"
  echo "    $label needs its own subdomain with a DNS A record pointing to ${Q_IP:-$(state_get PUBLIC_IP)}."
  ask_domain d "$comp" "$key" "$label" "$d" || return 1
  Q_DOMAIN="$d"; dns_check "$d"
}
q_secret() {   # q_secret KEY "label" → Q_PASS
  local p
  ask_secret p "$1" "$2"
  Q_PASS="$p"; Q_PASS_SHOW="•••••••• (set)"
}

# summary_confirm comp "will install text" q_func… → 0 = start, 1 = back
# automatic answers: shown in the summary, never asked, not offered under "Change an answer"
AUTO_QS=" q_j_port q_j_lobby "
summary_confirm() {
  local comp="$1" extra="$2"; shift 2
  local qs=("$@") q c i n ed=()
  while true; do
    title "Summary — ${STAGE_TITLE[$comp]}"
    for q in "${qs[@]}"; do printf '    %-28s %s\n' "$("$q" label)" "$("$q" show)"; done
    printf '    %-28s %s\n' "Will install" "$extra"
    echo
    if [[ -n "${MS_UNATTENDED:-}" ]]; then info "Answers file: starting the install."; return 0; fi
    echo "    1) Start the install $STAR"
    echo "    2) Change an answer"
    echo "    0) Back (nothing was installed or changed)"
    choose c 2
    case "$c" in
      1) return 0 ;;
      2) ed=(); for q in "${qs[@]}"; do [[ "$AUTO_QS" == *" $q "* ]] || ed+=("$q"); done
         n=1; for q in "${ed[@]}"; do printf '    %d) %s\n' "$n" "$("$q" label)"; n=$((n+1)); done; echo "    0) Back to the summary"
         choose i "${#ed[@]}" "Change which"; (( i > 0 )) && { "${ed[$((i-1))]}" || true; } ;;
      *) return 1 ;;
    esac
  done
}
# ask_all q_func… → asks every question in order; 1 if the user went back
ask_all() { local q; for q in "$@"; do "$q" || return 1; done; }
commit_answers() {
  [[ -n "$Q_IP" ]] && state_set PUBLIC_IP "$Q_IP"
  [[ -n "$Q_EMAIL" ]] && state_set LE_EMAIL "$Q_EMAIL"
  return 0
}
questions_reset() { Q_IP=""; Q_EMAIL=""; Q_DOMAIN=""; Q_DNS=""; Q_DNS_FORCE=0; Q_PORT=""; Q_PROTO=""; Q_USER=""; Q_PASS=""; Q_PASS_SHOW=""; Q_OPT=""; Q_UPLOAD=""; Q_VDNS=""; Q_ENDPOINT=""; Q_CLIENT=""; Q_CPW=0; Q_LOBBY=1; }
# shared_questions web|vpn → the shared questions this install still needs
shared_questions() {
  local out=()
  [[ -z "$(state_get PUBLIC_IP)" ]] && out+=(q_public_ip)
  [[ "$1" == web && -z "$(state_get LE_EMAIL)" ]] && out+=(q_email)
  echo "${out[*]}"
}
yesno_show() { [[ "$1" == 1 ]] && echo yes || echo no; }

# ---- per-component questions ------------------------------------------------
q_j_domain() { case "${1:-}" in label) echo "Domain" ;; show) echo "$Q_DOMAIN  ($Q_DNS)" ;; *) q_domain_for jitsi JITSI_DOMAIN meet "Jitsi" ;; esac; }
# media port: never asked — 10000/udp, or the next free port (answers file JITSI_PORT still wins)
jitsi_auto_port() {
  local p o
  if p="$(answer JITSI_PORT)" && valid_port "$p"; then echo "$p"; return; fi
  p="$(state_get JITSI_JVB_PORT)"; p="${p:-10000}"
  while (( p < 10100 )); do
    o="$(port_owner "$p" udp)"
    if [[ "$o" == jitsi ]] || { [[ -z "$o" ]] && ! port_busy "$p" udp; }; then echo "$p"; return; fi
    p=$((p+1))
  done
  echo 10000
}
q_j_port()   { case "${1:-}" in label) echo "Media port" ;; show) if [[ "$Q_PORT" == 10000 ]]; then echo "10000/udp (automatic)"; else echo "$Q_PORT/udp (automatic: 10000 is busy)"; fi ;; *) Q_PORT="$(jitsi_auto_port)" ;; esac; }
q_j_lobby()  { case "${1:-}" in label) echo "Guests wait in the lobby" ;; show) if [[ "$Q_OPT" != 1 ]]; then echo "— (no guests)"; elif [[ "$Q_LOBBY" == 1 ]]; then echo "yes — a host admits each guest"; else echo "no"; fi ;;
               *) local a; Q_LOBBY=1; if a="$(answer JITSI_LOBBY)"; then [[ "$a" =~ ^(0|no|n|false)$ ]] && Q_LOBBY=0; fi; return 0 ;; esac; }
q_j_user()   { case "${1:-}" in label) echo "Host user (starts meetings)" ;; show) echo "$Q_USER" ;; *) local u; while true; do ask u JITSI_ADMIN "Host username (hosts start meetings)" "${Q_USER:-admin}" || return 1; valid_user "$u" && break; warn "Letters, digits, . _ - only."; [[ -n "${MS_UNATTENDED:-}" ]] && return 1; done; Q_USER="$u" ;; esac; }
q_j_pass()   { case "${1:-}" in label) echo "Host password" ;; show) echo "$Q_PASS_SHOW" ;; *) q_secret JITSI_PASSWORD "Password for ${Q_USER:-the host}" ;; esac; }
q_j_guests() { case "${1:-}" in label) echo "Guests join with the link" ;; show) yesno_show "$Q_OPT" ;; *) Q_OPT=0; yn JITSI_GUESTS "Allow guests to join with the meeting link (no account)?" yes "hosts still need to log in" && Q_OPT=1; return 0 ;; esac; }

q_o_domain() { case "${1:-}" in label) echo "Domain" ;; show) echo "$Q_DOMAIN  ($Q_DNS)" ;; *) q_domain_for owncloud OWNCLOUD_DOMAIN cloud "ownCloud" ;; esac; }
q_o_user()   { case "${1:-}" in label) echo "Admin user" ;; show) echo "$Q_USER" ;; *) local u; while true; do ask u OWNCLOUD_ADMIN "Admin username" "${Q_USER:-admin}" || return 1; valid_user "$u" && break; warn "Letters, digits, . _ - only."; [[ -n "${MS_UNATTENDED:-}" ]] && return 1; done; Q_USER="$u" ;; esac; }
q_o_pass()   { case "${1:-}" in label) echo "Admin password" ;; show) echo "$Q_PASS_SHOW" ;; *) q_secret OWNCLOUD_PASSWORD "Password for ${Q_USER:-the admin}" ;; esac; }
q_o_upload() { case "${1:-}" in label) echo "Maximum upload size" ;; show) echo "$Q_UPLOAD" ;; *) local b; b="${Q_UPLOAD:-$(state_get OC_MAX_UPLOAD)}"; ask b OWNCLOUD_MAX_UPLOAD "Maximum upload size (e.g. 512M, 10G)" "${b:-10G}" || return 1; [[ "$b" =~ ^[0-9]+[KkMmGg]$ ]] || b=10G; Q_UPLOAD="$b" ;; esac; }
q_o_totp()   { case "${1:-}" in label) echo "Two-factor login (TOTP)" ;; show) yesno_show "$Q_OPT" ;; *) Q_OPT=0; yn OWNCLOUD_TOTP "Install two-factor login (TOTP)?" yes "adds a second login step" && Q_OPT=1; return 0 ;; esac; }

q_v_proto()  { case "${1:-}" in label) echo "Protocol" ;; show) echo "${Q_PROTO^^}" ;; *) local c; PICK_ZERO="Default (UDP)"; pick c OPENVPN_PROTOCOL "Protocol:" "UDP $STAR — faster" "TCP — for networks that block UDP"; [[ "$c" == 2 || "$c" == tcp ]] && Q_PROTO=tcp || Q_PROTO=udp ;; esac; }
q_v_port()   { case "${1:-}" in label) echo "Port" ;; show) echo "$Q_PORT/$Q_PROTO" ;; *) local p; ask_port p openvpn OPENVPN_PORT "OpenVPN" "${Q_PORT:-1194}" "${Q_PROTO:-udp}" || return 1; Q_PORT="$p" ;; esac; }
q_w_port()   { case "${1:-}" in label) echo "Port" ;; show) echo "$Q_PORT/udp" ;; *) local p; ask_port p wireguard WIREGUARD_PORT "WireGuard" "${Q_PORT:-51820}" udp || return 1; Q_PORT="$p" ;; esac; }
q_vdns_o()   { case "${1:-}" in label) echo "DNS for VPN clients" ;; show) echo "$Q_VDNS" ;; *) vpn_dns_pick Q_VDNS OPENVPN_DNS ;; esac; }
q_vdns_w()   { case "${1:-}" in label) echo "DNS for VPN clients" ;; show) echo "$Q_VDNS" ;; *) vpn_dns_pick Q_VDNS WIREGUARD_DNS ;; esac; }
q_endpoint_for() { local e; e="${Q_ENDPOINT:-${Q_IP:-$(state_get PUBLIC_IP)}}"; ask e "$1" "Address clients connect to (IP or hostname)" "$e" || return 1; Q_ENDPOINT="$e"; }
q_v_endp()   { case "${1:-}" in label) echo "Clients connect to" ;; show) echo "$Q_ENDPOINT" ;; *) q_endpoint_for OPENVPN_ENDPOINT ;; esac; }
q_w_endp()   { case "${1:-}" in label) echo "Clients connect to" ;; show) echo "$Q_ENDPOINT" ;; *) q_endpoint_for WIREGUARD_ENDPOINT ;; esac; }
q_client_for() { local c; while true; do ask c "$1" "First client name" "${Q_CLIENT:-client1}" || return 1; valid_user "$c" && break; warn "Letters, digits, . _ - only."; [[ -n "${MS_UNATTENDED:-}" ]] && return 1; done; Q_CLIENT="$c"; }
q_v_client() { case "${1:-}" in label) echo "First client" ;; show) echo "$Q_CLIENT" ;; *) q_client_for OPENVPN_CLIENT ;; esac; }
q_w_client() { case "${1:-}" in label) echo "First client" ;; show) echo "$Q_CLIENT" ;; *) q_client_for WIREGUARD_CLIENT ;; esac; }
q_v_cpw()    { case "${1:-}" in label) echo "Client profile password" ;; show) yesno_show "$Q_CPW" ;; *) Q_CPW=0; yn OPENVPN_CLIENT_PASSWORD "Protect the first client's profile with a password?" no "simpler on phones" && Q_CPW=1; return 0 ;; esac; }

# =============================================================================
#  JITSI MEET (docker-jitsi-meet, pinned release)
# =============================================================================
JITSI_XMPP_DOMAIN="meet.jitsi"
# Jitsi stable-11509 and newer: containers run as uid 1000 with a read-only root; data lives in
# cfg/storage/*, the generated prosody config in /run. Older releases kept everything under /config.
JITSI_UID=1000
jitsi_new_layout() { grep -q 'storage/prosody' "$MS_OPT/jitsi/docker-compose.yml" 2>/dev/null; }
jitsi_prosody() {
  local cfg=/config/prosody.cfg.lua; jitsi_new_layout && cfg=/run/prosody/config/prosody.cfg.lua
  compose jitsi exec -T prosody prosodyctl --config "$cfg" "$@"
}
jitsi_accounts_dir() {
  if jitsi_new_layout; then echo "$MS_OPT/jitsi/cfg/storage/prosody/data/meet%2ejitsi/accounts"
  else echo "$MS_OPT/jitsi/cfg/prosody/config/data/meet%2ejitsi/accounts"; fi
}
jitsi_user_add()  { if jitsi_new_layout; then jitsi_prosody shell user create "$1@$JITSI_XMPP_DOMAIN" "$2"; else jitsi_prosody register "$1" "$JITSI_XMPP_DOMAIN" "$2"; fi; }
jitsi_user_del()  { if jitsi_new_layout; then jitsi_prosody shell user delete "$1@$JITSI_XMPP_DOMAIN"; else jitsi_prosody deluser "$1@$JITSI_XMPP_DOMAIN"; fi; }
jitsi_user_pass() { if jitsi_new_layout; then jitsi_prosody shell user password "$1@$JITSI_XMPP_DOMAIN" "$2"; else jitsi_prosody register "$1" "$JITSI_XMPP_DOMAIN" "$2"; fi; }
# jitsi_prepare_dirs → every folder the compose file mounts, writable by the container user
jitsi_prepare_dirs() {
  local c="$MS_OPT/jitsi/cfg"
  mkdir -p "$c"/{web,web/custom-ca,transcripts,prosody/config,prosody/prosody-plugins-custom,prosody/custom-ca,jicofo,jicofo/custom-ca,jvb,jvb/custom-ca,jigasi,jigasi/custom-ca,jibri,jibri/custom-ca} \
           "$c"/storage/{web,prosody,transcripts,jibri} "$c"/tmp/web-load-test || return 1
  if jitsi_new_layout; then chown -R "$JITSI_UID:$JITSI_UID" "$c" || return 1; fi   # /opt/master_script stays root-only (700)
}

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
# ---- Jitsi video bridge API: docker-jitsi-meet publishes it on 127.0.0.1:8080 by default,
#      the same port ownCloud uses. The script moves it to 8090 (or the next free port). ----
jitsi_colibri_port() { local p; p="$(get_env "$MS_OPT/jitsi/.env" JVB_COLIBRI_PORT 2>/dev/null)"; echo "${p:-8080}"; }
jitsi_pick_colibri() {
  local p=8090 o
  while (( p < 8190 )); do
    o="$(port_owner "$p" tcp)"
    if [[ "$o" == jitsi ]] || { [[ -z "$o" ]] && ! port_busy "$p" tcp; }; then echo "$p"; return; fi
    p=$((p+1))
  done
  echo 8090
}
jitsi_ports_claim() { local u; u="$(state_get JITSI_JVB_PORT)"; port_claim jitsi "${u:-10000}/udp 8000/tcp $(jitsi_colibri_port)/tcp"; }
jitsi_move_colibri() {   # existing installs: move the bridge API off 8080; restarts only the bridge
  [[ -f "$MS_OPT/jitsi/.env" ]] || return 0
  [[ "$(jitsi_colibri_port)" == 8080 ]] || return 0
  local p; p="$(jitsi_pick_colibri)"
  set_env "$MS_OPT/jitsi/.env" JVB_COLIBRI_PORT "$p"
  run "Moving Jitsi's internal bridge port 127.0.0.1:8080 → $p (8080 is ownCloud's)" compose jitsi up -d jvb || return 1
  jitsi_ports_claim
}

# ---- lobby always on: our own prosody module (no guest is ever promoted to moderator) ----
JITSI_LOBBY_MOD="ms_lobby_always"
jitsi_lobby_file() { echo "$MS_OPT/jitsi/cfg/prosody/prosody-plugins-custom/mod_$JITSI_LOBBY_MOD.lua"; }
jitsi_lobby_on() { [[ "$(get_env "$MS_OPT/jitsi/.env" XMPP_MUC_MODULES)" == *"$JITSI_LOBBY_MOD"* ]]; }
jitsi_lobby_write() {
  local f; f="$(jitsi_lobby_file)"; mkdir -p "$(dirname "$f")" || return 1
  cat >"$f" <<'LUA'
-- master_script: switch the lobby on for every meeting as soon as a host (owner) is set.
-- Guests then wait in the lobby until a host admits them. Nobody is ever promoted to host.
local jid_split = require "util.jid".split;
module:hook("muc-set-affiliation", function(event)
    local room = event.room;
    if not room or event.affiliation ~= "owner" then return; end
    if jid_split(event.jid) == "focus" then return; end
    if room._data.lobbyroom then return; end
    module:log("info", "Lobby on for %s (host joined)", room.jid);
    prosody.events.fire_event("create-lobby-room", { room = room });
end);
LUA
  jitsi_new_layout && chown -R "$JITSI_UID:$JITSI_UID" "$(dirname "$f")"
  return 0
}
jitsi_lobby_set() {   # jitsi_lobby_set 1|0 → writes the module and the env (apply with compose up -d)
  local env="$MS_OPT/jitsi/.env"
  if [[ "$1" == 1 ]]; then jitsi_lobby_write || return 1; set_env "$env" XMPP_MUC_MODULES "$JITSI_LOBBY_MOD"
  else set_env "$env" XMPP_MUC_MODULES ""; fi
}

jitsi_privacy_env() {   # no Gravatar/external requests, no public STUN, no peer-to-peer
  local env="$1"
  set_env "$env" ENABLE_THIRD_PARTY_REQUESTS 0
  set_env "$env" JVB_DISABLE_STUN 1
  set_env "$env" ENABLE_P2P 0
  set_env "$env" ENABLE_IPV6 0      # Docker networks have no IPv6: without this the web container crash-loops
}

stage_jitsi() {
  title "Install Jitsi Meet"
  local dir="$MS_OPT/jitsi" env tz qs
  questions_reset
  echo "  ${C_BOLD}Step 1/4 · Questions${C_0} (nothing is installed or changed yet)"
  read -r -a qs <<<"$(shared_questions web) q_j_domain q_j_port q_j_user q_j_pass q_j_guests q_j_lobby"
  ask_all "${qs[@]}" || { info "Cancelled — nothing was installed."; return 1; }
  summary_confirm jitsi "Docker, web proxy (80/443), certificate, Jitsi ($PIN_JITSI)" "${qs[@]}" \
    || { info "Cancelled — nothing was installed."; return 1; }
  commit_answers; state_set DOMAIN_jitsi "$Q_DOMAIN"

  steps_begin jitsi 4
  step 2 "Prerequisites"; prereqs_web || { gate_fail jitsi "A required part could not be installed (see above)."; return 1; }
  check_port_free jitsi 8000 tcp || { gate_fail jitsi "Internal port 127.0.0.1:8000 is taken."; return 1; }
  local colibri; colibri="$(jitsi_pick_colibri)"
  check_port_free jitsi "$colibri" tcp || { gate_fail jitsi "Internal port 127.0.0.1:$colibri is taken."; return 1; }
  check_port_free jitsi "$Q_PORT" udp || { gate_fail jitsi "Port $Q_PORT/udp became busy."; return 1; }
  step 3 "Certificate"; ensure_cert "$Q_DOMAIN" "$Q_DNS_FORCE" || { gate_fail jitsi "No certificate for $Q_DOMAIN."; return 1; }

  step 4 "Install & check"
  if [[ ! -f "$dir/.env" ]]; then
    jitsi_fetch_release "$PIN_JITSI" "$dir" || { gate_fail jitsi "Download failed."; return 1; }
    cp "$dir/env.example" "$dir/.env"
    ( cd "$dir" && bash ./gen-passwords.sh ) >>"$MS_LOG" 2>&1 || { gate_fail jitsi "gen-passwords.sh failed."; return 1; }
    echo "$PIN_JITSI" >"$dir/.ms-release"
  fi
  env="$dir/.env"
  tz="$(timedatectl show -p Timezone --value 2>/dev/null)"; tz="${tz:-UTC}"
  set_env "$env" CONFIG "$dir/cfg"
  set_env "$env" HTTP_PORT "127.0.0.1:8000"
  set_env "$env" HTTPS_PORT "127.0.0.1:8443"
  set_env "$env" TZ "$tz"
  set_env "$env" PUBLIC_URL "https://$Q_DOMAIN"
  set_env "$env" JVB_ADVERTISE_IPS "$(public_ip)"
  set_env "$env" JVB_PORT "$Q_PORT"
  set_env "$env" JVB_COLIBRI_PORT "$colibri"
  set_env "$env" ENABLE_LETSENCRYPT 0
  set_env "$env" ENABLE_HTTP_REDIRECT 0
  set_env "$env" ENABLE_AUTH 1
  set_env "$env" AUTH_TYPE internal
  set_env "$env" ENABLE_GUESTS "$Q_OPT"
  set_env "$env" ENABLE_LOBBY 1
  set_env "$env" ENABLE_PREJOIN_PAGE 1
  jitsi_privacy_env "$env"
  chmod 600 "$env"
  jitsi_prepare_dirs || { gate_fail jitsi "Could not prepare the Jitsi data folders."; return 1; }
  if [[ "$Q_OPT" == 1 && "$Q_LOBBY" == 1 ]]; then jitsi_lobby_set 1; else jitsi_lobby_set 0; fi

  run "Pulling Jitsi images (a few minutes)" retry 3 compose jitsi pull || { gate_fail jitsi "Image pull failed."; return 1; }
  run "Starting Jitsi" compose jitsi up -d || { gate_fail jitsi "docker compose up failed."; return 1; }
  state_set JITSI_JVB_PORT "$Q_PORT"; jitsi_ports_claim
  ufw_open jitsi "$Q_PORT" udp
  [[ "$(state_get DOCKER_UFW_FIX)" == "1" ]] && ufw_route_open jitsi "$Q_PORT" udp
  nginx_site jitsi "$Q_DOMAIN" 8000 16m || { gate_fail jitsi "Nginx site failed."; return 1; }
  wait_until 180 "Waiting for Jitsi to answer" https_ok "$Q_DOMAIN" || true
  wait_until 90 "Waiting for the user database" jitsi_prosody about || true
  run "Creating host user $Q_USER" jitsi_user_add "$Q_USER" "$Q_PASS" || warn "Create the user later: Jitsi › 1) Add user"
  Q_PASS=""

  if health_check jitsi; then gate_pass jitsi; steps_end; echo "    Open: ${C_W}https://$Q_DOMAIN${C_0}"; show_fw_added jitsi
  else gate_fail jitsi "$HC_FAIL"; return 1; fi
}
verify_jitsi() {
  local d n; d="$(state_get DOMAIN_jitsi)"
  [[ -d "$MS_OPT/jitsi" ]] || { VERIFY_MSG="not installed"; return 1; }
  n="$(ctr_running jitsi)"
  (( n >= 4 )) || { VERIFY_MSG="only $n/4 containers running"; return 1; }
  [[ "$(http_code "$d")" == 200 ]] || { VERIFY_MSG="https://$d does not answer"; return 1; }
  ufw_has jitsi || { VERIFY_MSG="firewall rule missing (Firewall › Re-apply)"; return 1; }
  VERIFY_MSG="$d · $n containers · $(cat "$MS_OPT/jitsi/.ms-release" 2>/dev/null)"
}

# =============================================================================
#  OWNCLOUD 10 (pinned image; database and Redis never published)
# =============================================================================
occ() { compose owncloud exec -T owncloud occ "$@"; }
oc_write_compose() {
  cat >"$MS_OPT/owncloud/docker-compose.yml" <<EOF
# managed by master_script — ownCloud 10 (no DB/Redis ports published)
services:
  owncloud:
    image: owncloud/server:\${OWNCLOUD_VERSION}
    restart: always
    depends_on:
      mariadb: { condition: service_healthy }
      redis:   { condition: service_healthy }
    ports:
      - "127.0.0.1:8080:8080"
    environment:
      - OWNCLOUD_DOMAIN=\${OWNCLOUD_DOMAIN}
      - OWNCLOUD_TRUSTED_DOMAINS=\${OWNCLOUD_DOMAIN},localhost
      - OWNCLOUD_OVERWRITE_CLI_URL=https://\${OWNCLOUD_DOMAIN}
      - OWNCLOUD_OVERWRITE_PROTOCOL=https
      - OWNCLOUD_DB_TYPE=mysql
      - OWNCLOUD_DB_NAME=owncloud
      - OWNCLOUD_DB_USERNAME=owncloud
      - OWNCLOUD_DB_PASSWORD=\${DB_PASSWORD}
      - OWNCLOUD_DB_HOST=mariadb
      - OWNCLOUD_ADMIN_USERNAME=\${ADMIN_USERNAME}
      - OWNCLOUD_ADMIN_PASSWORD=\${ADMIN_PASSWORD}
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
    image: mariadb:$PIN_MARIADB
    restart: always
    environment:
      - MYSQL_ROOT_PASSWORD=\${DB_ROOT_PASSWORD}
      - MYSQL_USER=owncloud
      - MYSQL_PASSWORD=\${DB_PASSWORD}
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
    image: redis:$PIN_REDIS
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
oc_installed() { occ status --output=json 2>/dev/null | grep -q '"installed":true'; }

stage_owncloud() {
  title "Install ownCloud"
  local dir="$MS_OPT/owncloud" env="$MS_OPT/owncloud/.env" gw qs
  questions_reset
  echo "  ${C_BOLD}Step 1/4 · Questions${C_0} (nothing is installed or changed yet)"
  if [[ -f "$env" ]]; then read -r -a qs <<<"$(shared_questions web) q_o_domain q_o_upload q_o_totp"   # admin already exists
  else read -r -a qs <<<"$(shared_questions web) q_o_domain q_o_user q_o_pass q_o_upload q_o_totp"; fi
  ask_all "${qs[@]}" || { info "Cancelled — nothing was installed."; return 1; }
  summary_confirm owncloud "Docker, web proxy (80/443), certificate, ownCloud $PIN_OWNCLOUD + MariaDB + Redis" "${qs[@]}" \
    || { info "Cancelled — nothing was installed."; return 1; }
  commit_answers; state_set DOMAIN_owncloud "$Q_DOMAIN"; state_set OC_MAX_UPLOAD "$Q_UPLOAD"

  steps_begin owncloud 4
  step 2 "Prerequisites"; prereqs_web || { gate_fail owncloud "A required part could not be installed (see above)."; return 1; }
  if app_installed jitsi; then jitsi_move_colibri || { gate_fail owncloud "Could not move Jitsi's bridge off port 8080 (see above)."; return 1; }; fi
  check_port_free owncloud 8080 tcp || { gate_fail owncloud "Internal port 127.0.0.1:8080 is taken."; return 1; }
  step 3 "Certificate"; ensure_cert "$Q_DOMAIN" "$Q_DNS_FORCE" || { gate_fail owncloud "No certificate for $Q_DOMAIN."; return 1; }

  step 4 "Install & check"
  mkdir -p "$dir"; chmod 700 "$dir"
  if [[ ! -f "$env" ]]; then
    cat >"$env" <<EOF
OWNCLOUD_VERSION=$PIN_OWNCLOUD
OWNCLOUD_DOMAIN=$Q_DOMAIN
ADMIN_USERNAME=$Q_USER
ADMIN_PASSWORD=$Q_PASS
DB_PASSWORD=$(gen_pass 32)
DB_ROOT_PASSWORD=$(gen_pass 32)
EOF
    chmod 600 "$env"
  fi
  Q_PASS=""
  set_env "$env" OWNCLOUD_DOMAIN "$Q_DOMAIN"
  oc_write_compose
  run "Pulling ownCloud, MariaDB and Redis images" retry 3 compose owncloud pull || { gate_fail owncloud "Image pull failed."; return 1; }
  run "Starting ownCloud" compose owncloud up -d || { gate_fail owncloud "docker compose up failed."; return 1; }
  wait_until 300 "Waiting for ownCloud to finish installing" oc_installed || { gate_fail owncloud "ownCloud did not become ready."; return 1; }

  gw="$(docker network inspect ms-owncloud_default -f '{{(index .IPAM.Config 0).Gateway}}' 2>/dev/null)"
  occ config:system:set overwriteprotocol --value=https >>"$MS_LOG" 2>&1
  occ config:system:set overwrite.cli.url --value="https://$Q_DOMAIN" >>"$MS_LOG" 2>&1
  occ config:system:set trusted_proxies 0 --value=127.0.0.1 >>"$MS_LOG" 2>&1
  [[ -n "$gw" ]] && occ config:system:set trusted_proxies 1 --value="$gw" >>"$MS_LOG" 2>&1
  occ config:system:set auth.bruteforce.protection.enabled --value=true --type=boolean >>"$MS_LOG" 2>&1
  occ config:system:set updatechecker --value=false --type=boolean >>"$MS_LOG" 2>&1      # privacy: no phone-home
  occ background:cron >>"$MS_LOG" 2>&1 || true
  run "Enabling the Marketplace app" occ app:enable market || warn "Marketplace could not be enabled (ownCloud › 6) Apps)."
  [[ "$Q_OPT" == 1 ]] && { run "Installing two-factor login (TOTP)" occ market:install twofactor_totp || warn "TOTP install failed — ownCloud › 6) Apps › install twofactor_totp"; }
  set_env "$env" ADMIN_PASSWORD ""      # the install has consumed it; don't keep it on disk

  nginx_site owncloud "$Q_DOMAIN" 8080 "$Q_UPLOAD" || { gate_fail owncloud "Nginx site failed."; return 1; }
  port_claim owncloud "8080/tcp"
  if command -v fail2ban-client >/dev/null 2>&1; then f2b_write_owncloud; f2b_reload || true; fi
  if health_check owncloud; then gate_pass owncloud; steps_end; echo "    Open: ${C_W}https://$Q_DOMAIN${C_0}"; show_fw_added web
  else gate_fail owncloud "$HC_FAIL"; return 1; fi
}
verify_owncloud() {
  local d; d="$(state_get DOMAIN_owncloud)"
  [[ -d "$MS_OPT/owncloud" ]] || { VERIFY_MSG="not installed"; return 1; }
  oc_installed || { VERIFY_MSG="ownCloud is not running"; return 1; }
  [[ "$(http_code "$d" /status.php)" == 200 ]] || { VERIFY_MSG="https://$d does not answer"; return 1; }
  VERIFY_MSG="$d · $(occ status --output=json 2>/dev/null | jq -r .versionstring 2>/dev/null)"
}

# =============================================================================
#  VPN helpers (angristan installers, pinned commits)
# =============================================================================
vpn_dns_pick() {   # vpn_dns_pick VAR KEY
  local __c
  PICK_ZERO="Default (Cloudflare)"
  pick __c "$2" "DNS servers for VPN clients:" "Cloudflare $STAR" "Quad9 (blocks malware)" "Google" "AdGuard (blocks ads)"
  case "$__c" in 2|quad9) printf -v "$1" quad9 ;; 3|google) printf -v "$1" google ;; 4|adguard) printf -v "$1" adguard ;; *) printf -v "$1" cloudflare ;; esac
}
fetch_pinned() {   # fetch_pinned repo commit file dest
  run "Downloading $1 (pinned ${2:0:7})" curl -fsSL -o "$4" "https://raw.githubusercontent.com/$1/$2/$3" || return 1
  bash -n "$4" || { err "Downloaded installer has syntax errors."; return 1; }
}

# =============================================================================
#  OPENVPN (angristan/openvpn-install) — no domain, no Docker, no web proxy
# =============================================================================
OVPN_SCRIPT="$MS_OPT/openvpn/openvpn-install.sh"
ovpn() { bash "$OVPN_SCRIPT" --no-color --log "$MS_OPT/openvpn/openvpn-install.log" "$@"; }

stage_openvpn() {
  title "Install OpenVPN"
  local qs
  questions_reset
  echo "  ${C_BOLD}Step 1/3 · Questions${C_0} (nothing is installed or changed yet)"
  read -r -a qs <<<"$(shared_questions vpn) q_v_proto q_v_port q_vdns_o q_v_endp q_v_client q_v_cpw"
  ask_all "${qs[@]}" || { info "Cancelled — nothing was installed."; return 1; }
  summary_confirm openvpn "OpenVPN (angristan installer ${PIN_OVPN_COMMIT:0:7}) — no domain, no Docker" "${qs[@]}" \
    || { info "Cancelled — nothing was installed."; return 1; }
  commit_answers

  steps_begin openvpn 3
  step 2 "Prerequisites"; preflight || { gate_fail openvpn "Basic checks failed."; return 1; }
  check_port_free openvpn "$Q_PORT" "$Q_PROTO" || { gate_fail openvpn "Port $Q_PORT/$Q_PROTO became busy."; return 1; }
  step 3 "Install & check"
  mkdir -p "$MS_OPT/openvpn" "$MS_OVPN_CLIENTS"; chmod 700 "$MS_OVPN_CLIENTS"
  fetch_pinned angristan/openvpn-install "$PIN_OVPN_COMMIT" openvpn-install.sh "$OVPN_SCRIPT" || { gate_fail openvpn "Download failed."; return 1; }
  if [[ ! -f /etc/openvpn/server/server.conf ]]; then
    info "Installing OpenVPN (2–5 minutes)…"
    ovpn install --port "$Q_PORT" --protocol "$Q_PROTO" --dns "$Q_VDNS" --endpoint "$Q_ENDPOINT" --no-client >>"$MS_LOG" 2>&1 \
      || { gate_fail openvpn "Installer failed — see Logs › OpenVPN."; return 1; }
    ok "OpenVPN server installed."
  fi
  port_claim openvpn "$Q_PORT/$Q_PROTO"; state_set OVPN_PORT "$Q_PORT"; state_set OVPN_PROTO "$Q_PROTO"
  ufw_open openvpn "$Q_PORT" "$Q_PROTO"
  vpn_forwarding_sync
  ovpn_add_client "$Q_CLIENT" "$Q_CPW" || warn "Add the client later: OpenVPN › 1) Add client"
  if health_check openvpn; then gate_pass openvpn; steps_end; show_fw_added openvpn
  else gate_fail openvpn "$HC_FAIL"; return 1; fi
}
ovpn_add_client() {   # ovpn_add_client name 0|1
  local c="$1" opt=()
  [[ "${2:-0}" == 1 ]] && opt=(--password)
  if ovpn client add "$c" "${opt[@]}" --output "$MS_OVPN_CLIENTS/$c.ovpn"; then
    chmod 600 "$MS_OVPN_CLIENTS/$c.ovpn"; ok "Profile: ${C_W}$MS_OVPN_CLIENTS/$c.ovpn${C_0}  (import it in the OpenVPN app)"
  else return 1; fi
}
verify_openvpn() {
  local port proto; port="$(state_get OVPN_PORT)"; proto="$(state_get OVPN_PROTO)"
  [[ -f /etc/openvpn/server/server.conf ]] || { VERIFY_MSG="not installed"; return 1; }
  systemctl is-active --quiet openvpn-server@server || { VERIFY_MSG="OpenVPN service is not running"; return 1; }
  port_busy "$port" "$proto" || { VERIFY_MSG="not listening on $port/$proto"; return 1; }
  ufw_has openvpn || { VERIFY_MSG="firewall rule missing (Firewall › Re-apply)"; return 1; }
  VERIFY_MSG="$port/$proto · $(find "$MS_OVPN_CLIENTS" -name '*.ovpn' 2>/dev/null | wc -l) client(s)"
}

# =============================================================================
#  WIREGUARD (angristan/wireguard-install) — no domain, no Docker, no web proxy
# =============================================================================
WG_SCRIPT="$MS_OPT/wg/wireguard-install.sh"
wgi() { bash "$WG_SCRIPT" --no-color --log "$MS_OPT/wg/wireguard-install.log" "$@"; }
# wg_show_qr client → the QR alone on a clean screen, and nothing printed after it until Enter
#   (output arriving while a phone is aiming at the code makes it unreadable)
wg_show_qr() {
  local f="$MS_WG_CLIENTS/$1.conf"
  [[ -f "$f" ]] || { warn "No config file for $1."; return 1; }
  command -v qrencode >/dev/null 2>&1 || { warn "qrencode is not installed: import $f instead."; return 1; }
  [[ -t 1 && -z "${MS_UNATTENDED:-}" ]] && printf '\033[H\033[2J\033[3J'
  printf '\n  %sWireGuard · %s%s — open the WireGuard app › + › Scan from QR code\n\n' "$C_BOLD" "$1" "$C_0"
  qrencode -t ansiutf8 <"$f"
  printf '  Or import the file: %s%s%s\n' "$C_W" "$f" "$C_0"
  [[ -n "${MS_UNATTENDED:-}" ]] || read -r -p "  Press Enter when you have scanned it… " _ || true
}
remove_legacy_wg_easy() {
  title "Remove the old wg-easy"
  local d; d="$(state_get DOMAIN_wireguard)"
  compose wireguard down -v --rmi all --remove-orphans >>"$MS_LOG" 2>&1
  nginx_site_remove wireguard; ufw_close wireguard >/dev/null; port_release wireguard
  rm -rf "${MS_OPT:?}/wireguard"; gate_clear wireguard
  if [[ -n "$d" ]] && yn "" "Also delete the certificate for $d?" yes "no longer needed"; then cert_remove "$d"; fi
  state_del DOMAIN_wireguard; state_del WG_PORT
  ok "Old wg-easy removed. Peers made with it must be re-added with the new WireGuard."
}

stage_wireguard() {
  title "Install WireGuard"
  local qs
  if legacy_wg_easy; then warn "The old wg-easy is still installed — remove it first (WireGuard › 1)."; gate_fail wireguard "Old wg-easy present."; return 1; fi
  questions_reset
  echo "  ${C_BOLD}Step 1/3 · Questions${C_0} (nothing is installed or changed yet)"
  read -r -a qs <<<"$(shared_questions vpn) q_w_port q_vdns_w q_w_endp q_w_client"
  ask_all "${qs[@]}" || { info "Cancelled — nothing was installed."; return 1; }
  summary_confirm wireguard "WireGuard (angristan installer ${PIN_WG_COMMIT:0:7}) — no domain, no Docker" "${qs[@]}" \
    || { info "Cancelled — nothing was installed."; return 1; }
  commit_answers

  steps_begin wireguard 3
  step 2 "Prerequisites"; preflight || { gate_fail wireguard "Basic checks failed."; return 1; }
  check_port_free wireguard "$Q_PORT" udp || { gate_fail wireguard "Port $Q_PORT/udp became busy."; return 1; }
  step 3 "Install & check"
  mkdir -p "$MS_OPT/wg" "$MS_WG_CLIENTS"; chmod 700 "$MS_WG_CLIENTS"
  fetch_pinned angristan/wireguard-install "$PIN_WG_COMMIT" wireguard-install.sh "$WG_SCRIPT" || { gate_fail wireguard "Download failed."; return 1; }
  if [[ ! -f /etc/wireguard/params ]]; then
    info "Installing WireGuard (1–3 minutes)…"
    wgi install --endpoint "$Q_ENDPOINT" --port "$Q_PORT" --dns "$Q_VDNS" --no-client >>"$MS_LOG" 2>&1 \
      || { gate_fail wireguard "Installer failed — see Logs › WireGuard."; return 1; }
    ok "WireGuard server installed."
  fi
  port_claim wireguard "$Q_PORT/udp"; state_set WG_PORT "$Q_PORT"
  ufw_open wireguard "$Q_PORT" udp
  vpn_forwarding_sync
  wg_add_client "$Q_CLIENT" || warn "Add the client later: WireGuard › 1) Add client"
  if health_check wireguard; then gate_pass wireguard; steps_end; show_fw_added wireguard
  else gate_fail wireguard "$HC_FAIL"; return 1; fi
  # the QR comes last, once the server is checked and nothing else will print
  if [[ -f "$MS_WG_CLIENTS/$Q_CLIENT.conf" ]]; then
    [[ -n "${MS_UNATTENDED:-}" ]] || { echo; read -r -p "  Press Enter to show the QR code for $Q_CLIENT… " _ || true; }
    wg_show_qr "$Q_CLIENT"
  fi
}
wg_add_client() {
  local c="$1"
  if wgi client add "$c" --output "$MS_WG_CLIENTS/$c.conf" >>"$MS_LOG" 2>&1; then
    chmod 600 "$MS_WG_CLIENTS/$c.conf"; ok "Client $c: ${C_W}$MS_WG_CLIENTS/$c.conf${C_0}"
  else return 1; fi
}
wg_nic() { local n; n="$(sed -n 's/^SERVER_WG_NIC=//p' /etc/wireguard/params 2>/dev/null)"; echo "${n:-wg0}"; }
verify_wireguard() {
  local port; port="$(state_get WG_PORT)"
  [[ -f /etc/wireguard/params ]] || { VERIFY_MSG="not installed"; return 1; }
  systemctl is-active --quiet "wg-quick@$(wg_nic)" || { VERIFY_MSG="WireGuard interface is down"; return 1; }
  port_busy "${port:-51820}" udp || { VERIFY_MSG="not listening on ${port:-51820}/udp"; return 1; }
  ufw_has wireguard || { VERIFY_MSG="firewall rule missing (Firewall › Re-apply)"; return 1; }
  VERIFY_MSG="${port:-51820}/udp · $(find "$MS_WG_CLIENTS" -name '*.conf' 2>/dev/null | wc -l) client(s)"
}

# =============================================================================
#  UNINSTALL / ROLLBACK (only this component; shared ports kept if still used)
# =============================================================================
uninstall_component() {   # uninstall_component comp deldata(0|1) [quiet]
  local s="$1" deldata="$2" quiet="${3:-}" d
  d="$(state_get "DOMAIN_$s")"
  case "$s" in
    jitsi|owncloud)
      if [[ -f "$MS_OPT/$s/docker-compose.yml" ]] && docker_ok; then
        if [[ "$deldata" == 1 ]]; then run "Removing $s containers, volumes and images" compose "$s" down -v --rmi all --remove-orphans
        else run "Removing $s containers (data kept)" compose "$s" down --remove-orphans; fi
      fi
      nginx_site_remove "$s"
      [[ "$deldata" == 1 ]] && rm -rf "${MS_OPT:?}/$s"
      ;;
    openvpn)
      if [[ -f /etc/openvpn/server/server.conf ]]; then
        [[ -f "$OVPN_SCRIPT" ]] || fetch_pinned angristan/openvpn-install "$PIN_OVPN_COMMIT" openvpn-install.sh "$OVPN_SCRIPT"
        run "Uninstalling OpenVPN" ovpn uninstall --force
      fi
      [[ "$deldata" == 1 ]] && rm -rf "$MS_OVPN_CLIENTS" "${MS_OPT:?}/openvpn"
      ;;
    wireguard)
      if [[ -f /etc/wireguard/params ]]; then
        [[ -f "$WG_SCRIPT" ]] || fetch_pinned angristan/wireguard-install "$PIN_WG_COMMIT" wireguard-install.sh "$WG_SCRIPT"
        run "Uninstalling WireGuard" wgi uninstall --force
      fi
      [[ "$deldata" == 1 ]] && rm -rf "$MS_WG_CLIENTS" "${MS_OPT:?}/wg"
      ;;
  esac
  ufw_close_owned "$s"
  [[ -f "$F2B_DIR/ms-$s.conf" ]] && { rm -f "$F2B_DIR/ms-$s.conf"; f2b_reload || true; }
  port_release "$s"; gate_clear "$s"
  [[ "$s" == jitsi || "$s" == owncloud ]] && web_ports_release
  [[ "$s" == openvpn || "$s" == wireguard ]] && vpn_forwarding_sync
  if [[ -z "$quiet" && -n "$d" && -d "/etc/letsencrypt/live/$d" ]]; then
    if yn "" "Also delete the certificate for $d?" no "keep it if you'll reinstall"; then cert_remove "$d"; state_del "DOMAIN_$s"; fi
  fi
}
# rollback_comp comp → undoes a failed/partial install (data of a fresh install is deleted)
rollback_comp() {
  info "Rolling back the partial ${STAGE_TITLE[$1]} install…"
  uninstall_component "$1" 1 quiet
  state_del INSTALLING
  ok "Rolled back. Shared parts (Docker, web proxy) and other components are untouched."
}

# =============================================================================
#  BACKUPS — encrypted with age; the server only ever has the PUBLIC key
# =============================================================================
backup_ready() { [[ -s "$MS_AGE_PUB" ]] && command -v age >/dev/null 2>&1; }
backup_keep()  { local k; k="$(state_get BKP_KEEP)"; echo "${k:-7}"; }

backup_setup() {
  title "Set up encrypted backups"
  command -v age >/dev/null 2>&1 || run "Installing age (encryption tool)" apt_install age || return 1
  if backup_ready; then
    warn "Encryption is already set up. A new key pair makes OLD backups unreadable with the new key."
    yn "" "Create a new key pair anyway?" no || return 0
  fi
  local out pub sec
  out="$(age-keygen 2>/dev/null)" || { err "age-keygen failed."; return 1; }
  pub="$(printf '%s\n' "$out" | sed -n 's/^# public key: //p')"
  sec="$(printf '%s\n' "$out" | grep '^AGE-SECRET-KEY-')"
  [[ -n "$pub" && -n "$sec" ]] || { err "Could not create the key pair."; return 1; }
  echo
  echo "  ${C_BOLD}Your PRIVATE backup key — shown ONCE, never stored on this server:${C_0}"
  echo
  echo "    ${C_W}$sec${C_0}"
  echo
  echo "  Save it now on YOUR OWN device (password manager or offline note)."
  echo "  Without it, backups can't be restored. With it, anyone can read them."
  unset out
  while ! yn "" "Have you saved the private key?" no; do warn "Save it first — it will not be shown again."; done
  sec=""; clear 2>/dev/null || true
  mkdir -p "$MS_BKP"; chmod 700 "$MS_BKP"
  printf '%s\n' "$pub" >"$MS_AGE_PUB"; chmod 600 "$MS_AGE_PUB"
  ok "Encryption ready. Public key stored: $MS_AGE_PUB (it can only lock backups, not open them)."
}

# meta values restored together with a component
backup_meta() {
  local k
  for k in PUBLIC_IP LE_EMAIL DOMAIN_jitsi DOMAIN_owncloud JITSI_JVB_PORT OC_MAX_UPLOAD OVPN_PORT OVPN_PROTO WG_PORT; do
    printf '%s=%s\n' "$k" "$(state_get "$k")"
  done
}

# backup_component comp → writes <time>-<comp>.tar.gz.age into $MS_BKP
backup_component() {
  local s="$1" ts tmp out paths=() vol
  ts="$(date +%Y%m%d-%H%M%S)"; out="$MS_BKP/$ts-$s.tar.gz.age"
  tmp="$(mktemp -d -p /dev/shm ms-bkp.XXXXXX 2>/dev/null || mktemp -d)"; chmod 700 "$tmp"
  backup_meta >"$tmp/meta.conf"
  case "$s" in
    jitsi)    paths=("$MS_OPT/jitsi") ;;
    owncloud)
      occ maintenance:mode --on >>"$MS_LOG" 2>&1
      # shellcheck disable=SC2016  # expanded inside the container
      compose owncloud exec -T mariadb sh -c 'mariadb-dump --single-transaction -u root -p"$MYSQL_ROOT_PASSWORD" owncloud' >"$tmp/owncloud.sql" 2>>"$MS_LOG" \
        || { occ maintenance:mode --off >>"$MS_LOG" 2>&1; rm -rf "$tmp"; err "Database dump failed."; return 1; }
      compose owncloud cp owncloud:/mnt/data/config "$tmp/config" >>"$MS_LOG" 2>&1
      occ maintenance:mode --off >>"$MS_LOG" 2>&1
      paths=("$MS_OPT/owncloud/.env" "$MS_OPT/owncloud/docker-compose.yml")
      if [[ "$(state_get BKP_OC_FILES)" == 1 ]]; then
        vol="$(docker volume inspect ms-owncloud_files -f '{{.Mountpoint}}' 2>/dev/null)"
        [[ -d "$vol/files" ]] && paths+=("$vol/files")
      fi ;;
    openvpn)  paths=(/etc/openvpn "$MS_OVPN_CLIENTS") ;;
    wireguard) paths=(/etc/wireguard "$MS_WG_CLIENTS") ;;
    state)    paths=("$MS_STATE" "$MS_GATES" /etc/letsencrypt) ;;
  esac
  local existing=() p; for p in "${paths[@]}"; do [[ -e "$p" ]] && existing+=("$p"); done
  if tar -czf - -C "$tmp" . "${existing[@]}" 2>>"$MS_LOG" | age -r "$(cat "$MS_AGE_PUB")" -o "$out" 2>>"$MS_LOG"; then
    chmod 600 "$out"; rm -rf "$tmp"
    ls -1t "$MS_BKP"/*-"$s".tar.gz.age 2>/dev/null | tail -n +"$(( $(backup_keep) + 1 ))" | xargs -r rm -f
    ok "Backed up ${STAGE_TITLE[$s]:-settings} → $(basename "$out") ($(du -h "$out" | cut -f1))"
  else
    rm -rf "$tmp" "$out"; err "Backup of $s failed."; alert "Backup of $s failed"; return 1
  fi
}
backup_all() {
  backup_ready || { err "Set up encryption first (Backups › 1)."; return 1; }
  mkdir -p "$MS_BKP"; chmod 700 "$MS_BKP"
  local s rc=0
  for s in "${APPS[@]}"; do app_installed "$s" && { backup_component "$s" || rc=1; }; done
  backup_component state || rc=1
  return $rc
}

# ---- daily schedule (systemd timer runs: master_script.sh --backup) ----------
install_self() { mkdir -p "$MS_OPT"; [[ "$MS_SCRIPT_PATH" -ef "$MS_SELF" ]] || cp -f "$MS_SCRIPT_PATH" "$MS_SELF" 2>/dev/null; chmod 700 "$MS_SELF" 2>/dev/null || true; }
backup_schedule() {   # backup_schedule on|off [HH:MM]
  if [[ "$1" == on ]]; then
    install_self
    cat >/etc/systemd/system/ms-backup.service <<EOF
[Unit]
Description=master_script encrypted backup
[Service]
Type=oneshot
ExecStart=/usr/bin/env bash $MS_SELF --backup
EOF
    cat >/etc/systemd/system/ms-backup.timer <<EOF
[Unit]
Description=master_script daily encrypted backup
[Timer]
OnCalendar=*-*-* ${2:-03:30}:00
Persistent=true
[Install]
WantedBy=timers.target
EOF
    systemctl daemon-reload; systemctl enable --now ms-backup.timer >>"$MS_LOG" 2>&1
    state_set BKP_DAILY "${2:-03:30}"; ok "Daily backup at ${2:-03:30}, keeping $(backup_keep) per component."
  else
    systemctl disable --now ms-backup.timer >>"$MS_LOG" 2>&1
    rm -f /etc/systemd/system/ms-backup.timer /etc/systemd/system/ms-backup.service; systemctl daemon-reload 2>/dev/null
    state_del BKP_DAILY; ok "Daily backups turned off."
  fi
}

# ---- restore -------------------------------------------------------------------
# restore_extract file → asks for the private key (memory only), decrypts into /dev/shm
RESTORE_DIR=""
restore_extract() {
  local f="$1" key
  read -r -s -p "  Paste your PRIVATE backup key (AGE-SECRET-KEY-…, input hidden; 0 = back): " key; echo
  [[ -z "$key" || "$key" == 0 ]] && return 1
  [[ "$key" == AGE-SECRET-KEY-* ]] || { err "That is not an age private key."; return 1; }
  RESTORE_DIR="$(mktemp -d -p /dev/shm ms-restore.XXXXXX 2>/dev/null || mktemp -d)"; chmod 700 "$RESTORE_DIR"
  if age -d -i <(printf '%s\n' "$key") "$f" 2>>"$MS_LOG" | tar -xzf - -C "$RESTORE_DIR" 2>>"$MS_LOG"; then
    key=""; ok "Backup decrypted (in memory)."; return 0
  fi
  key=""; rm -rf "$RESTORE_DIR"; RESTORE_DIR=""; err "Could not decrypt — wrong key or damaged file."; return 1
}
restore_meta() { local k v; while IFS='=' read -r k v; do [[ -n "$v" && "$k" =~ ^[A-Za-z_]+$ ]] && state_set "$k" "$v"; done <"$RESTORE_DIR/meta.conf"; }
rpath() { echo "$RESTORE_DIR${1}"; }    # path inside the extracted backup

restore_component() {   # restore_component comp file
  local s="$1" f="$2" d port
  restore_extract "$f" || return 1
  restore_meta
  case "$s" in
    jitsi)
      { preflight && ensure_docker && ensure_proxy; } || { rm -rf "$RESTORE_DIR"; return 1; }
      [[ -f "$MS_OPT/jitsi/docker-compose.yml" ]] && compose jitsi down >>"$MS_LOG" 2>&1
      mkdir -p "$MS_OPT"; rm -rf "${MS_OPT:?}/jitsi"; cp -a "$(rpath "$MS_OPT/jitsi")" "$MS_OPT/jitsi"
      jitsi_prepare_dirs
      d="$(state_get DOMAIN_jitsi)"; port="$(state_get JITSI_JVB_PORT)"; port="${port:-10000}"
      ensure_cert "$d" || true
      run "Starting Jitsi" compose jitsi up -d
      jitsi_move_colibri; jitsi_ports_claim; ufw_has jitsi || ufw_open jitsi "$port" udp
      [[ "$(state_get DOCKER_UFW_FIX)" == 1 ]] && ufw_route_open jitsi "$port" udp
      nginx_site jitsi "$d" 8000 16m
      wait_until 120 "Waiting for Jitsi" https_ok "$d" || true ;;
    owncloud)
      { preflight && ensure_docker && ensure_proxy; } || { rm -rf "$RESTORE_DIR"; return 1; }
      [[ -f "$MS_OPT/owncloud/docker-compose.yml" ]] && compose owncloud down >>"$MS_LOG" 2>&1
      mkdir -p "$MS_OPT/owncloud"; chmod 700 "$MS_OPT/owncloud"
      cp -a "$(rpath "$MS_OPT/owncloud/.env")" "$(rpath "$MS_OPT/owncloud/docker-compose.yml")" "$MS_OPT/owncloud/"
      d="$(state_get DOMAIN_owncloud)"; ensure_cert "$d" || true
      run "Starting the database" compose owncloud up -d mariadb redis
      wait_until 120 "Waiting for the database" compose owncloud exec -T mariadb healthcheck.sh --connect
      run "Restoring the database" bash -c "cd '$MS_OPT/owncloud' && docker compose -p ms-owncloud exec -T mariadb sh -c 'mariadb -u root -p\"\$MYSQL_ROOT_PASSWORD\" owncloud' <'$RESTORE_DIR/owncloud.sql'"
      # put the old config (and files) into the data volume BEFORE ownCloud starts
      run "Preparing the ownCloud container" compose owncloud create owncloud
      local vol stage; vol="$(docker volume inspect ms-owncloud_files -f '{{.Mountpoint}}' 2>/dev/null)"
      stage="$RESTORE_DIR/_data"; mkdir -p "$stage/files"
      [[ -d "$RESTORE_DIR/config" ]] && cp -a "$RESTORE_DIR/config" "$stage/config"
      [[ -n "$vol" && -d "$(rpath "$vol/files")" ]] && cp -a "$(rpath "$vol/files")/." "$stage/files/"
      touch "$stage/files/.ocdata"; chown -R 33:33 "$stage"
      run "Restoring ownCloud config and files" compose owncloud cp -a "$stage/." owncloud:/mnt/data/
      run "Starting ownCloud" compose owncloud up -d
      wait_until 300 "Waiting for ownCloud" oc_installed || true
      occ maintenance:mode --off >>"$MS_LOG" 2>&1; occ files:scan --all >>"$MS_LOG" 2>&1 || true
      local up; up="$(state_get OC_MAX_UPLOAD)"; nginx_site owncloud "$d" 8080 "${up:-10G}"; port_claim owncloud "8080/tcp"
      command -v fail2ban-client >/dev/null && { f2b_write_owncloud; f2b_reload || true; } ;;
    openvpn)
      preflight || { rm -rf "$RESTORE_DIR"; return 1; }
      port="$(state_get OVPN_PORT)"; local proto; proto="$(state_get OVPN_PROTO)"
      if [[ ! -f /etc/openvpn/server/server.conf ]]; then
        mkdir -p "$MS_OPT/openvpn"; fetch_pinned angristan/openvpn-install "$PIN_OVPN_COMMIT" openvpn-install.sh "$OVPN_SCRIPT" || { rm -rf "$RESTORE_DIR"; return 1; }
        run "Installing OpenVPN" ovpn install --port "${port:-1194}" --protocol "${proto:-udp}" --endpoint "$(public_ip)" --no-client || { rm -rf "$RESTORE_DIR"; return 1; }
      fi
      systemctl stop openvpn-server@server >>"$MS_LOG" 2>&1
      rm -rf /etc/openvpn; cp -a "$(rpath /etc/openvpn)" /etc/openvpn
      mkdir -p "$MS_OVPN_CLIENTS"; cp -a "$(rpath "$MS_OVPN_CLIENTS")/." "$MS_OVPN_CLIENTS/" 2>/dev/null
      run "Starting OpenVPN" systemctl restart openvpn-server@server
      port_claim openvpn "${port:-1194}/${proto:-udp}"; ufw_has openvpn || ufw_open openvpn "${port:-1194}" "${proto:-udp}"; vpn_forwarding_sync ;;
    wireguard)
      preflight || { rm -rf "$RESTORE_DIR"; return 1; }
      port="$(state_get WG_PORT)"
      if [[ ! -f /etc/wireguard/params ]]; then
        mkdir -p "$MS_OPT/wg"; fetch_pinned angristan/wireguard-install "$PIN_WG_COMMIT" wireguard-install.sh "$WG_SCRIPT" || { rm -rf "$RESTORE_DIR"; return 1; }
        run "Installing WireGuard" wgi install --endpoint "$(public_ip)" --port "${port:-51820}" --no-client || { rm -rf "$RESTORE_DIR"; return 1; }
      fi
      systemctl stop "wg-quick@$(wg_nic)" >>"$MS_LOG" 2>&1
      rm -rf /etc/wireguard; cp -a "$(rpath /etc/wireguard)" /etc/wireguard
      mkdir -p "$MS_WG_CLIENTS"; cp -a "$(rpath "$MS_WG_CLIENTS")/." "$MS_WG_CLIENTS/" 2>/dev/null
      run "Starting WireGuard" systemctl restart "wg-quick@$(wg_nic)"
      port_claim wireguard "${port:-51820}/udp"; ufw_has wireguard || ufw_open wireguard "${port:-51820}" udp; vpn_forwarding_sync ;;
    state)
      cp -a "$(rpath "$MS_STATE")" "$MS_STATE" 2>/dev/null
      [[ -d "$(rpath /etc/letsencrypt)" ]] && { mkdir -p /etc/letsencrypt; cp -a "$(rpath /etc/letsencrypt)/." /etc/letsencrypt/; } ;;
  esac
  rm -rf "$RESTORE_DIR"; RESTORE_DIR=""
  if [[ "$s" != state ]]; then
    if "verify_$s"; then gate_pass "$s"; else gate_fail "$s" "$VERIFY_MSG"; return 1; fi
  else ok "Settings and certificates restored."; fi
}

menu_backups() {
  local c files f i s n t
  while true; do
    title "Backups & restore"
    if backup_ready; then ok "Encryption ready · daily: $(state_get BKP_DAILY || true)${C_D}$( [[ -z "$(state_get BKP_DAILY)" ]] && echo off )${C_0} · keep $(backup_keep) · ownCloud user files: $( [[ "$(state_get BKP_OC_FILES)" == 1 ]] && echo included || echo not included )"
    else warn "Not set up yet: choose 1) first."; fi
    echo "    1) Set up encryption (create key pair)"
    echo "    2) Back up now (all installed components)"
    echo "    3) Daily automatic backups on / off"
    echo "    4) List backups"
    echo "    5) Restore a component"
    echo "    6) Settings: how many to keep · include ownCloud user files"
    echo "    0) Back"
    choose c 6
    case "$c" in
      1) backup_setup; pause ;;
      2) backup_all; pause ;;
      3) backup_ready || { warn "Set up encryption first."; pause; continue; }
         if [[ -n "$(state_get BKP_DAILY)" ]]; then yn "" "Turn daily backups OFF?" no && backup_schedule off
         else t="03:30"; ask t "" "Daily backup time (HH:MM)" "03:30" || { continue; }
              [[ "$t" =~ ^([01][0-9]|2[0-3]):[0-5][0-9]$ ]] || t="03:30"; backup_schedule on "$t"; fi; pause ;;
      4) ls -1t "$MS_BKP"/*.tar.gz.age 2>/dev/null | while read -r f; do printf '    %s  %s\n' "$(du -h "$f" | cut -f1)" "$(basename "$f")"; done; [[ -z "$(ls -A "$MS_BKP" 2>/dev/null)" ]] && echo "    (none)"; pause ;;
      5) mapfile -t files < <(ls -1t "$MS_BKP"/*.tar.gz.age 2>/dev/null)
         (( ${#files[@]} == 0 )) && { info "No backups yet."; pause; continue; }
         for i in "${!files[@]}"; do printf '    %d) %s\n' $((i+1)) "$(basename "${files[$i]}")"; done; echo "    0) Back"
         choose n "${#files[@]}" "Backup to restore"; (( n == 0 )) && continue
         f="${files[$((n-1))]}"; s="$(basename "$f" .tar.gz.age)"; s="${s##*-}"
         warn "This replaces the current ${STAGE_TITLE[$s]:-settings} with the backup."
         yn "" "Restore ${STAGE_TITLE[$s]:-settings} from $(basename "$f")?" no || continue
         restore_component "$s" "$f"; pause ;;
      6) n="$(backup_keep)"; ask n "" "Backups to keep per component" "$n" && [[ "$n" =~ ^[0-9]+$ ]] && (( n > 0 )) && state_set BKP_KEEP "$n"
         if yn "" "Include ownCloud user files in backups (can be large)?" no "database + config are always included"; then state_set BKP_OC_FILES 1; else state_set BKP_OC_FILES 0; fi; pause ;;
      0) return ;;
    esac
  done
}

# =============================================================================
#  HEALTH CHECK — after every install and from each component's menu
#  check → on failure: automatic fixes → check again → still failing: exact error
# =============================================================================
HC_FAIL=""; HC_BAD=0; HC_DETAIL=""; HC_QUIET=""; HC_BAD_CTRS=()

_hc() {   # _hc "label" check-function args…
  local label="$1"; shift; HC_DETAIL=""
  if "$@"; then
    [[ -n "$HC_QUIET" ]] || printf '    %s✔%s %-22s %s\n' "$C_G" "$C_0" "$label" "$HC_DETAIL"
    return 0
  fi
  [[ -n "$HC_QUIET" ]] || printf '    %s✖%s %-22s %s%s%s\n' "$C_R" "$C_0" "$label" "$C_Y" "$HC_DETAIL" "$C_0"
  [[ -z "$HC_FAIL" ]] && HC_FAIL="$label: $HC_DETAIL"
  HC_BAD=$((HC_BAD+1)); return 1
}

hc_docker() { docker_ok && { HC_DETAIL="running"; return 0; }; HC_DETAIL="Docker is not running"; return 1; }

hc_containers() {   # hc_containers comp expected-count
  local comp="$1" want="$2" n st rc started age bad=() total=0 up=0 now; now="$(date +%s)"
  HC_BAD_CTRS=()
  while read -r n; do
    [[ -z "$n" ]] && continue; total=$((total+1))
    read -r st rc started < <(docker inspect -f '{{.State.Status}} {{.RestartCount}} {{.State.StartedAt}}' "$n" 2>/dev/null)
    age=$(( now - $(date -d "${started:-now}" +%s 2>/dev/null || echo "$now") ))
    if [[ "$st" != running ]]; then
      bad+=("$n $st"); HC_BAD_CTRS+=("$n")
    elif (( ${rc:-0} >= 3 && age < 90 )); then
      bad+=("$n keeps restarting ($rc×)"); HC_BAD_CTRS+=("$n")
    else up=$((up+1)); fi
  done < <(docker ps -a --filter "label=com.docker.compose.project=ms-$comp" --format '{{.Names}}' 2>/dev/null | sort)
  if (( total == 0 )); then HC_DETAIL="no containers found"; return 1; fi
  if (( ${#bad[@]} )); then HC_DETAIL="$(IFS=,; echo "${bad[*]}" | sed 's/,/, /g')"; return 1; fi
  if (( up < want )); then HC_DETAIL="only $up of $want containers"; return 1; fi
  HC_DETAIL="$up/$total running"
}

hc_local_port() {   # the app itself answers on 127.0.0.1:port (no proxy in between)
  local code; code="$(curl -s --noproxy '*' -o /dev/null -w '%{http_code}' --max-time 10 "http://127.0.0.1:$1/" 2>/dev/null)"
  [[ -n "$code" && "$code" != 000 ]] && { HC_DETAIL="127.0.0.1:$1 answers (HTTP $code)"; return 0; }
  HC_DETAIL="nothing answers on 127.0.0.1:$1 — the app is not up"; return 1
}

hc_proxy() { verify_proxy; local r=$?; HC_DETAIL="$VERIFY_MSG"; return $r; }

hc_cert() {
  local days; days="$(cert_days_left "$1")"
  [[ -z "$days" ]] && { HC_DETAIL="no certificate for $1"; return 1; }
  (( days < 1 )) && { HC_DETAIL="certificate for $1 has expired"; return 1; }
  HC_DETAIL="valid, $days days left"
}

hc_https() {   # hc_https domain [path]
  local code; code="$(http_code "$1" "${2:-/}")"
  case "$code" in
    200) HC_DETAIL="https://$1 answers 200"; return 0 ;;
    502|504) HC_DETAIL="HTTP $code — the web proxy cannot reach the app" ;;
    000|"")  HC_DETAIL="no answer from https://$1" ;;
    *)       HC_DETAIL="https://$1 answers HTTP $code (expected 200)" ;;
  esac
  return 1
}

hc_lobby() {   # only when the lobby is switched on: module file present and loaded without error
  local f n; f="$(jitsi_lobby_file)"
  [[ -s "$f" ]] || { HC_DETAIL="lobby module file missing"; return 1; }
  n="$(docker ps -a --filter "label=com.docker.compose.project=ms-jitsi" --format '{{.Names}}' | grep prosody | head -n1)"
  if [[ -n "$n" ]] && docker logs --tail 400 "$n" 2>&1 | grep -F "$JITSI_LOBBY_MOD" | grep -qiE 'error|fail|not found'; then
    HC_DETAIL="prosody could not load the lobby module"; HC_BAD_CTRS+=("$n"); return 1
  fi
  HC_DETAIL="always on — a host admits each guest"
}
hc_jitsi_ports() {
  local p; p="$(jitsi_colibri_port)"
  [[ "$p" == 8080 ]] && { HC_DETAIL="bridge API on 127.0.0.1:8080 (reserved for ownCloud)"; return 1; }
  HC_DETAIL="web 8000 · bridge API $p"
}
hc_fw()      { ufw_has "$1" && { HC_DETAIL="rules present (ms:$1)"; return 0; }; HC_DETAIL="firewall rule missing"; return 1; }
hc_service() { local st; systemctl is-active --quiet "$1" && { HC_DETAIL="$1 active"; return 0; }; st="$(systemctl is-active "$1" 2>/dev/null)"; HC_DETAIL="$1 is ${st:-down}"; return 1; }
hc_port()    { port_busy "$1" "$2" && { HC_DETAIL="$1/$2 listening"; return 0; }; HC_DETAIL="nothing listens on $1/$2"; return 1; }
hc_ufw_on()  { ufw_active && { HC_DETAIL="on"; return 0; }; HC_DETAIL="the firewall is OFF"; return 1; }
hc_ssh_rule() { local sp; sp="$(ssh_port)"; ufw status | grep -qE "^$sp/tcp .*ALLOW" && { HC_DETAIL="SSH port $sp allowed"; return 0; }; HC_DETAIL="no rule allows SSH port $sp"; return 1; }
hc_ssh_listen() { local sp; sp="$(ssh_port)"; port_busy "$sp" tcp && { HC_DETAIL="listening on $sp"; return 0; }; HC_DETAIL="SSH is not listening on $sp"; return 1; }
hc_jail()    { f2b_jails | grep -qx "$1" && { HC_DETAIL="jail $1 active"; return 0; }; HC_DETAIL="jail $1 is not active"; return 1; }

hc_checks() {   # hc_checks comp → 0 when every check passes
  local c="$1" d; d="$(state_get "DOMAIN_$c")"; HC_FAIL=""; HC_BAD=0
  case "$c" in
    jitsi)
      _hc "Docker"            hc_docker
      _hc "Containers"        hc_containers jitsi 4
      _hc "Jitsi web (local)" hc_local_port 8000
      _hc "Internal ports"    hc_jitsi_ports
      _hc "Web proxy"         hc_proxy
      _hc "Certificate"       hc_cert "$d"
      _hc "Website"           hc_https "$d" /
      _hc "Firewall"          hc_fw jitsi
      if jitsi_lobby_on; then _hc "Lobby"             hc_lobby; fi ;;
    owncloud)
      _hc "Docker"            hc_docker
      _hc "Containers"        hc_containers owncloud 3
      _hc "ownCloud (local)"  hc_local_port 8080
      _hc "Web proxy"         hc_proxy
      _hc "Certificate"       hc_cert "$d"
      _hc "Website"           hc_https "$d" /status.php
      _hc "Firewall"          hc_fw web ;;
    openvpn)
      _hc "Service"           hc_service openvpn-server@server
      _hc "Port"              hc_port "$(state_get OVPN_PORT)" "$(state_get OVPN_PROTO)"
      _hc "Firewall"          hc_fw openvpn ;;
    wireguard)
      _hc "Interface"         hc_service "wg-quick@$(wg_nic)"
      _hc "Port"              hc_port "$(p="$(state_get WG_PORT)"; echo "${p:-51820}")" udp
      _hc "Firewall"          hc_fw wireguard ;;
    harden)
      _hc "Firewall (UFW)"    hc_ufw_on
      _hc "SSH rule"          hc_ssh_rule
      _hc "SSH"               hc_ssh_listen
      _hc "fail2ban"          hc_service fail2ban
      _hc "fail2ban SSH jail" hc_jail sshd ;;
  esac
  (( HC_BAD == 0 ))
}
hc_quiet() { local HC_QUIET=1; hc_checks "$1"; }

hc_unit() { case "$1" in openvpn) echo openvpn-server@server ;; wireguard) echo "wg-quick@$(wg_nic)" ;; harden) echo fail2ban ;; esac; }

health_fix() {   # known fixes, each only when its check failed; then wait for recovery
  local c="$1" d; d="$(state_get "DOMAIN_$c")"
  case "$c" in
    jitsi|owncloud)
      docker_ok || run "Starting Docker" systemctl restart docker
      [[ "$c" == jitsi ]] && jitsi_move_colibri
      if [[ "$c" == jitsi ]] && jitsi_new_layout \
         && [[ "$(stat -c %u "$MS_OPT/jitsi/cfg/storage/prosody" 2>/dev/null)" != "$JITSI_UID" || "$(stat -c %u "$MS_OPT/jitsi/cfg/storage/web" 2>/dev/null)" != "$JITSI_UID" ]]; then
        run "Fixing Jitsi folder permissions (containers run as uid $JITSI_UID)" jitsi_prepare_dirs
        run "Restarting Jitsi" compose jitsi up -d --force-recreate
      else
        [[ "$c" == jitsi ]] && jitsi_lobby_on && [[ ! -s "$(jitsi_lobby_file)" ]] && run "Re-writing the lobby module" jitsi_lobby_write
        run "Starting stopped containers" compose "$c" up -d
        (( ${#HC_BAD_CTRS[@]} )) && run "Restarting ${HC_BAD_CTRS[*]}" docker restart "${HC_BAD_CTRS[@]}"
      fi
      verify_proxy >/dev/null 2>&1 || run "Repairing the web proxy" nginx_reload
      [[ -n "$d" && -z "$(cert_days_left "$d")" ]] && ensure_cert "$d"
      hc_fw "$( [[ $c == owncloud ]] && echo web || echo "$c" )" || fw_reapply >/dev/null
      wait_until 150 "Waiting for ${STAGE_TITLE[$c]:-$c} to recover" hc_quiet "$c" || true ;;
    openvpn|wireguard)
      run "Restarting $(hc_unit "$c")" systemctl restart "$(hc_unit "$c")"
      ufw_has "$c" || fw_reapply >/dev/null
      wait_until 30 "Waiting for ${STAGE_TITLE[$c]:-$c} to recover" hc_quiet "$c" || true ;;
    harden)
      systemctl is-active --quiet fail2ban && f2b_jails | grep -qx sshd || run "Restarting fail2ban" systemctl restart fail2ban
      ufw_active || warn "The firewall is off: turn it on in Security › Firewall › 1) Firewall on/off."
      wait_until 20 "Waiting for hardening to recover" hc_quiet harden || true ;;
  esac
}

# error lines only, secrets masked, colour codes removed
hc_filter() {
  sed -E 's/\x1b\[[0-9;]*[A-Za-z]//g; s/((pass(word)?|secret|token|key)[a-z_]*[=:][[:space:]]*)[^[:space:],;]+/\1•••/Ig' \
    | grep -iE 'fatal|error|emerg|crit|denied|not writable|failed|panic|exception|cannot|unable|refused|no space|not found|permission' \
    | grep -viE 'error_log|errorlog|loglevel|log_level' | awk '!seen[$0]++' || true
}
hc_mask() { sed -E 's/\x1b\[[0-9;]*[A-Za-z]//g; s/((pass(word)?|secret|token|key)[a-z_]*[=:][[:space:]]*)[^[:space:],;]+/\1•••/Ig'; }

hc_explain() {   # plain-language meaning of well-known errors
  local t="$1"
  case "$t" in
    *"not writable by the container user"*|*"Permission denied"*) echo "A data folder is not writable by the app inside the container (folder owner/permissions)." ;;
    *"Address family not supported"*)  echo "The app tries to use IPv6, which Docker here does not provide." ;;
    *"address already in use"*|*"Address already in use"*) echo "Another program already uses a port this app needs (Tools › Server report shows who)." ;;
    *"no space left"*|*"No space left"*) echo "The disk is full: Tools › Clean up disk." ;;
    *"Connection refused"*|*"connect() failed (111"*) echo "The web proxy reached the server, but the app is not accepting connections yet." ;;
    *"certificate"*|*"SSL"*)            echo "A certificate problem: Certificates › Renew, or reinstall the component." ;;
    *"pull access denied"*|*"manifest unknown"*|*"TLS handshake timeout"*) echo "Docker could not download an image (network or registry problem)." ;;
    *"OOM"*|*"out of memory"*|*"Killed"*) echo "The server ran out of memory." ;;
    *) return 1 ;;
  esac
}

health_errors() {   # print the exact errors behind the failed check
  local c="$1" d n st code lines all="" f u; d="$(state_get "DOMAIN_$c")"
  echo; printf '  %s%sExact error%s\n' "$C_R" "$C_BOLD" "$C_0"
  printf '    %sFailed check:%s %s\n' "$C_Y" "$C_0" "$HC_FAIL"
  case "$c" in
    jitsi|owncloud)
      local ctrs=("${HC_BAD_CTRS[@]}")
      if (( ${#ctrs[@]} == 0 )); then
        if [[ "$c" == jitsi ]]; then mapfile -t ctrs < <(docker ps -a --format '{{.Names}}' --filter "label=com.docker.compose.project=ms-jitsi" | grep -E 'web|prosody')
        else mapfile -t ctrs < <(docker ps -a --format '{{.Names}}' --filter "label=com.docker.compose.project=ms-owncloud" | grep -E 'owncloud'); fi
      fi
      for n in "${ctrs[@]}"; do
        read -r st code < <(docker inspect -f '{{.State.Status}} {{.State.ExitCode}}' "$n" 2>/dev/null)
        printf '    %s── %s%s  (%s, exit code %s)\n' "$C_W" "$n" "$C_0" "${st:-missing}" "${code:-?}"
        lines="$(docker logs --tail 300 "$n" 2>&1 | hc_filter | tail -n 8)"
        [[ -z "$lines" ]] && lines="$(docker logs --tail 6 "$n" 2>&1 | hc_mask)"
        [[ -n "$lines" ]] && sed 's/^/       /' <<<"$lines"; all+="$lines"$'\n'
      done
      if ! nginx -t >/dev/null 2>&1; then
        lines="$(nginx -t 2>&1 | grep -E 'emerg|error' | tail -n 3)"; printf '    %s── nginx -t%s\n' "$C_W" "$C_0"; sed 's/^/       /' <<<"$lines"; all+="$lines"$'\n'
      fi
      if [[ -n "$d" && -f /var/log/nginx/error.log ]]; then
        lines="$(grep -F "$d" /var/log/nginx/error.log 2>/dev/null | tail -n 2 | cut -c1-220)"
        [[ -n "$lines" ]] && { printf '    %s── web proxy log%s\n' "$C_W" "$C_0"; sed 's/^/       /' <<<"$lines"; all+="$lines"$'\n'; }
      fi ;;
    openvpn|wireguard|harden)
      u="$(hc_unit "$c")"
      printf '    %s── %s%s\n' "$C_W" "$u" "$C_0"
      lines="$(journalctl -u "$u" -n 120 --no-pager -o cat 2>/dev/null | hc_filter | tail -n 8)"
      [[ -z "$lines" ]] && lines="$(journalctl -u "$u" -n 6 --no-pager -o cat 2>/dev/null | hc_mask)"
      sed 's/^/       /' <<<"${lines:-(no log lines)}"; all+="$lines"$'\n' ;;
  esac
  log "HEALTH FAIL $c: $HC_FAIL"
  if f="$(hc_explain "$all$HC_FAIL")"; then printf '    %sWhat it means:%s %s\n' "$C_C" "$C_0" "$f"; fi
  printf '    %sNext:%s fix the cause above, then run Health check again from the %s menu (Logs has the full log).\n' "$C_C" "$C_0" "${STAGE_TITLE[$c]:-$c}"
}

health_check() {   # health_check comp → 0 healthy (possibly after an automatic fix)
  local c="$1" t="${STAGE_TITLE[$1]:-$1}"
  echo; printf '  %sHealth check · %s%s\n' "$C_BOLD" "$t" "$C_0"
  if hc_checks "$c"; then ok "$t is healthy."; log "HEALTH OK $c"; return 0; fi
  echo; info "Troubleshooting automatically…"
  health_fix "$c"
  echo "  Checking again:"
  if hc_checks "$c"; then ok "$t is healthy (fixed automatically)."; log "HEALTH FIXED $c"; return 0; fi
  health_errors "$c"
  return 1
}
health_menu_item() {   # used by the component menus
  app_installed "$1" || [[ "$1" == harden ]] || { warn "Not installed."; return; }
  health_check "$1"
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
    wireguard) echo "journal|wg-quick@$(wg_nic)|WireGuard interface"; echo "file|$MS_OPT/wg/wireguard-install.log|WireGuard installer" ;;
    openvpn)  echo "journal|openvpn-server@server|OpenVPN service"; echo "file|/var/log/openvpn/status.log|OpenVPN connected clients"; echo "file|$MS_OPT/openvpn/openvpn-install.log|OpenVPN installer" ;;
    nginx)    local f; for f in /var/log/nginx/ms-*.error.log /var/log/nginx/error.log; do [[ -f "$f" ]] && echo "file|$f|$(basename "$f")"; done ;;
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
    echo; for i in "${!srcs[@]}"; do printf '    %d) %s\n' $((i+1)) "${srcs[$i]##*|}"; done; echo "    0) Back"
    choose c "${#srcs[@]}" "Which log"; (( c == 0 )) && return
    line="${srcs[$((c-1))]}"
  fi
  IFS='|' read -r kind tgt _ <<<"$line"
  echo "    1) View the last lines $STAR"
  echo "    2) Follow live (Ctrl+C returns here)"
  echo "    0) Back"
  choose mode 2
  case "$mode" in
    1) n="$LOG_LINES"; ask n "" "How many lines" "$LOG_LINES" || return; [[ "$n" =~ ^[0-9]+$ ]] || n=$LOG_LINES
       log_show "$kind" "$tgt" view "$n" ;;
    2) log_show "$kind" "$tgt" follow ;;
  esac
}

# log_search → one word or IP across every log (files, journal, containers)
log_search() {
  local term days f s out
  ask term "" "Search for (text or IP, case-insensitive)" || return; [[ -z "$term" ]] && return
  days=3; [[ "$days" =~ ^[0-9]+$ ]] || days=3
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
    title "Logs (kept 3 days · no visitor access logs)"
    cat <<'EOF'
    1) master_script (every run of this script)    7) fail2ban (bans / unbans)
    2) Jitsi Meet containers                       8) UFW firewall + Docker blocks
    3) ownCloud containers + owncloud.log          9) SSH logins
    4) OpenVPN service + connected clients        10) Certificates (certbot)
    5) WireGuard interface + installer            11) Security updates
    6) Nginx errors (per site)                    12) Search all logs for a word or IP
    0) Back
EOF
    choose c 12
    case "$c" in
      1) log_pick script ;;  2) log_pick jitsi ;;  3) log_pick owncloud ;;  4) log_pick openvpn ;;
      5) log_pick wireguard ;; 6) log_pick nginx ;; 7) log_pick fail2ban ;; 8) log_pick ufw ;;
      9) log_pick ssh ;;    10) log_pick certs ;; 11) log_pick updates ;; 12) log_search ;;
      0) return ;;
    esac
  done
}

# =============================================================================
#  TOOLS — report, cleanup, self-healing, upgrade check, answers file, wipe traces
# =============================================================================
server_report() {   # screen only; nothing is written to disk
  local s d
  title "Server report  ($(date '+%F %H:%M'))"
  local pip; pip="$(public_ip)"
  printf '  Ubuntu %s · public IP %s · SSH port %s\n' "$(os_version)" "${pip:-not set yet}" "$(ssh_port)"
  echo
  for s in "${APPS[@]}"; do
    app_installed "$s" || { printf '  %-10s not installed\n' "${STAGE_TITLE[$s]}"; continue; }
    d="$(state_get "DOMAIN_$s")"
    printf '  %s%-10s%s ' "$C_BOLD" "${STAGE_TITLE[$s]}" "$C_0"
    if "verify_$s"; then printf '%s✅%s %s\n' "$C_G" "$C_0" "$VERIFY_MSG"; else printf '%s⚠%s  %s\n' "$C_Y" "$C_0" "$VERIFY_MSG"; fi
    [[ -n "$d" ]] && printf '             URL https://%s · certificate %s days\n' "$d" "$(cert_days_left "$d")"
    printf '             ports %s\n' "$(state_get "PORT_$s")"
    case "$s" in
      jitsi)     printf '             users %s · files %s\n' "$(find "$(jitsi_accounts_dir)" -name '*.dat' 2>/dev/null | wc -l)" "$MS_OPT/jitsi" ;;
      owncloud)  printf '             users %s · files %s\n' "$(occ user:list 2>/dev/null | grep -c '^  - ')" "$MS_OPT/owncloud (data in Docker volume ms-owncloud_files)" ;;
      openvpn)   printf '             client profiles %s\n' "$MS_OVPN_CLIENTS" ;;
      wireguard) printf '             client configs %s\n' "$MS_WG_CLIENTS" ;;
    esac
  done
  echo
  printf '  Firewall: %s · rules: %s\n' "$(ufw_active && echo on || echo off)" "$(ufw show added 2>/dev/null | grep -c "'ms:")"
  printf '  fail2ban: %s\n' "$(f2b_summary)"
  printf '  Backups: %s · %s file(s) in %s\n' "$(backup_ready && echo 'encrypted' || echo 'not set up')" "$(ls -1 "$MS_BKP"/*.age 2>/dev/null | wc -l)" "$MS_BKP"
  printf '  Self-healing: %s · alerts: %s\n' "$( [[ "$(state_get HEAL)" == 1 ]] && echo on || echo off)" "$(alerts_count)"
  printf '  Disk free on /: %s\n' "$(df -h --output=avail / | tail -n1 | tr -d ' ')"
}

cleanup_menu() {
  local c
  title "Disk usage & Docker cleanup"
  df -h / | sed 's/^/  /'
  docker_ok && { echo; docker system df 2>/dev/null | sed 's/^/  /'; }
  echo
  echo "    1) Remove unused Docker images (not used by any container)"
  echo "    2) Remove stopped containers and build cache"
  echo "    3) Remove old package files (apt clean / autoremove)"
  echo "    0) Back"
  choose c 3
  case "$c" in
    1) docker_ok && run "Removing unused images" docker image prune -a -f ;;
    2) docker_ok && { run "Removing stopped containers" docker container prune -f; run "Removing build cache" docker builder prune -f; } ;;
    3) run "Cleaning package files" bash -c 'apt-get -y -q autoremove && apt-get -q clean' ;;
  esac
}

# ---- self-healing (systemd timer runs: master_script.sh --heal every 5 min) --
heal_once() {   # restarts what stopped; raises local alerts; nothing leaves the server
  local s d days banned today; today="$(date +%F)"
  _once() { grep -qF "$today" "$MS_ALERTS" 2>/dev/null && grep -F "$today" "$MS_ALERTS" | grep -qF "$1" && return 0; alert "$1"; }
  if [[ -f /etc/nginx/sites-available/ms-00-default.conf ]] && ! systemctl is-active --quiet nginx; then
    if systemctl restart nginx >>"$MS_LOG" 2>&1; then log "HEAL  restarted nginx"; else _once "Web proxy (nginx) is down and could not be restarted"; fi
  fi
  if gate_ok base && ! docker_ok; then systemctl restart docker >>"$MS_LOG" 2>&1 && log "HEAL  restarted docker"; fi
  for s in "${APPS[@]}"; do
    app_installed "$s" || continue
    "verify_$s" && continue
    case "$s" in
      jitsi|owncloud) compose "$s" up -d >>"$MS_LOG" 2>&1 ;;
      openvpn)        systemctl restart openvpn-server@server >>"$MS_LOG" 2>&1 ;;
      wireguard)      systemctl restart "wg-quick@$(wg_nic)" >>"$MS_LOG" 2>&1 ;;
    esac
    local i=0; until "verify_$s" || (( i >= 150 )); do sleep 10; i=$((i+10)); done   # slow starters (ownCloud) get up to 2.5 min
    if "verify_$s"; then log "HEAL  restarted $s"; _once "${STAGE_TITLE[$s]} had stopped and was restarted"
    else _once "${STAGE_TITLE[$s]} is down: $VERIFY_MSG"; fi
  done
  for s in "${WEB_APPS[@]}"; do
    d="$(state_get "DOMAIN_$s")"; [[ -z "$d" ]] && continue
    days="$(cert_days_left "$d")"; [[ -n "$days" ]] && (( days < 14 )) && _once "Certificate for $d expires in $days days"
  done
  if command -v fail2ban-client >/dev/null; then
    banned=0; for s in $(f2b_jails); do banned=$(( banned + $(fail2ban-client status "$s" 2>/dev/null | sed -n 's/.*Currently banned:[[:space:]]*//p' | tr -dc '0-9' || echo 0) )); done
    (( banned > 50 )) && _once "Ban storm: $banned IPs currently banned"
  fi
  return 0
}
heal_schedule() {   # heal_schedule on|off
  if [[ "$1" == on ]]; then
    install_self
    printf '[Unit]\nDescription=master_script self-healing check\n[Service]\nType=oneshot\nExecStart=/usr/bin/env bash %s --heal\n' "$MS_SELF" >/etc/systemd/system/ms-heal.service
    printf '[Unit]\nDescription=master_script self-healing every 5 minutes\n[Timer]\nOnBootSec=3min\nOnUnitActiveSec=5min\n[Install]\nWantedBy=timers.target\n' >/etc/systemd/system/ms-heal.timer
    systemctl daemon-reload; systemctl enable --now ms-heal.timer >>"$MS_LOG" 2>&1
    motd_install; state_set HEAL 1; ok "Self-healing on (every 5 minutes)."
  else
    systemctl disable --now ms-heal.timer >>"$MS_LOG" 2>&1
    rm -f /etc/systemd/system/ms-heal.timer /etc/systemd/system/ms-heal.service; systemctl daemon-reload 2>/dev/null
    state_set HEAL 0; ok "Self-healing off."
  fi
}
motd_install() {   # local alerts shown when you log in over SSH
  [[ -d /etc/update-motd.d ]] || return 0
  cat >/etc/update-motd.d/99-master-script <<EOF
#!/bin/sh
# managed by master_script — local alerts only
f="$MS_ALERTS"
[ -s "\$f" ] || exit 0
echo ""
echo " master_script: \$(wc -l <"\$f") alert(s) — run: sudo bash master_script.sh (Tools › Alerts)"
tail -n 3 "\$f" | sed 's/^/   /'
EOF
  chmod 755 /etc/update-motd.d/99-master-script
}
alerts_menu() {
  local c
  title "Alerts (local only)"
  if [[ -s "$MS_ALERTS" ]]; then tail -n 30 "$MS_ALERTS" | sed 's/^/  /'; else echo "  No alerts."; fi
  echo; echo "    1) Clear all alerts"; echo "    0) Back"
  choose c 1; [[ "$c" == 1 ]] && { : >"$MS_ALERTS"; ok "Alerts cleared."; }
}

upgrade_check() {
  title "Upgrade check"
  info "Looking up the newest upstream versions…"
  local j o
  j="$(latest_gh_tag jitsi/docker-jitsi-meet '^stable-[0-9]+(-[0-9]+)?$')"; o="$(latest_oc_tag)"
  printf '  %-10s installed/pinned %-16s newest %s\n' "Jitsi" "$(cat "$MS_OPT/jitsi/.ms-release" 2>/dev/null || echo "$PIN_JITSI")" "${j:-?}"
  printf '  %-10s installed/pinned %-16s newest %s\n' "ownCloud" "$(get_env "$MS_OPT/owncloud/.env" OWNCLOUD_VERSION || echo "$PIN_OWNCLOUD")" "${o:-?}"
  printf '  %-10s %s\n' "OpenVPN" "server software updates come with automatic security updates"
  printf '  %-10s %s\n' "WireGuard" "kernel module + tools update with automatic security updates"
  echo; echo "  To move to a newer version: open the component › 7) Upgrade (takes a backup first)."
}

export_answers() {
  local f="/root/master_script.answers" s
  ask f "" "Save answers file to" "$f" || return 0
  {
    echo "# master_script answers file — use: sudo bash master_script.sh --config $f"
    echo "# Passwords are NOT included; they are asked (or generated) when missing."
    printf 'COMPONENTS="%s"\n' "$(for s in "${APPS[@]}"; do app_installed "$s" && printf '%s ' "$s"; done)"
    printf 'SECURE=%s\n' "$(gate_ok harden && echo yes || echo no)"
    printf 'LE_EMAIL=%s\n' "$(state_get LE_EMAIL)"
    printf 'JITSI_DOMAIN=%s\nJITSI_PORT=%s\nJITSI_ADMIN=admin\nJITSI_GUESTS=%s\nJITSI_LOBBY=%s\n' "$(state_get DOMAIN_jitsi)" "$(state_get JITSI_JVB_PORT)" "$(get_env "$MS_OPT/jitsi/.env" ENABLE_GUESTS)" "$(jitsi_lobby_on && echo 1 || echo 0)"
    printf 'OWNCLOUD_DOMAIN=%s\nOWNCLOUD_ADMIN=%s\nOWNCLOUD_MAX_UPLOAD=%s\nOWNCLOUD_TOTP=yes\n' "$(state_get DOMAIN_owncloud)" "$(get_env "$MS_OPT/owncloud/.env" ADMIN_USERNAME)" "$(state_get OC_MAX_UPLOAD)"
    printf 'OPENVPN_PROTOCOL=%s\nOPENVPN_PORT=%s\nOPENVPN_DNS=cloudflare\nOPENVPN_CLIENT=client1\nOPENVPN_CLIENT_PASSWORD=no\n' "$(state_get OVPN_PROTO)" "$(state_get OVPN_PORT)"
    printf 'WIREGUARD_PORT=%s\nWIREGUARD_DNS=cloudflare\nWIREGUARD_CLIENT=client1\n' "$(state_get WG_PORT)"
  } >"$f"; chmod 600 "$f"
  ok "Saved $f (no passwords). It contains your domains — keep it private."
}

wipe_traces() {
  title "Wipe traces"
  cat <<EOF
  Removes:  the script's log ($MS_LOG*) and erase report
            root's saved shell history (/root/.bash_history)
            temporary files left by this script
            all backups except the newest one per component
  Keeps:    every installed component, its settings, firewall rules and certificates
EOF
  echo
  local a f; read -r -p "  Type WIPE to confirm (anything else cancels): " a || true
  [[ "$a" == WIPE ]] || { ok "Cancelled — nothing removed."; return; }
  rm -f "$MS_LOG".* /var/log/master_script.erase.log 2>/dev/null; : >"$MS_LOG"
  : >/root/.bash_history 2>/dev/null; rm -rf /dev/shm/ms-bkp.* /dev/shm/ms-restore.* 2>/dev/null
  for f in jitsi owncloud openvpn wireguard state; do ls -1t "$MS_BKP"/*-"$f".tar.gz.age 2>/dev/null | tail -n +2 | xargs -r rm -f; done
  if yn "" "Also clear the system journal (all services, not only this script)?" no "other services' logs are cleared too"; then
    journalctl --rotate >/dev/null 2>&1; journalctl --vacuum-time=1s >/dev/null 2>&1; ok "System journal cleared."
  fi
  ok "Traces wiped. Also run ${C_W}history -c${C_0} in your own shell to clear this session's history in memory."
}

menu_tools() {
  local c
  while true; do
    title "Tools"
    echo "    1) Server report (screen only)"
    echo "    2) Disk usage & Docker cleanup"
    echo "    3) Self-healing: $( [[ "$(state_get HEAL)" == 1 ]] && echo "on — turn off" || echo "off — turn on $STAR")"
    echo "    4) Upgrade check"
    echo "    5) Export answers file (no passwords)"
    echo "    6) Wipe traces"
    echo "    7) Alerts ($(alerts_count))"
    echo "    0) Back"
    choose c 7
    case "$c" in
      1) server_report; pause ;;
      2) cleanup_menu; pause ;;
      3) if [[ "$(state_get HEAL)" == 1 ]]; then heal_schedule off; else heal_schedule on; fi; pause ;;
      4) upgrade_check; pause ;;
      5) export_answers; pause ;;
      6) wipe_traces; pause ;;
      7) alerts_menu; pause ;;
      0) return ;;
    esac
  done
}

# =============================================================================
#  STATUS
# =============================================================================
ST=""; SMSG=""
comp_status() {   # sets ST (ok|warn|fail|none|info) and SMSG
  local s="$1" d days
  ST=none; SMSG="not installed"
  case "$s" in
    harden)
      if gate_ok harden; then if verify_harden; then ST=ok; else ST=fail; fi; SMSG="$VERIFY_MSG"
      else ST=warn; SMSG="not secured yet"; fi ;;
    jitsi|owncloud|openvpn|wireguard)
      if [[ "$s" == wireguard ]] && legacy_wg_easy; then ST=warn; SMSG="old wg-easy found — open to replace it"; return; fi
      if app_installed "$s"; then
        if "verify_$s"; then ST=ok; else ST=fail; fi; SMSG="$VERIFY_MSG"
        d="$(state_get "DOMAIN_$s")"
        if [[ "$ST" == ok && -n "$d" ]]; then
          days="$(cert_days_left "$d")"
          if [[ -z "$days" ]]; then ST=warn; SMSG="$SMSG · no certificate"
          elif (( days < 15 )); then ST=warn; SMSG="$SMSG · certificate expires in $days days"; fi
        fi
      fi ;;
  esac
}
status_icon() {
  case "$ST" in
    ok) printf '%s✅%s' "$C_G" "$C_0" ;; warn) printf '%s⚠ %s' "$C_Y" "$C_0" ;;
    fail) printf '%s⚠ %s' "$C_Y" "$C_0"; SMSG="DEGRADED: $SMSG" ;; *) printf '%s❌%s' "$C_R" "$C_0" ;;
  esac
}
menu_line() {   # menu_line N comp
  comp_status "$2"
  local icon; icon="$(status_icon)"; [[ "$ST" == fail ]] && SMSG="DEGRADED: $SMSG"
  printf '   %s) %-15s %s %s%s%s\n' "$1" "${STAGE_TITLE[$2]}" "$icon" "$C_D" "$SMSG" "$C_0"
}
header() {
  local host head; host="$(hostname -f 2>/dev/null || hostname)"
  head="$(printf 'MASTER SCRIPT v%s | Ubuntu %s | %s' "$MS_VERSION" "$(os_version)" "$host")"
  echo
  printf '%s╔══════════════════════════════════════════════════════════════╗%s\n' "$C_B" "$C_0"
  printf '%s║%s  %s%-60.60s%s%s║%s\n' "$C_B" "$C_0" "$C_BOLD$C_W" "$head" "$C_0" "$C_B" "$C_0"
  printf '%s╚══════════════════════════════════════════════════════════════╝%s\n' "$C_B" "$C_0"
}
# ---- banned IPs: one line per IP with every jail it is banned in ----
f2b_banned() {   # → "ip jail1,jail2" lines, sorted
  local j ip; local -A m=()
  for j in $(f2b_jails); do
    for ip in $(fail2ban-client status "$j" 2>/dev/null | sed -n 's/.*Banned IP list:[[:space:]]*//p'); do m[$ip]+="${m[$ip]:+,}$j"; done
  done
  for ip in "${!m[@]}"; do printf '%s %s\n' "$ip" "${m[$ip]}"; done | sort -V
}
f2b_ban_since() {   # f2b_ban_since ip jail → "HH:MM" (or date) the ban started, when fail2ban can tell
  local t; t="$(fail2ban-client get "$2" banip --with-time 2>/dev/null | awk -v ip="$1" '$1==ip {print $2" "$3; exit}')"
  [[ -z "$t" ]] && return 0
  if [[ "${t%% *}" == "$(date +%F)" ]]; then echo "${t:11:5}"; else echo "${t:5:11}"; fi
}
f2b_banned_rows() {   # prints the numbered (or plain with "-") table; sets F2B_ROWS
  local n=0 ip jails since me mark; me="$(my_ip)"
  mapfile -t F2B_ROWS < <(f2b_banned)
  for row in "${F2B_ROWS[@]}"; do
    n=$((n+1)); ip="${row%% *}"; jails="${row#* }"; since="$(f2b_ban_since "$ip" "${jails%%,*}")"
    mark=""; [[ -n "$me" && "$ip" == "$me" ]] && mark=" ${C_Y}← you${C_0}"
    if [[ "${1:-}" == plain ]]; then printf '     %-18s %-28s %s%s\n' "$ip" "$jails" "${since:+banned $since}" "$mark"
    else printf '    %2d) %-18s %-28s %s%s\n' "$n" "$ip" "$jails" "${since:+banned $since}" "$mark"; fi
  done
}
f2b_banned_list() {
  local rows; title "fail2ban › Banned IPs"
  f2b_banned_rows plain >"${MS_TMP:-/tmp}/.ms-f2b.$$" ; rows=${#F2B_ROWS[@]}
  if (( rows == 0 )); then ok "No IP is banned right now."; rm -f "${MS_TMP:-/tmp}/.ms-f2b.$$"; return; fi
  printf '  %sBanned now: %d IP(s)%s\n     %-18s %-28s %s\n' "$C_BOLD" "$rows" "$C_0" "IP" "JAILS" "SINCE"
  cat "${MS_TMP:-/tmp}/.ms-f2b.$$"; rm -f "${MS_TMP:-/tmp}/.ms-f2b.$$"
  echo; info "To unban one: fail2ban › 3) Unban an IP"
}
f2b_whitelist_add() {   # f2b_whitelist_add ip → never banned again
  local ips; ips="$(state_get F2B_IGNORE)"
  state_set F2B_IGNORE "$(echo "$ips $1" | xargs -n1 | sort -u | xargs)"; f2b_write_ignore
  run "Whitelisting $1 (reloading fail2ban)" f2b_reload
}
f2b_unban_one() {   # f2b_unban_one ip [jails]
  run "Unbanning $1${2:+ from $2}" fail2ban-client unban "$1" || return 1
  yn "" "Also whitelist $1 so it is never banned again?" no "only for addresses you trust" && f2b_whitelist_add "$1"
  return 0
}
f2b_unban_menu() {
  local c n ip
  while true; do
    title "fail2ban › Unban an IP"
    f2b_banned_rows >"${MS_TMP:-/tmp}/.ms-f2b.$$"; n=${#F2B_ROWS[@]}
    if (( n == 0 )); then
      ok "No IP is banned right now."; echo
      echo "    1) Type an IP anyway"; echo "    0) Back"; rm -f "${MS_TMP:-/tmp}/.ms-f2b.$$"
      choose c 1; (( c == 0 )) && return
      ask ip "" "IP to unban" || continue; valid_ipcidr "$ip" || { warn "Invalid IP."; pause; continue; }
      f2b_unban_one "$ip"; pause; continue
    fi
    printf '  %sBanned now: %d IP(s)%s\n' "$C_BOLD" "$n" "$C_0"
    cat "${MS_TMP:-/tmp}/.ms-f2b.$$"; rm -f "${MS_TMP:-/tmp}/.ms-f2b.$$"
    printf '    %2d) Unban ALL %d\n' $((n+1)) "$n"
    printf '    %2d) Type an IP that is not listed\n' $((n+2))
    echo "     0) Back"
    choose c $((n+2)) "Unban which"
    if (( c == 0 )); then return
    elif (( c <= n )); then ip="${F2B_ROWS[$((c-1))]}"; f2b_unban_one "${ip%% *}" "${ip#* }"; pause
    elif (( c == n+1 )); then
      yn "" "Unban all $n IP(s) from every jail?" no && run "Unbanning all $n IP(s)" fail2ban-client unban --all; pause
    else
      ask ip "" "IP to unban" || continue; valid_ipcidr "$ip" || { warn "Invalid IP."; pause; continue; }
      f2b_unban_one "$ip"; pause
    fi
  done
}

f2b_summary() {
  if ! command -v fail2ban-client >/dev/null; then echo "${C_D}not installed (installs when you open it)${C_0}"
  elif ! fail2ban-client ping >/dev/null 2>&1; then echo "${C_Y}⚠ ${C_0}${C_D}installed, not running${C_0}"
  else echo "${C_G}✅${C_0} ${C_D}$(f2b_jails | wc -l) jail(s)${C_0}"; fi
}
shared_line() {
  local dk px
  if docker_ok; then dk="${C_G}✅${C_0}"; elif gate_ok base; then dk="${C_Y}⚠${C_0}"; else dk="➖"; fi
  if [[ -f /etc/nginx/sites-available/ms-00-default.conf ]]; then
    if systemctl is-active --quiet nginx 2>/dev/null; then px="${C_G}✅${C_0}"; else px="${C_Y}⚠${C_0}"; fi
  else px="➖"; fi
  printf '  %sShared parts:%s Docker %s · Web proxy %s   %s(installed automatically when needed)%s\n' "$C_D" "$C_0" "$dk" "$px" "$C_D" "$C_0"
  (( $(alerts_count) > 0 )) && printf '  %s⚠ %s alert(s) — Tools › 7) Alerts%s\n' "$C_Y" "$(alerts_count)" "$C_0"
  return 0
}

# =============================================================================
#  RUN A GUIDED INSTALL (retry / log / roll back)
# =============================================================================
run_stage() {
  local s="$1" c
  running_note "Installing ${STAGE_TITLE[$s]}"
  while true; do
    if "stage_$s"; then running_note "menu"; return 0; fi
    [[ -n "${MS_UNATTENDED:-}" ]] && { running_note "menu"; return 1; }
    [[ "$s" == harden ]] && { PICK_ZERO="Back"; pick c "" "What now?" "Retry $STAR" "View the log"; case "$c" in 1) continue ;; 2) view_log; continue ;; *) running_note "menu"; return 1 ;; esac; }
    echo
    PICK_ZERO="Back — roll back this install (removes what it added)"
    pick c "" "What now?" "Retry $STAR" "View the log" "Keep it as it is and go back (resume later)"
    case "$c" in
      1) continue ;;
      2) view_log ;;
      3) running_note "menu"; return 1 ;;
      *) rollback_comp "$s"; running_note "menu"; return 1 ;;
    esac
  done
}
view_log() { if command -v less >/dev/null && [[ -t 1 ]]; then less -R +G "$MS_LOG"; else tail -n 80 "$MS_LOG"; pause; fi; }

# =============================================================================
#  UNINSTALL ONE COMPONENT (shows what is kept because others still use it)
# =============================================================================
uninstall_flow() {
  local s="$1" dd=0 line pp other
  title "Uninstall ${STAGE_TITLE[$s]}"
  echo "  Will be removed: its containers/service, its Nginx site, its check status$( [[ -f "$F2B_DIR/ms-$s.conf" ]] && echo ", its fail2ban jail")."
  echo "  Firewall rules:"
  while IFS= read -r line; do
    [[ -z "$line" ]] && continue; pp="$(spec_port "$line")"
    if [[ -n "$pp" ]] && port_used_by_other "$s" "${pp%/*}" "${pp#*/}"; then
      other="$(grep -E "^PORT_[a-z]+=.*\b${pp%/*}/${pp#*/}\b" "$MS_STATE" | grep -v "^PORT_$s=" | sed -E 's/^PORT_([a-z]+)=.*/\1/' | head -n1)"
      echo "    ${pp}  → KEPT, still used by ${STAGE_TITLE[$other]:-$other}"
    else echo "    ${pp:-${line#ufw }}  → will be removed"; fi
  done < <(ufw_specs "$s")
  if [[ "$s" == jitsi || "$s" == owncloud ]]; then
    if (( $(web_apps_installed) > 1 )); then echo "    80/443  → KEPT, still used by another web component"
    else echo "    80/443  → will be closed (no other web component)"; fi
  fi
  echo "  Docker, the web proxy, fail2ban and every other component stay as they are."
  echo
  PICK_ZERO="Back (cancel)"
  pick dd "" "Its data (users, files, VPN profiles):" "Keep the data $STAR — reinstall picks it up" "Delete the data (cannot be undone)"
  (( dd == 0 )) && return
  confirm_name "$s" || return
  uninstall_component "$s" "$(( dd == 2 ? 1 : 0 ))"
  ok "${STAGE_TITLE[$s]} removed."
  echo; info "Re-checking the other components:"
  local c n=1; for c in "${APPS[@]}"; do [[ "$c" == "$s" ]] && { n=$((n+1)); continue; }; menu_line "$n" "$c"; n=$((n+1)); done
}

# =============================================================================
#  COMPONENT MENUS
# =============================================================================
comp_header() { title "$1"; comp_status "$2"; printf '  %s %s\n\n' "$(status_icon)" "$SMSG"; local fw; fw="$(ufw_specs "$2" | sed "s/^ufw //; s/ comment 'ms:.*'//" | tr '\n' ';' | sed 's/;$//; s/;/ · /g')"; [[ -n "$fw" ]] && printf '  %sFirewall: %s%s\n\n' "$C_D" "$fw" "$C_0"; return 0; }
not_installed_menu() {   # not_installed_menu comp "description" → 0 if installed now
  local c
  title "${STAGE_TITLE[$1]} — not installed"
  echo "    $2"; echo
  echo "    1) Install"
  echo "    0) Back"
  choose c 1
  [[ "$c" == 1 ]] && { run_stage "$1"; pause; }
  return 1
}

menu_jitsi() {
  local c u p dir="$MS_OPT/jitsi"
  app_installed jitsi || { not_installed_menu jitsi "Video meetings · needs a subdomain (e.g. meet.) · opens UDP 10000"; return; }
  while true; do
    comp_header "Jitsi Meet › $(state_get DOMAIN_jitsi)" jitsi
    cat <<EOF
    1) Add user             4) List users                      7) Upgrade to a newer version
    2) Delete user          5) Guests & lobby                   8) Logs
    3) Change password      6) Restart / Stop / Start / Status  9) Uninstall
                                                              10) Health check
    0) Back
EOF
    choose c 10
    case "$c" in
      1) ask u "" "New username" || continue; valid_user "$u" || { warn "Letters, digits, . _ - only."; pause; continue; }
         ask_secret p "" "Password for $u"; run "Creating $u" jitsi_user_add "$u" "$p"; pause ;;
      2) jitsi_list_users; ask u "" "Username to delete" || continue; confirm_name "$u" && run "Deleting $u" jitsi_user_del "$u"; pause ;;
      3) jitsi_list_users; ask u "" "Username" || continue; ask_secret p "" "New password for $u"; run "Changing password for $u" jitsi_user_pass "$u" "$p"; pause ;;
      4) jitsi_list_users; pause ;;
      5) jitsi_guests_menu ;;
      6) service_menu jitsi; pause ;;
      7) jitsi_upgrade; pause ;;
      8) log_pick jitsi ;;
      9) uninstall_flow jitsi; pause; app_installed jitsi || return ;;
      10) health_menu_item jitsi; pause ;;
      0) return ;;
    esac
  done
}
jitsi_guests_menu() {
  local c g l env="$MS_OPT/jitsi/.env"
  while true; do
    g=off; [[ "$(get_env "$env" ENABLE_GUESTS)" == 1 ]] && g=on
    l=off; jitsi_lobby_on && l=on
    title "Jitsi › Guests & lobby"
    echo "    Guests join with the link (no account): ${C_W}$g${C_0}"
    echo "    Guests wait in the lobby until a host admits them: ${C_W}$l${C_0}"
    [[ "$g" == on && "$l" == off ]] && warn "Guests can walk straight into meetings. Switch the lobby on ★"
    echo
    echo "    1) Guests on/off"
    echo "    2) Lobby always on/off $( [[ "$l" == off ]] && echo "$STAR")"
    echo "    0) Back"
    choose c 2
    case "$c" in
      1) if [[ "$g" == on ]]; then set_env "$env" ENABLE_GUESTS 0; else set_env "$env" ENABLE_GUESTS 1; fi
         run "Applying the guest setting" compose jitsi up -d; pause ;;
      2) if [[ "$l" == on ]]; then jitsi_lobby_set 0; else jitsi_lobby_set 1; fi
         run "Applying the lobby setting (restarts the meeting service)" compose jitsi up -d
         if jitsi_lobby_on; then ok "From now on guests wait in the lobby; a host admits them. Meetings already running keep their current setting."
         else ok "Lobby no longer starts automatically (a host can still switch it on in a meeting)."; fi
         pause ;;
      *) return ;;
    esac
  done
}
jitsi_list_users() {
  local d f; d="$(jitsi_accounts_dir)"; echo "  ${C_BOLD}Jitsi users:${C_0}"
  if compgen -G "$d/*.dat" >/dev/null; then for f in "$d"/*.dat; do echo "   • $(basename "$f" .dat | sed 's/%2e/./g;s/%2d/-/g;s/%5f/_/g')"; done
  else echo "   (none)"; fi
}
jitsi_upgrade() {
  local cur new tmp dir="$MS_OPT/jitsi" f b
  cur="$(cat "$dir/.ms-release" 2>/dev/null)"; new="$(latest_gh_tag jitsi/docker-jitsi-meet '^stable-[0-9]+(-[0-9]+)?$')"
  info "Installed: $cur   Newest upstream: ${new:-unknown}   (tested by this script: $PIN_JITSI)"
  [[ -z "$new" || "$new" == "$cur" ]] && { ok "Already on the newest release."; return; }
  [[ "$new" != "$PIN_JITSI" ]] && warn "$new has not been tested with this script."
  yn "" "Upgrade to $new? (.env and config are kept; a backup is taken first)" no || return
  backup_ready && backup_component jitsi
  tar -czf "$MS_BACKUP/jitsi-cfg-$(date +%Y%m%d-%H%M%S).tgz" -C "$dir" .env cfg 2>/dev/null
  tmp="$(mktemp -d)"; jitsi_fetch_release "$new" "$tmp" || { rm -rf "$tmp"; return 1; }
  ( shopt -s dotglob; for f in "$tmp"/*; do b="$(basename "$f")"; [[ "$b" == ".env" || "$b" == "cfg" ]] && continue; rm -rf "${dir:?}/$b"; cp -a "$f" "$dir/"; done )
  rm -rf "$tmp"; echo "$new" >"$dir/.ms-release"
  jitsi_prepare_dirs
  jitsi_move_colibri
  run "Pulling new images" retry 3 compose jitsi pull && run "Restarting Jitsi" compose jitsi up -d
  if verify_jitsi; then ok "Jitsi upgraded to $new."; else warn "Jitsi did not come back: $VERIFY_MSG — restore from Backups if needed."; fi
}
service_menu() {   # restart / stop / start / status for a component
  local c s="$1"
  PICK_ZERO="Back"
  pick c "" "${STAGE_TITLE[$s]}:" "Restart" "Stop" "Start" "Status"
  case "$s:$c" in
    jitsi:1|owncloud:1) run "Restarting" compose "$s" restart ;;
    jitsi:2|owncloud:2) run "Stopping" compose "$s" stop ;;
    jitsi:3|owncloud:3) run "Starting" compose "$s" up -d ;;
    jitsi:4|owncloud:4) compose "$s" ps ;;
    openvpn:1) run "Restarting" systemctl restart openvpn-server@server ;;
    openvpn:2) run "Stopping" systemctl stop openvpn-server@server ;;
    openvpn:3) run "Starting" systemctl start openvpn-server@server ;;
    openvpn:4) systemctl --no-pager status openvpn-server@server | head -n 12 ;;
    wireguard:1) run "Restarting" systemctl restart "wg-quick@$(wg_nic)" ;;
    wireguard:2) run "Stopping" systemctl stop "wg-quick@$(wg_nic)" ;;
    wireguard:3) run "Starting" systemctl start "wg-quick@$(wg_nic)" ;;
    wireguard:4) wgi server status ;;
  esac
}

menu_owncloud() {
  local c u p n args
  app_installed owncloud || { not_installed_menu owncloud "Files & sharing · needs a subdomain (e.g. cloud.) · no extra ports"; return; }
  while true; do
    comp_header "ownCloud › $(state_get DOMAIN_owncloud)" owncloud
    cat <<'EOF'
    1) Add user             5) Reset admin password      9) Uninstall
    2) Delete user          6) Apps & Marketplace       10) Maintenance mode on/off
    3) Reset password       7) Upgrade to a newer version 11) Run an occ command
    4) List users           8) Logs                     12) Restart / Stop / Start / Status
                                                        13) Health check
    0) Back
EOF
    choose c 13
    case "$c" in
      1) ask u "" "New username" || continue; valid_user "$u" || { warn "Letters, digits, . _ - only."; pause; continue; }
         n="$u"; ask n "" "Display name" "$u" || continue; ask_secret p "" "Password for $u"
         OC_PASS="$p" run "Creating $u" compose owncloud exec -T -e OC_PASS owncloud occ user:add --password-from-env --display-name="$n" "$u"; pause ;;
      2) occ user:list; ask u "" "Username to delete (their files too)" || continue; confirm_name "$u" && run "Deleting $u" occ user:delete "$u"; pause ;;
      3|5) if [[ "$c" == 5 ]]; then u="$(get_env "$MS_OPT/owncloud/.env" ADMIN_USERNAME)"; else occ user:list; ask u "" "Username" || continue; fi
         ask_secret p "" "New password for $u"; OC_PASS="$p" run "Resetting password for $u" compose owncloud exec -T -e OC_PASS owncloud occ user:resetpassword --password-from-env "$u"; pause ;;
      4) occ user:list; pause ;;
      6) oc_apps_menu ;;
      7) oc_upgrade; pause ;;
      8) log_pick owncloud ;;
      9) uninstall_flow owncloud; pause; app_installed owncloud || return ;;
      10) if occ maintenance:mode 2>/dev/null | grep -q enabled; then run "Maintenance mode OFF" occ maintenance:mode --off; else run "Maintenance mode ON" occ maintenance:mode --on; fi; pause ;;
      11) ask n "" "occ command (e.g. status)" || continue; read -r -a args <<<"$n"; occ "${args[@]}"; pause ;;
      12) service_menu owncloud; pause ;;
      13) health_menu_item owncloud; pause ;;
      0) return ;;
    esac
  done
}
oc_apps_menu() {
  local c a
  PICK_ZERO="Back"
  pick c "" "Apps & Marketplace:" "List apps" "Enable an app" "Disable an app" "Install from the Marketplace"
  case "$c" in
    1) occ app:list ;;
    2) ask a "" "App id" && run "Enabling $a" occ app:enable "$a" ;;
    3) ask a "" "App id" && run "Disabling $a" occ app:disable "$a" ;;
    4) ask a "" "Marketplace app id (e.g. twofactor_totp, files_texteditor)" && run "Installing $a" occ market:install "$a" ;;
  esac
  (( c > 0 )) && pause
}
oc_upgrade() {
  local cur new env="$MS_OPT/owncloud/.env"
  cur="$(get_env "$env" OWNCLOUD_VERSION)"; new="$(latest_oc_tag)"
  info "Installed: $cur   Newest upstream: ${new:-unknown}   (tested by this script: $PIN_OWNCLOUD)"
  [[ -z "$new" || "$new" == "$cur" ]] && { ok "Already on the newest version."; return; }
  [[ "$new" != "$PIN_OWNCLOUD" ]] && warn "$new has not been tested with this script."
  yn "" "Upgrade ownCloud to $new? (a backup is taken first)" no || return
  backup_ready && backup_component owncloud
  set_env "$env" OWNCLOUD_VERSION "$new"
  run "Pulling ownCloud $new" retry 3 compose owncloud pull owncloud && run "Restarting ownCloud" compose owncloud up -d
  wait_until 300 "Waiting for ownCloud" oc_installed || true
  if verify_owncloud; then ok "ownCloud upgraded to $new."; else warn "ownCloud did not come back: $VERIFY_MSG — restore from Backups if needed."; fi
}

menu_openvpn() {
  local c u pw
  app_installed openvpn || { not_installed_menu openvpn "VPN · no domain needed · opens UDP 1194 (you can choose)"; return; }
  [[ -f "$OVPN_SCRIPT" ]] || fetch_pinned angristan/openvpn-install "$PIN_OVPN_COMMIT" openvpn-install.sh "$OVPN_SCRIPT" >/dev/null
  while true; do
    comp_header "OpenVPN" openvpn
    cat <<EOF
    1) Add client (.ovpn file)    4) Renew a client certificate    8) Logs
    2) List clients               5) Restart / Stop / Start / Status 9) Uninstall
    3) Revoke a client            6) Health check
    0) Back
EOF
    choose c 9
    case "$c" in
      1) ask u "" "Client name" "client$(( $(find "$MS_OVPN_CLIENTS" -name '*.ovpn' 2>/dev/null | wc -l) + 1 ))" || continue
         valid_user "$u" || { warn "Letters, digits, . _ - only."; pause; continue; }
         pw=0; yn "" "Protect this profile with a password?" no "simpler on phones" && pw=1
         ovpn_add_client "$u" "$pw"; pause ;;
      2) ovpn client list; pause ;;
      3) ovpn client list; ask u "" "Client to revoke" || continue; confirm_name "$u" && { run "Revoking $u" ovpn client revoke "$u" && rm -f "$MS_OVPN_CLIENTS/$u.ovpn"; }; pause ;;
      4) ovpn client list; ask u "" "Client to renew" || continue; run "Renewing $u" ovpn client renew "$u"; pause ;;
      5) service_menu openvpn; pause ;;
      6) health_menu_item openvpn; pause ;;
      8) log_pick openvpn ;;
      9) uninstall_flow openvpn; pause; app_installed openvpn || return ;;
      0) return ;;
    esac
  done
}

menu_wireguard() {
  local c u
  if legacy_wg_easy; then
    title "WireGuard — old wg-easy found"
    echo "    This server still runs the old wg-easy (web UI). The new WireGuard needs no"
    echo "    domain and no web UI. Peers made in wg-easy must be re-added afterwards."
    echo; echo "    1) Remove the old wg-easy $STAR"; echo "    0) Back"
    choose c 1; [[ "$c" == 1 ]] && { remove_legacy_wg_easy; pause; }
    return
  fi
  app_installed wireguard || { not_installed_menu wireguard "VPN · no domain needed · opens UDP 51820 (you can choose)"; return; }
  [[ -f "$WG_SCRIPT" ]] || fetch_pinned angristan/wireguard-install "$PIN_WG_COMMIT" wireguard-install.sh "$WG_SCRIPT" >/dev/null
  while true; do
    comp_header "WireGuard" wireguard
    cat <<'EOF'
    1) Add client (QR code + .conf)   4) Show a client's QR code   8) Logs
    2) List clients                   5) Server status             9) Uninstall
    3) Revoke a client                6) Restart / Stop / Start    7) Health check
    0) Back
EOF
    choose c 9
    case "$c" in
      1) ask u "" "Client name" "client$(( $(find "$MS_WG_CLIENTS" -name '*.conf' 2>/dev/null | wc -l) + 1 ))" || continue
         valid_user "$u" || { warn "Letters, digits, . _ - only."; pause; continue; }
         if wg_add_client "$u"; then pause; wg_show_qr "$u"; else err "Could not add $u (see Logs › WireGuard)."; pause; fi ;;
      2) wgi client list; pause ;;
      3) wgi client list; ask u "" "Client to revoke" || continue; confirm_name "$u" && { run "Revoking $u" wgi client revoke "$u" && rm -f "$MS_WG_CLIENTS/$u.conf"; }; pause ;;
      4) ls -1 "$MS_WG_CLIENTS" 2>/dev/null | sed 's/\.conf$//; s/^/   • /'; ask u "" "Client name" || continue; wg_show_qr "$u" || pause ;;
      5) wgi server status; pause ;;
      6) service_menu wireguard; pause ;;
      7) health_menu_item wireguard; pause ;;
      8) log_pick wireguard ;;
      9) uninstall_flow wireguard; pause; app_installed wireguard || return ;;
      0) return ;;
    esac
  done
}

# =============================================================================
#  FIREWALL & SSH
# =============================================================================
rule_owner() { local t; t="$(sed -nE "s/.*comment 'ms:([a-z]+)'.*/\1/p" <<<"$1")"; case "$t" in web) echo "web proxy";; ssh) echo "SSH";; custom) echo "custom";; block) echo "block";; ip) echo "IP rule";; "") echo "-";; *) echo "${STAGE_TITLE[$t]:-$t}";; esac; }
owner_label() { case "$1" in web) echo "web proxy";; ssh) echo "SSH";; ip) echo "IP rules";; custom|block|other) echo "$1";; *) echo "${STAGE_TITLE[$1]:-$1}";; esac; }

menu_security() {
  local c
  while true; do
    title "Firewall & SSH"
    if gate_ok harden; then if verify_harden; then ok "$VERIFY_MSG"; else warn "$VERIFY_MSG"; fi
    else warn "Not secured yet: the firewall is off (component rules are saved and apply once it's on)."; fi
    command -v sshd >/dev/null && printf '  SSH: port %s · password login %s · root %s\n' "$(ssh_port)" \
        "$(sshd -T 2>/dev/null | awk '$1=="passwordauthentication"{print $2}')" "$(sshd -T 2>/dev/null | awk '$1=="permitrootlogin"{print $2}')"
    printf '  Docker/UFW leak fix: %s · automatic updates: %s\n\n' "$(docker_ufw_fix_present && echo on || echo off)" "$(systemctl is-enabled unattended-upgrades 2>/dev/null || echo off)"
    echo "    1) Secure the server (guided: firewall, fail2ban, SSH, updates) $( gate_ok harden || echo "$STAR")"
    echo "    2) Firewall on / off & status"
    echo "    3) Firewall rules (who can reach which port)"
    echo "    4) SSH settings (port, key-only login)"
    echo "    5) Automatic security updates"
    echo "    6) Health check (firewall, SSH, fail2ban)"
    echo "    0) Back"
    choose c 6
    case "$c" in
      1) run_stage harden; pause ;;
      2) fw_onoff_menu ;;
      3) menu_firewall ;;
      4) preflight && harden_ssh; pause ;;
      5) preflight && harden_unattended; pause ;;
      6) if gate_ok harden; then health_check harden; else warn "Not secured yet: choose 1) first."; fi; pause ;;
      0) return ;;
    esac
  done
}

# ---- on / off & status -------------------------------------------------------
fw_counts() {   # → "N (a open to everyone · b restricted · c blocks)"
  local line all=0 open=0 restr=0 blk=0; declare -A seen=()
  while IFS= read -r line; do
    rule_parse "$line"; (( R_ROUTE )) && continue
    case "$R_ACT" in
      deny) blk=$((blk+1)) ;;
      allow) [[ -n "${seen[$R_PORT/$R_PROTO]:-}" ]] && continue; seen[$R_PORT/$R_PROTO]=1
             if [[ -n "$(acl_get "$R_PORT" "$R_PROTO")" || "$R_SRC" != any ]]; then restr=$((restr+1)); else open=$((open+1)); fi ;;
    esac
  done < <(ufw show added 2>/dev/null | grep '^ufw ')
  all=$((open+restr+blk)); echo "$all ($open open to everyone · $restr restricted to chosen IPs · $blk block(s))"
}
fw_onoff_menu() {
  local c a sp
  command -v ufw >/dev/null || { preflight || { pause; return; }; }
  while true; do
    title "Firewall on / off & status"
    if ufw_active; then echo "  Status:   ${C_G}✅ ON${C_0}"; else echo "  Status:   ${C_R}❌ OFF${C_0} — rules are saved but not enforced"; fi
    printf '  Defaults: %s\n' "$(ufw status verbose 2>/dev/null | sed -n 's/^Default: //p' | sed 's/(incoming)/in/; s/(outgoing)/out/; s/(routed)/routed/')"
    ufw_active || printf '  Defaults: incoming deny · outgoing allow (applied when switched on)\n'
    printf '  Rules:    %s\n\n' "$(fw_counts)"
    if ufw_active; then echo "    1) Turn the firewall OFF (type OFF to confirm — every port opens)"
    else echo "    1) Turn the firewall ON (your SSH port is checked first) $STAR"; fi
    echo "    0) Back"
    choose c 1; (( c == 0 )) && return
    sp="$(ssh_port)"
    if ufw_active; then
      read -r -p "  Type OFF to switch the firewall off (anything else cancels): " a || true
      [[ "$a" == OFF ]] || { ok "Cancelled — the firewall stays on."; pause; continue; }
      run "Switching the firewall off" ufw disable; warn "Every port is now reachable. Turn it back on soon."; alert "Firewall was switched off by hand"
    else
      fw_ssh_guard "$sp"
      ufw default deny incoming >>"$MS_LOG" 2>&1; ufw default allow outgoing >>"$MS_LOG" 2>&1
      run "Switching the firewall on" ufw --force enable && ok "Firewall ON. SSH $sp/tcp allowed for $( [[ -n "$(acl_get "$sp" tcp)" ]] && echo "$(acl_get "$sp" tcp)" || echo everyone)."
    fi
    pause
  done
}
# fw_ssh_guard port → makes sure the SSH port is allowed (and you, if it's restricted)
fw_ssh_guard() {
  local sp="$1" me acl; me="$(my_ip)"; acl="$(acl_get "$sp" tcp)"
  if [[ -n "$acl" && -n "$me" ]] && ! acl_has_ip "$acl" "$me"; then acl_set "$sp" tcp "$acl $me"; info "Added your current IP $me to the SSH allow-list."; fi
  if ! ufw show added 2>/dev/null | grep -qE "^ufw allow (${sp}/tcp|.*port ${sp} proto tcp)"; then
    ufw_open ssh "$sp" tcp; port_claim ssh "$sp/tcp"; ok "Allowed SSH $sp/tcp first."
  fi
}
acl_has_ip() { local x; for x in $1; do [[ "$x" == "$2" ]] && return 0; done; return 1; }

# ---- rules -------------------------------------------------------------------
fw_overview() {   # one line per port: who can reach it, owner; then blocks
  local line key; declare -A src=() own=() order=()
  local n=0 blocks=()
  while IFS= read -r line; do
    rule_parse "$line"; (( R_ROUTE )) && continue
    if [[ "$R_ACT" == deny ]]; then blocks+=("$R_SRC → $( [[ $R_PORT == ALL ]] && echo 'all ports' || echo "$R_PORT/$R_PROTO")"); continue; fi
    key="$R_PORT/$R_PROTO"
    [[ -z "${own[$key]:-}" ]] && { own[$key]="$R_OWNER"; order[$n]="$key"; n=$((n+1)); }
    if [[ "$R_SRC" == any ]]; then src[$key]="everyone"; else [[ "${src[$key]:-}" == everyone ]] || src[$key]="${src[$key]:+${src[$key]}, }$R_SRC"; fi
  done < <(ufw show added 2>/dev/null | grep '^ufw ')
  printf '    %-16s %-44s %s\n' "PORT" "WHO CAN REACH IT" "OWNER"
  local i; for (( i=0; i<n; i++ )); do key="${order[$i]}"
    printf '    %-16s %-44s %s\n' "${key//:/-}" "$( [[ ${src[$key]} == everyone ]] && echo everyone || echo "only ${src[$key]}")" "$(owner_label "${own[$key]}")"; done
  (( n == 0 )) && echo "    (no open ports)"
  for line in "${blocks[@]}"; do printf '    %-16s %-44s %s\n' "BLOCKED" "$line" "block"; done
  ufw_active || echo "    ${C_Y}(firewall is OFF — these rules apply once it's switched on)${C_0}"
}
# ask_port_spec VAR_PORT VAR_PROTO → port or range (40000-40100) + protocol; 1 on back
ask_port_spec() {
  local _p _c
  while true; do
    ask _p "" "Port or range (e.g. 8443 or 40000-40100)" || return 1
    _p="${_p//-/:}"
    if [[ "$_p" =~ ^([0-9]+)(:([0-9]+))?$ ]] && valid_port "${BASH_REMATCH[1]}" && { [[ -z "${BASH_REMATCH[3]}" ]] || { valid_port "${BASH_REMATCH[3]}" && (( BASH_REMATCH[3] > BASH_REMATCH[1] )); }; }; then break; fi
    warn "Enter a port 1–65535 or a range like 40000-40100."
  done
  PICK_ZERO="Default (TCP)"; pick _c "" "Protocol:" "TCP $STAR" "UDP"
  printf -v "$1" '%s' "$_p"; [[ "$_c" == 2 ]] && printf -v "$2" udp || printf -v "$2" tcp
}
ask_ip_list() {   # ask_ip_list VAR → one or more IPs/networks (Enter on an empty line = done)
  local _ip _list=""
  echo "  Type IPs or networks (e.g. 203.0.113.7 or 198.51.100.0/24). Empty line = done."
  while true; do
    read -r -p "  IP/network (Enter = done): " _ip || break
    [[ -z "$_ip" || "$_ip" == 0 ]] && break
    valid_ipcidr "$_ip" || { warn "Not an IP or network."; continue; }
    acl_has_ip "$_list" "$_ip" || _list="${_list:+$_list }$_ip"
  done
  printf -v "$1" '%s' "$_list"
}
fw_open_port() {
  local port proto who list owner
  title "Open a port"
  ask_port_spec port proto || return
  owner="$(port_rule_owner "$port" "$proto")"
  [[ "$owner" != custom ]] && { info "$port/$proto belongs to $(owner_label "$owner") and is already open — use 4) Restrict a port to change who can reach it."; return; }
  PICK_ZERO="Back"
  pick who "" "Who may reach ${port//:/-}/$proto?" "Everyone" "Only chosen IPs $STAR"
  case "$who" in
    1) acl_set "$port" "$proto" "" ;;
    2) ask_ip_list list; [[ -z "$list" ]] && { warn "No IP given — nothing changed."; return; }; acl_set "$port" "$proto" "$list" ;;
    *) return ;;
  esac
  fw_apply_port custom "$port" "$proto"
  state_set PORT_custom "$(echo "$(state_get PORT_custom) $port/$proto" | xargs -n1 | sort -u | xargs)"
  ok "Opened ${port//:/-}/$proto for $( [[ $who == 1 ]] && echo everyone || echo "$list") (owner: custom)."
}
fw_restrict_port() {
  local ports=() line key c port proto owner acl ip sp me i
  sp="$(ssh_port)"; me="$(my_ip)"
  while IFS= read -r line; do
    rule_parse "$line"; (( R_ROUTE )) && continue; [[ "$R_ACT" == allow && "$R_PORT" != ALL ]] || continue
    key="$R_PORT/$R_PROTO"; acl_has_ip "${ports[*]}" "$key" || ports+=("$key")
  done < <(ufw show added 2>/dev/null | grep '^ufw ')
  title "Restrict a port to chosen IPs"
  (( ${#ports[@]} == 0 )) && { info "No open ports yet."; return; }
  for i in "${!ports[@]}"; do
    port="${ports[$i]%/*}"; proto="${ports[$i]#*/}"; acl="$(acl_get "$port" "$proto")"
    printf '    %d) %-14s %-26s %s\n' $((i+1)) "${ports[$i]//:/-}" "$(owner_label "$(port_rule_owner "$port" "$proto")")" "$( [[ -n "$acl" ]] && echo "only $acl" || echo "everyone")"
  done
  echo "    0) Back"; choose c "${#ports[@]}" "Which port"; (( c == 0 )) && return
  port="${ports[$((c-1))]%/*}"; proto="${ports[$((c-1))]#*/}"; owner="$(port_rule_owner "$port" "$proto")"
  while true; do
    acl="$(acl_get "$port" "$proto")"
    echo; echo "  ${C_BOLD}${port//:/-}/$proto${C_0} ($(owner_label "$owner")) — reachable by: $( [[ -n "$acl" ]] && echo "only ${acl// /, }" || echo everyone)"
    echo "    1) Add an allowed IP or network"
    echo "    2) Remove an allowed IP or network"
    echo "    3) Open to everyone again"
    echo "    0) Back"
    choose c 3
    case "$c" in
      1) ask_ip_list ip; [[ -z "$ip" ]] && continue
         if [[ "$port" == "$sp" && "$proto" == tcp && -n "$me" ]] && ! acl_has_ip "$acl $ip" "$me"; then
           ip="$ip $me"; info "This is your SSH port: your current IP $me is added too, so you stay connected."; fi
         acl_set "$port" "$proto" "$(echo "$acl $ip" | xargs -n1 | sort -u | xargs)"
         fw_apply_port "$owner" "$port" "$proto"; ok "Only ${port//:/-}/$proto: $(acl_get "$port" "$proto")"
         ufw_active || warn "The firewall is OFF — this applies once it's switched on." ;;
      2) [[ -z "$acl" ]] && { info "This port is open to everyone; add IPs first."; continue; }
         local arr; read -r -a arr <<<"$acl"
         PICK_ZERO="Back"; pick i "" "Remove which?" "${arr[@]}"; (( i == 0 )) && continue
         ip="${arr[$((i-1))]}"
         if (( ${#arr[@]} == 1 )); then warn "That's the last allowed IP — use 3) to open the port to everyone, or add another IP first."; continue; fi
         if [[ "$port" == "$sp" && "$proto" == tcp && "$ip" == "$me" ]]; then err "That's your current connection — refusing (you'd be locked out)."; continue; fi
         unset "arr[$((i-1))]"; acl_set "$port" "$proto" "${arr[*]}"
         fw_apply_port "$owner" "$port" "$proto"; ok "Removed $ip." ;;
      3) [[ -z "$acl" ]] && { info "Already open to everyone."; continue; }
         yn "" "Open ${port//:/-}/$proto to everyone again?" no || continue
         acl_set "$port" "$proto" ""; fw_apply_port "$owner" "$port" "$proto"; ok "${port//:/-}/$proto is open to everyone." ;;
      0) return ;;
    esac
  done
}
# ---- IP rules (tag ms:ip): one IP or network → one port/range or ALL ports → allow or deny ----
ip_in_net() {   # ip_in_net ip net → 0 when ip is inside net (net may be a single IP)
  python3 -c 'import ipaddress,sys
try: sys.exit(0 if ipaddress.ip_address(sys.argv[1]) in ipaddress.ip_network(sys.argv[2], strict=False) else 1)
except Exception: sys.exit(1)' "$1" "$2" 2>/dev/null
}
fw_ip_apply() {   # fw_ip_apply allow|deny ip port|ALL tcp|udp|both
  local act="$1" ip="$2" port="$3" pr="$4" p docker=0 rc=0
  [[ "$(state_get DOCKER_UFW_FIX)" == 1 ]] && docker=1      # Docker-published ports go through the route chain
  if [[ "$port" == ALL ]]; then
    if [[ "$act" == deny ]]; then
      ufw prepend deny from "$ip" comment "ms:ip" || ufw insert 1 deny from "$ip" comment "ms:ip" || ufw deny from "$ip" comment "ms:ip" || rc=1
      (( docker )) && { ufw route insert 1 deny from "$ip" comment "ms:ip" || ufw route deny from "$ip" comment "ms:ip"; }
    else
      ufw allow from "$ip" comment "ms:ip" || rc=1
      (( docker )) && ufw route allow from "$ip" comment "ms:ip"
    fi
  else
    for p in $( [[ "$pr" == both ]] && echo "tcp udp" || echo "$pr" ); do
      if [[ "$act" == deny ]]; then
        ufw prepend deny proto "$p" from "$ip" to any port "$port" comment "ms:ip" || ufw insert 1 deny proto "$p" from "$ip" to any port "$port" comment "ms:ip" || ufw deny proto "$p" from "$ip" to any port "$port" comment "ms:ip" || rc=1
        (( docker )) && { ufw route insert 1 deny proto "$p" from "$ip" to any port "$port" comment "ms:ip" || ufw route deny proto "$p" from "$ip" to any port "$port" comment "ms:ip"; }
      else
        ufw allow proto "$p" from "$ip" to any port "$port" comment "ms:ip" || rc=1
        (( docker )) && ufw route allow proto "$p" from "$ip" to any port "$port" comment "ms:ip"
      fi
    done
  fi
  return $rc
}
fw_ip_rule() {
  local ip scope port pr c act me sp what
  me="$(my_ip)"; sp="$(ssh_port)"
  title "Rule for an IP"
  ask ip "" "IP or network (e.g. 203.0.113.7 or 203.0.113.0/24)" || return
  valid_ipcidr "$ip" || { warn "Not an IP or network."; return; }
  PICK_ZERO="Back"; pick scope "" "Which ports for $ip?" "One port or range $STAR" "ALL ports"
  case "$scope" in
    1) while true; do
         ask port "" "Port or range (e.g. 443 or 40000-40100)" || return
         port="${port//-/:}"
         if [[ "$port" =~ ^([0-9]+)(:([0-9]+))?$ ]] && valid_port "${BASH_REMATCH[1]}" && { [[ -z "${BASH_REMATCH[3]}" ]] || { valid_port "${BASH_REMATCH[3]}" && (( BASH_REMATCH[3] > BASH_REMATCH[1] )); }; }; then break; fi
         warn "Enter a port 1–65535 or a range like 40000-40100."
       done
       PICK_ZERO="Default (TCP)"; pick c "" "Protocol:" "TCP $STAR" "UDP" "Both"
       case "$c" in 2) pr=udp ;; 3) pr=both ;; *) pr=tcp ;; esac ;;
    2) port=ALL; pr=any ;;
    *) return ;;
  esac
  PICK_ZERO="Back"; pick c "" "Action:" "Allow" "Deny"
  case "$c" in 1) act=allow ;; 2) act=deny ;; *) return ;; esac
  # lock-out protection: never deny your own connection on SSH
  if [[ "$act" == deny && -n "$me" ]] && ip_in_net "$me" "$ip"; then
    if [[ "$port" == ALL || "$port" == "$sp" ]] || { [[ "$port" == *:* ]] && (( sp >= ${port%%:*} && sp <= ${port##*:} )); }; then
      err "That would block your own connection ($me) on SSH port $sp — refusing (you'd be locked out)."; return
    fi
  fi
  if [[ "$port" == ALL ]]; then what="ALL ports"; else what="${port//:/-}/$( [[ $pr == both ]] && echo "tcp+udp" || echo "$pr")"; fi
  echo; printf '  %sSummary:%s %s%s%s %s → %s
' "$C_BOLD" "$C_0" "$( [[ $act == allow ]] && echo "$C_G" || echo "$C_R")" "${act^^}" "$C_0" "$ip" "$what"
  [[ "$act" == allow && "$port" == ALL ]] && warn "$ip gets full access to every port on this server (SSH and admin ports too). Only for addresses you fully trust."
  [[ "$act" == deny ]] && info "Deny rules come first, so they win over any allow rule."
  if [[ "$act" == allow ]] && { ufw_specs ip; ufw_specs block; } | grep -E "deny .*from $ip( |$)" | grep -q .; then
    warn "$ip also has a deny rule, which wins. Remove it in 10) IP rules or 6) Unblock."
  fi
  PICK_ZERO="Back"; pick c "" "Apply?" "Apply $STAR"; (( c == 1 )) || return
  run "${act^} $ip → $what" fw_ip_apply "$act" "$ip" "$port" "$pr" || return
  ufw_active || warn "The firewall is OFF — the rule applies once it is switched on (Firewall on / off)."
}
fw_ip_rules() {
  local specs=() i n line act port
  while true; do
    title "IP rules"
    specs=(); mapfile -t specs < <(ufw_specs ip | grep -v '^ufw route ')
    (( ${#specs[@]} == 0 )) && { info "No IP rules yet — add one with 9) Rule for an IP."; pause; return; }
    printf '     %-7s %-30s %s
' "ACTION" "IP / NETWORK" "PORTS"
    for i in "${!specs[@]}"; do
      rule_parse "${specs[$i]}"
      if [[ "$R_PORT" == ALL ]]; then port="ALL ports"; else port="${R_PORT//:/-}/$R_PROTO"; fi
      act="${R_ACT^^}"; printf '    %2d) %s%-6s%s %-30s %s
' $((i+1)) "$( [[ $R_ACT == allow ]] && echo "$C_G" || echo "$C_R")" "$act" "$C_0" "$R_SRC" "$port"
    done
    echo "     0) Back"; choose n "${#specs[@]}" "Remove which"; (( n == 0 )) && return
    line="${specs[$((n-1))]}"; rule_parse "$line"
    local rsrc="$R_SRC" a="$R_ACT" rp="$R_PORT" rpr="$R_PROTO" r
    ufw_delete_spec "$line"
    while IFS= read -r r; do   # its Docker route twin, if any
      rule_parse "$r"; (( R_ROUTE )) && [[ "$R_ACT" == "$a" && "$R_SRC" == "$rsrc" && "$R_PORT" == "$rp" && "$R_PROTO" == "$rpr" ]] && ufw_delete_spec "$r"
    done < <(ufw_specs ip)
    ok "Removed: ${a^^} $rsrc → $( [[ $rp == ALL ]] && echo "ALL ports" || echo "${rp//:/-}/$rpr")"; pause
  done
}

fw_block() {
  local ip scope port proto me; me="$(my_ip)"
  title "Block an IP or network"
  ask ip "" "IP or network to block (e.g. 192.0.2.66 or 192.0.2.0/24)" || return
  valid_ipcidr "$ip" || { warn "Not an IP or network."; return; }
  [[ -n "$me" && "$ip" == "$me" ]] && { err "That's your current connection — refusing (you'd be locked out)."; return; }
  PICK_ZERO="Back"; pick scope "" "Block $ip from:" "All ports $STAR" "One port"
  case "$scope" in
    1) run "Blocking $ip on all ports" ufw prepend deny from "$ip" comment "ms:block" ;;
    2) ask_port_spec port proto || return
       run "Blocking $ip on ${port//:/-}/$proto" ufw prepend deny proto "$proto" from "$ip" to any port "$port" comment "ms:block" ;;
    *) return ;;
  esac
  ufw_active || warn "The firewall is OFF — the block applies once it's switched on."
}
fw_unblock() {
  local specs=() i n
  mapfile -t specs < <(ufw_specs block)
  title "Unblock an IP or network"
  (( ${#specs[@]} == 0 )) && { info "Nothing is blocked."; return; }
  for i in "${!specs[@]}"; do rule_parse "${specs[$i]}"; printf '    %d) %-30s %s\n' $((i+1)) "$R_SRC" "$( [[ $R_PORT == ALL ]] && echo 'all ports' || echo "${R_PORT//:/-}/$R_PROTO")"; done
  echo "    0) Back"; choose n "${#specs[@]}" "Unblock which"; (( n == 0 )) && return
  ufw_delete_spec "${specs[$((n-1))]}" && ok "Unblocked."
}
fw_delete_rule() {
  local specs=() n spec sp me cnt
  mapfile -t specs < <(ufw show added 2>/dev/null | grep '^ufw ')
  (( ${#specs[@]} == 0 )) && { info "No rules."; return; }
  for n in "${!specs[@]}"; do printf '    %2d) %-52s owner: %s\n' $((n+1)) "$(sed "s/^ufw //; s/ comment 'ms:.*'//" <<<"${specs[$n]}")" "$(rule_owner "${specs[$n]}")"; done
  echo "     0) Back"; choose n "${#specs[@]}" "Rule to delete"; (( n == 0 )) && return
  spec="${specs[$((n-1))]}"; sp="$(ssh_port)"; me="$(my_ip)"; rule_parse "$spec"
  if [[ "$R_ACT" == allow && "$R_PORT" == "$sp" && "$R_PROTO" == tcp && "$R_ROUTE" == 0 ]]; then
    cnt="$(printf '%s\n' "${specs[@]}" | grep -cE "^ufw allow (${sp}/tcp|.*port ${sp} proto tcp)")"
    (( cnt <= 1 )) && { err "That's the only rule allowing SSH — refusing (you'd be locked out)."; return; }
    [[ -n "$me" && "$R_SRC" == "$me" ]] && { err "That rule lets your current connection in — refusing."; return; }
  fi
  yn "" "Delete: ${spec#ufw }?" no || return
  ufw_delete_spec "$spec" && ok "Deleted."
  # keep the allow-list in step with a deleted "from IP" rule
  if [[ "$R_ACT" == allow && "$R_SRC" != any && -n "$(acl_get "$R_PORT" "$R_PROTO")" ]]; then
    acl_set "$R_PORT" "$R_PROTO" "$(acl_get "$R_PORT" "$R_PROTO" | xargs -n1 | grep -vxF "$R_SRC" | xargs)"
  fi
}
menu_firewall() {
  command -v ufw >/dev/null || { preflight || { pause; return; }; }
  local c t out
  while true; do
    title "Firewall rules — who can reach which port"
    fw_overview; echo
    echo "    1) Show the raw rules (with owner)     5) Block an IP or network"
    echo "    2) Rules by component                  6) Unblock an IP or network"
    echo "    3) Open a port                         7) Delete a rule"
    echo "    4) Restrict a port to chosen IPs       8) Re-apply rules for installed components"
    echo "    9) Rule for an IP: allow or deny, one port or ALL ports $STAR"
    echo "   10) IP rules: list / remove"
    echo "    0) Back"
    choose c 10
    case "$c" in
      1) ufw show added 2>/dev/null | grep '^ufw ' | while IFS= read -r t; do printf '    %-56s owner: %s\n' "$(sed "s/^ufw //; s/ comment 'ms:.*'//" <<<"$t")" "$(rule_owner "$t")"; done; pause ;;
      2) for t in ssh web jitsi owncloud openvpn wireguard ip custom block; do printf '  %s%s%s\n' "$C_BOLD" "$(owner_label "$t")$( [[ $t == web ]] && echo ' (80/443)')" "$C_0"; out="$(ufw_specs "$t")"; if [[ -n "$out" ]]; then printf '%s\n' "$out" | sed "s/^ufw /     /; s/ comment 'ms:.*'//"; else echo "     (none)"; fi; done; pause ;;
      3) fw_open_port; pause ;;
      4) fw_restrict_port ;;
      5) fw_block; pause ;;
      6) fw_unblock; pause ;;
      7) fw_delete_rule; pause ;;
      8) fw_reapply; pause ;;
      9) fw_ip_rule; pause ;;
      10) fw_ip_rules ;;
      0) return ;;
    esac
  done
}

fw_reapply() {
  local p
  command -v ufw >/dev/null || return 0
  gate_ok harden && { ufw_has ssh || ufw_open ssh "$(ssh_port)" tcp; }
  [[ -f /etc/nginx/sites-available/ms-00-default.conf ]] && (( $(web_apps_installed) > 0 )) && { ufw_has web || { ufw_open web 80 tcp; ufw_open web 443 tcp; }; port_claim web "80/tcp 443/tcp"; }
  if app_installed jitsi; then p="$(state_get JITSI_JVB_PORT)"; p="${p:-10000}"; ufw_close jitsi >/dev/null; ufw_open jitsi "$p" udp; [[ "$(state_get DOCKER_UFW_FIX)" == 1 ]] && ufw_route_open jitsi "$p" udp; fi
  if app_installed openvpn && [[ -n "$(state_get OVPN_PORT)" ]]; then ufw_close openvpn >/dev/null; ufw_open openvpn "$(state_get OVPN_PORT)" "$(state_get OVPN_PROTO)"; fi
  if app_installed wireguard; then p="$(state_get WG_PORT)"; p="${p:-51820}"; ufw_close wireguard >/dev/null; ufw_open wireguard "$p" udp; fi
  [[ "$(state_get DOCKER_UFW_FIX)" == 1 ]] && docker_ufw_fix_apply
  ok "Rules re-applied."
}

# =============================================================================
#  FAIL2BAN (own menu)
# =============================================================================
menu_fail2ban() {
  local c j ip v ips jails
  if ! command -v fail2ban-client >/dev/null; then
    title "fail2ban"; info "fail2ban is not installed — installing it now."
    { preflight && ensure_fail2ban; } || { pause; return; }
  fi
  while true; do
    title "fail2ban"; printf '  Jails: %s\n  Whitelist: %s\n\n' "$(f2b_jails | tr '\n' ' ')" "127.0.0.1 ::1 $(state_get F2B_IGNORE)"
    cat <<'EOF'
    1) Status of all jails              6) Remove an IP from the whitelist
    2) Banned IPs per jail              7) Ban settings (ban time, find time, retries)
    3) Unban an IP (pick from a list)   8) Enable / disable a jail
    4) Ban an IP manually               9) fail2ban log
    5) Whitelist an IP (never banned)
    0) Back
EOF
    choose c 9
    case "$c" in
      1) for j in $(f2b_jails); do printf '  %-18s banned now %-4s total %s\n' "$j" "$(fail2ban-client status "$j" | sed -n 's/.*Currently banned:[[:space:]]*//p')" "$(fail2ban-client status "$j" | sed -n 's/.*Total banned:[[:space:]]*//p')"; done; pause ;;
      2) f2b_banned_list; pause ;;
      3) f2b_unban_menu ;;
      4) ask ip "" "IP to ban" || continue; valid_ipcidr "$ip" || { warn "Invalid IP."; pause; continue; }
         mapfile -t jails < <(f2b_jails); PICK_ZERO="Back"; pick j "" "Ban in which jail?" "${jails[@]}"; (( j == 0 )) && continue
         run "Banning $ip" fail2ban-client set "${jails[$((j-1))]}" banip "$ip"; pause ;;
      5) ask ip "" "IP/CIDR to whitelist" "${SSH_CLIENT%% *}" || continue; valid_ipcidr "$ip" || { warn "Invalid IP."; pause; continue; }
         f2b_whitelist_add "$ip"; pause ;;
      6) read -r -a jails <<<"$(state_get F2B_IGNORE)"; (( ${#jails[@]} == 0 )) && { info "Whitelist is empty."; pause; continue; }
         PICK_ZERO="Back"; pick j "" "Remove which IP?" "${jails[@]}"; (( j == 0 )) && continue
         unset "jails[$((j-1))]"; state_set F2B_IGNORE "${jails[*]}"; f2b_write_ignore; run "Reloading fail2ban" f2b_reload; pause ;;
      7) v="$(state_get F2B_BANTIME)"; ask v F2B_BANTIME "Ban time (e.g. 1h, 1d)" "${v:-1h}" || continue; state_set F2B_BANTIME "$v"
         v="$(state_get F2B_FINDTIME)"; ask v F2B_FINDTIME "Find time (e.g. 10m)" "${v:-10m}" || continue; state_set F2B_FINDTIME "$v"
         v="$(state_get F2B_MAXRETRY)"; ask v F2B_MAXRETRY "Max retries" "${v:-5}" || continue; state_set F2B_MAXRETRY "$v"
         f2b_write_base; run "Reloading fail2ban" f2b_reload; pause ;;
      8) jails=(sshd recidive nginx-http-auth nginx-botsearch); app_installed owncloud && jails+=(owncloud)
         local labels=() x; for x in "${jails[@]}"; do labels+=("$x — $( [[ -f "$F2B_DIR/ms-toggle-$x.local" ]] && echo disabled || echo enabled)"); done
         PICK_ZERO="Back"; pick j "" "Switch which jail on/off?" "${labels[@]}"; (( j == 0 )) && continue
         x="${jails[$((j-1))]}"
         if [[ -f "$F2B_DIR/ms-toggle-$x.local" ]]; then rm -f "$F2B_DIR/ms-toggle-$x.local"; info "Enabling $x"
         else [[ "$x" == sshd ]] && { yn "" "Disabling sshd weakens SSH protection. Disable anyway?" no || continue; }; printf '[%s]\nenabled = false\n' "$x" >"$F2B_DIR/ms-toggle-$x.local"; info "Disabling $x"; fi
         run "Reloading fail2ban" f2b_reload; pause ;;
      9) log_pick fail2ban ;;
      0) return ;;
    esac
  done
}

# =============================================================================
#  CERTIFICATES
# =============================================================================
menu_certs() {
  command -v certbot >/dev/null || { warn "No certificates yet: Jitsi and ownCloud get theirs when you install them."; pause; return; }
  local c d
  while true; do
    title "Certificates"
    for d in /etc/letsencrypt/live/*/; do [[ -d "$d" ]] || continue; d="$(basename "$d")"; [[ "$d" == README ]] && continue; printf '   • %-40s %s days left\n' "$d" "$(cert_days_left "$d")"; done
    echo
    echo "    1) Full certificate details     3) Renewal test (dry run)"
    echo "    2) Renew now                    4) Certificate for a new subdomain"
    echo "    0) Back"
    choose c 4
    case "$c" in
      1) certbot certificates; pause ;;
      2) run "Renewing certificates" certbot renew && nginx_reload; pause ;;
      3) certbot renew --dry-run; pause ;;
      4) ask d "" "Subdomain (FQDN)" || continue; valid_domain "$d" && ensure_cert "$d"; pause ;;
      0) return ;;
    esac
  done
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
   • Jitsi and ownCloud: containers, volumes, images and ALL their data
   • OpenVPN and WireGuard: servers, keys and all client profiles
   • All ms-* Nginx sites and certificates, then Nginx and certbot
   • Docker Engine and /var/lib/docker (every container on this server)
   • fail2ban ms-* settings, the Docker/UFW fix, every firewall rule except SSH
   • Backups, self-healing, alerts, $MS_ETC and $MS_OPT

  Kept so you stay connected: the firewall stays on, SSH port $sp stays allowed.
  ${C_R}No backup is made. Erased data cannot be recovered.${C_0}

EOF
  read -r -p "  Confirmation 1 of 2 — type ERASE EVERYTHING (anything else cancels): " a || return
  [[ "$a" == "ERASE EVERYTHING" ]] || { ok "Cancelled — nothing was erased."; return; }
  echo "  Confirmation 2 of 2:"
  erase_countdown || return
  erase_all; pause; exit 0
}
erase_all() {
  local s d sp report="/var/log/master_script.erase.log"
  sp="$(ssh_port)"; echo "master_script erase — $(date)" >"$report"; MS_LOG="$report"
  title "Erasing"
  for s in jitsi owncloud wireguard; do
    if [[ -f "$MS_OPT/$s/docker-compose.yml" ]] && docker_ok; then run "Removing $s containers" compose "$s" down -v --rmi all --remove-orphans; fi
  done
  if [[ -f /etc/openvpn/server/server.conf ]]; then
    [[ -f "$OVPN_SCRIPT" ]] || fetch_pinned angristan/openvpn-install "$PIN_OVPN_COMMIT" openvpn-install.sh "$OVPN_SCRIPT"
    run "Uninstalling OpenVPN" ovpn uninstall --force
  fi
  if [[ -f /etc/wireguard/params ]]; then
    [[ -f "$WG_SCRIPT" ]] || { mkdir -p "$MS_OPT/wg"; fetch_pinned angristan/wireguard-install "$PIN_WG_COMMIT" wireguard-install.sh "$WG_SCRIPT"; }
    run "Uninstalling WireGuard" wgi uninstall --force
  fi
  rm -rf "$MS_OVPN_CLIENTS" "$MS_WG_CLIENTS"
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
  rm -f "$F2B_DIR"/ms-base.conf "$F2B_DIR"/ms-web.conf "$F2B_DIR"/ms-owncloud.conf "$F2B_DIR"/ms-zz-ignore.conf "$F2B_DIR"/ms-toggle-*.local /etc/fail2ban/filter.d/ms-owncloud.conf /etc/fail2ban/fail2ban.d/ms-privacy.local
  command -v fail2ban-client >/dev/null && { f2b_reload || true; }   # the sshd jail stays: SSH stays protected
  if command -v ufw >/dev/null; then
    docker_ufw_fix_remove
    for s in web jitsi owncloud openvpn wireguard custom block; do ufw_close "$s" >/dev/null; done
    ufw status | grep -qE "^$sp/tcp .*ALLOW" || ufw allow proto tcp to any port "$sp" comment "ms:ssh" >>"$MS_LOG" 2>&1
    ok "Firewall stays on; SSH $sp/tcp allowed."
  fi
  if [[ -f /etc/ssh/sshd_config.d/00-ms-hardening.conf ]]; then
    rm -f /etc/ssh/sshd_config.d/00-ms-hardening.conf
    [[ "$sp" != 22 ]] && printf '# kept by master_script erase so you stay connected\nPort %s\n' "$sp" >/etc/ssh/sshd_config.d/00-ms-port.conf
    if sshd -t >>"$MS_LOG" 2>&1; then systemctl daemon-reload; systemctl restart ssh.socket >>"$MS_LOG" 2>&1 || true; systemctl restart ssh >>"$MS_LOG" 2>&1 || true; ok "SSH settings restored (port $sp kept)."; fi
  fi
  backup_schedule off >/dev/null 2>&1; heal_schedule off >/dev/null 2>&1
  rm -rf "$MS_BKP" /etc/update-motd.d/99-master-script /etc/logrotate.d/ms-privacy /etc/systemd/journald.conf.d/ms-privacy.conf
  rm -f "$MS_SYSCTL" /etc/apt/apt.conf.d/52ms-unattended; sysctl --system >/dev/null 2>&1 || true
  rm -rf "${MS_ETC:?}" "${MS_OPT:?}"
  apt-get autoremove -y -q >>"$MS_LOG" 2>&1 || true
  echo; ok "Everything was erased. Report: $report"
}

# =============================================================================
#  FIRST RUN · MAIN MENU · UNATTENDED · ENTRY POINT
# =============================================================================
first_run() {
  [[ -n "$(state_get FIRST_RUN_DONE)" ]] && return 0
  state_set FIRST_RUN_DONE 1
  gate_ok harden && return 0
  title "Welcome"
  cat <<'EOF'
  Two recommended first steps (both optional, both available later):
    • Secure the server: firewall, fail2ban, SSH hardening, automatic updates
    • Encrypted daily backups

EOF
  if yn "" "Secure this server now?" yes "about 2 minutes"; then run_stage harden; pause; fi
  if yn "" "Set up encrypted daily backups now?" yes "you keep the only key"; then backup_setup && backup_schedule on 03:30; pause; fi
}

main_menu() {
  local c
  first_run
  resume_check
  while true; do
    header
    menu_line 1 jitsi; menu_line 2 owncloud; menu_line 3 openvpn; menu_line 4 wireguard
    comp_status harden; printf '   5) %-15s %s %s%s%s\n' "Firewall & SSH" "$(status_icon)" "$C_D" "$SMSG" "$C_0"
    printf '   6) %-15s %s\n' "fail2ban" "$(f2b_summary)"
    printf '   7) Certificates\n   8) Logs\n'
    printf '   9) Backups & restore  %s\n' "$(backup_ready && echo "${C_D}encrypted · daily ${C_0}${C_D}$(state_get BKP_DAILY || true)${C_0}" || echo "${C_D}not set up${C_0}")"
    printf '  10) Tools\n  11) %sERASE EVERYTHING%s\n   0) Exit\n' "$C_R" "$C_0"
    shared_line
    choose c 11
    case "$c" in
      1) menu_jitsi ;; 2) menu_owncloud ;; 3) menu_openvpn ;; 4) menu_wireguard ;;
      5) menu_security ;; 6) menu_fail2ban ;; 7) menu_certs ;; 8) menu_logs ;;
      9) menu_backups ;; 10) menu_tools ;; 11) menu_erase ;;
      0) echo; ok "Bye."; exit 0 ;;
    esac
  done
}

unattended_run() {   # driven by --config answers file
  local comps s rc=0
  comps="$(answer COMPONENTS || true)"
  title "Unattended install"
  if [[ "$(answer SECURE || echo no)" =~ ^(1|y|yes|YES|true)$ ]] && ! gate_ok harden; then run_stage harden || rc=1; fi
  for s in $comps; do
    [[ " ${APPS[*]} " == *" $s "* ]] || { warn "Unknown component in COMPONENTS: $s"; continue; }
    app_installed "$s" && { ok "${STAGE_TITLE[$s]} already installed."; continue; }
    run_stage "$s" || rc=1
  done
  echo; for s in "${APPS[@]}"; do menu_line "-" "$s"; done
  return $rc
}

usage() {
  cat <<EOF
master_script.sh v$MS_VERSION — guided server setup for Ubuntu Server 24.04 / 26.04

  sudo bash master_script.sh                 guided menu (numbers only; Enter = 0 = back)
  sudo bash master_script.sh --status        print the status and exit
  sudo bash master_script.sh --config FILE   unattended install from an answers file
  bash master_script.sh --help | --version

  The menu runs inside tmux: if SSH drops it keeps running; run the same command
  again to return to it. Leave it running on purpose with Ctrl+B then D.
EOF
}

main() {
  case "${1:-}" in
    -h|--help) usage; exit 0 ;;
    -v|--version) echo "$MS_VERSION"; exit 0 ;;
  esac
  [[ $EUID -eq 0 ]] || { err "Run as root: sudo bash $0"; exit 1; }
  ms_init_dirs
  case "${1:-}" in
    --heal)   exec 9>"$MS_LOCK"; flock -n 9 || exit 0; heal_once; exit 0 ;;
    --backup) backup_all >>"$MS_LOG" 2>&1; exit $? ;;
    --status) header; for s in "${APPS[@]}"; do menu_line "-" "$s"; done; comp_status harden; printf '   -) %-15s %s %s\n' "Firewall & SSH" "$(status_icon)" "$SMSG"; exit 0 ;;
    --config) [[ -n "${2:-}" ]] || { usage; exit 1; }; load_answers "$2" || exit 1 ;;
    "") ;;
    *) usage; exit 1 ;;
  esac
  [[ "$(os_id)" == ubuntu ]] || warn "This script targets Ubuntu Server 24.04 / 26.04 (detected: $(os_id) $(os_version))."
  enter_tmux "$@"
  take_lock "${1:-menu}"
  trap 'echo; warn "Interrupted."; exit 130' INT
  log "==== start v$MS_VERSION ===="
  install_self
  repair_apt
  if [[ -n "${MS_UNATTENDED:-}" ]]; then unattended_run; exit $?; fi
  main_menu
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then main "$@"; fi
