# master_script

**One guided bash script that turns a fresh Ubuntu Server 24.04 / 26.04 into a private
communication server: video meetings, file sharing and two kinds of VPN — secured,
backed up and easy to run from simple numbered menus.**

| Component | What you get | Needs a domain? | Firewall ports it adds |
|---|---|---|---|
| **Jitsi Meet** | Video meetings. Hosts log in; guests join with the link and **wait in the lobby until a host admits them**. Pre-join page on. | yes (e.g. `meet.`) | 80/443 (shared) · 10000/udp |
| **ownCloud 10** | Files & sharing with MariaDB + Redis, Marketplace, optional two-factor login. | yes (e.g. `cloud.`) | 80/443 (shared) |
| **OpenVPN** | VPN with `.ovpn` client profiles (angristan/openvpn-install). | **no** | 1194/udp (or your choice) |
| **WireGuard** | Fast VPN with QR codes for phones (angristan/wireguard-install). | **no** | 51820/udp (or your choice) |

Docker and the Nginx web proxy are **installed automatically** when a component needs them.
Nothing is ever locked: install any component, in any order.

---

## Quick start

```bash
sudo bash master_script.sh
```

On the first run the script offers two optional steps:
1. **Secure the server**: firewall, fail2ban, SSH hardening, automatic security updates.
2. **Encrypted daily backups**: you keep the only key.

Then pick a component from the main menu and answer the few questions it asks.

Other ways to run it:

```bash
sudo bash master_script.sh --status
```

```bash
sudo bash master_script.sh --config answers.conf
```

The first prints the status of every component. The second installs components without
questions, using an answers file. That's optional; see *Answers file* below.

---

## How it feels to use

- **Numbers only.** Every menu and every choice is a number. **Enter = 0 = Back**.
  Inside an install, 0 skips an optional step and the install continues.
- **★ marks the recommended choice.** Nothing is forced.
- **Typed inputs show a suggestion in [brackets].** Enter accepts it, `0` goes back.
  The Let's Encrypt e-mail suggests `test@test.com`.
- **Questions first.** Every install asks everything it needs up front, shows a summary to
  confirm, and only then installs. Steps are numbered (`Step 3/4 · Certificate`) and the install ends with a
  check: `✔ GATE PASSED` or `✖ GATE FAILED` + reason → `1) Retry ★ 2) View log
  3) Keep and go back · 0) Roll back`.
- **Survives SSH disconnects.** The menu runs inside `tmux`. If your connection drops,
  it keeps going; run the same command again to return to the same screen. To leave it running
  on purpose: `Ctrl+B` then `D`.
- **One copy at a time.** A second login is offered to reattach. The lock is released
  automatically on exit, crash or reboot, so it never gets stuck.
- **Resumes after interruptions.** An install that stopped (reboot, killed process) is
  remembered: `1) Resume ★ · 2) Roll back · 0) Decide later`. An interrupted apt is repaired
  automatically.

### Main menu

```
╔══════════════════════════════════════════════════════════════╗
║  MASTER SCRIPT v3.3.6 | Ubuntu 24.04 | server                ║
╚══════════════════════════════════════════════════════════════╝
   1) Jitsi Meet      ✅ meet.example.com · 4 containers
   2) ownCloud        ⚠  cloud.example.com · certificate expires in 9 days
   3) OpenVPN         ❌ not installed
   4) WireGuard       ✅ 51820/udp · 3 client(s)
   5) Firewall & SSH  ✅ ufw on · fail2ban 5 jails · ssh :22
   6) fail2ban        ✅ 5 jail(s)
   7) Certificates
   8) Logs
   9) Backups & restore  encrypted · daily 03:30
  10) Tools
  11) ERASE EVERYTHING
   0) Exit
  Shared parts: Docker ✅ · Web proxy ✅   (installed automatically when needed)
  Choose [0]:
```

Each component menu ends the same way: **8 = Logs · 9 = Uninstall · 0 = Back**.

---

## Installing a component: questions first, then the install

Nothing is installed or changed until you confirm the summary.

| Step | Jitsi / ownCloud | OpenVPN / WireGuard |
|---|---|---|
| 1 · Questions | Public IP (first time) · **domain + DNS check right away** (`1) Check again ★ · 2) Continue anyway · 0) Back`) · e-mail (first time, `test@test.com` suggested) · admin user / password · guests or 2FA / upload size (Jitsi media port is automatic: 10000/udp, or the next free one) | Public IP (first time) · protocol / port · client DNS · address clients connect to · first client · profile password |
| Summary | Every answer (passwords hidden) → `1) Start the install ★ · 2) Change an answer · 0) Back` | same |
| 2 · Prerequisites | packages, Docker, web proxy (80/443), installed automatically | packages only |
| 3 · Certificate | its own Let's Encrypt certificate | not needed |
| 4 · Install & check | pinned version · firewall rules · **health check** | angristan installer · **health check** · then the first client's QR code, alone on a clean screen, until you press Enter |

```
 Summary — Jitsi Meet
    Domain                       meet.example.com  (✔ points to 203.0.113.10)
    Media port                   10000/udp (automatic)
    Host user (starts meetings)  admin
    Host password                •••••••• (set)
    Guests join with the link    yes
    Guests wait in the lobby     yes — a host admits each guest
    Will install                 Docker, web proxy (80/443), certificate, Jitsi (stable-11509-2)

    1) Start the install ★
    2) Change an answer
    0) Back (nothing was installed or changed)
```

Passwords can be typed (asked twice) or generated. A generated password is **shown once and
never stored**.

### Jitsi: guests wait in the lobby

With guests on, the lobby switches itself on as soon as a host joins a meeting. Every guest then
waits until a host clicks **Admit**. If the host leaves, guests already inside stay; new guests
wait until a host logs in again. No guest is ever made a host. Another logged-in host who joins
after the first one also waits briefly in the lobby until admitted.
Switch it in **Jitsi › 5) Guests & lobby** (applies to new meetings).

### New server: Ubuntu's automatic updates

Right after the first boot, Ubuntu installs security updates in the background and locks the
package system. The script waits for that ("Waiting for Ubuntu's automatic updates to finish",
up to 15 minutes) instead of failing, and every package step waits for the lock too.
If a step still fails, its exact error lines are shown on screen (secrets masked) with what
they mean, for example:

```
  ✖ Installing basic tools (exit 100)
      │ E: Could not get lock /var/lib/dpkg/lock-frontend. It is held by process 1234 (unattended-upgr)
      What it means: Another program is installing packages (on a new server: Ubuntu's automatic updates). Wait a few minutes, then Retry.
```

### Jitsi and ownCloud on the same server

Jitsi's video bridge has a small internal API that Jitsi publishes on `127.0.0.1:8080` by
default — the port ownCloud uses. The script puts that API on `127.0.0.1:8090` (or the next free
port) instead. A Jitsi installed by an older version is moved automatically when you install
ownCloud, and Jitsi's health check (**Internal ports**) moves it too. Only the bridge restarts.

### Health check after every install

Every install (Jitsi, ownCloud, OpenVPN, WireGuard, hardening) ends with a health check. It is
also in each component's menu (**Health check**) and in **Firewall & SSH › 6**.

1. **Check** containers or services (running, not restarting), the app on its local port, the
   web proxy, the certificate, the website over HTTPS and the firewall rules.
2. **On a failure, fix automatically**: data-folder ownership, start or restart what stopped,
   web proxy repair, missing certificate, firewall rules. Then check again.
3. **Still failing**: the failed check, the **exact error lines** from that container or
   service log (secrets masked), what the error means, and what to do next.

```
  Health check · Jitsi Meet
    ✔ Docker                 running
    ✖ Containers             ms-jitsi-web-1 restarting
    ✖ Jitsi web (local)      nothing answers on 127.0.0.1:8000 — the app is not up
➜ Troubleshooting automatically…
  ✔ Fixing Jitsi folder permissions (containers run as uid 1000)
  ✔ Restarting Jitsi
  Checking again:
    ✔ Containers             4/4 running
    ✔ Website                https://meet.example.com answers 200
✔ Jitsi Meet is healthy (fixed automatically).
```

---

## Firewall: who can reach which port

**Main menu › 5) Firewall & SSH** has everything for the firewall:

```
5) Firewall & SSH
   1) Secure the server (guided)
   2) Firewall on / off & status
        Status ✅ ON / ❌ OFF · defaults · "9 (5 open to everyone · 3 restricted · 1 block)"
        1) Turn the firewall ON (your SSH port is checked first) / OFF (type OFF)
   3) Firewall rules — who can reach which port
        PORT       WHO CAN REACH IT                    OWNER
        22/tcp     only 203.0.113.7, 198.51.100.0/24   SSH
        443/tcp    everyone                            web proxy
        10000/udp  everyone                            Jitsi
        BLOCKED    192.0.2.66 → all ports              block
        1) Show the raw rules        5) Block an IP or network (all ports / one port)
        2) Rules by component        6) Unblock an IP or network
        3) Open a port (or range)    7) Delete a rule
        4) Restrict a port to chosen IPs (allow-list: add / remove / open to everyone)
        8) Re-apply rules for installed components (keeps allow-lists and blocks)
        9) Rule for an IP: IP → one port/range or ALL ports → Allow or Deny → summary
       10) IP rules: list, pick one to remove
   4) SSH settings · 5) Automatic security updates
```

- **Allow-lists belong to a port.** Restrict a port to chosen IPs or networks and everyone else is
  refused, because the firewall's default is *deny incoming*. Reinstalling a component or
  re-applying rules keeps the restriction; Docker route rules follow it too.
- **Blocks are placed first**, so a blocked IP stays blocked even on a port open to everyone.
- **Port ranges** are supported, e.g. `40000-40100/udp`.
- **Rule for an IP** (9): type the IP or network, choose one port/range (TCP, UDP or both) or
  ALL ports, then Allow or Deny. Allowing an IP on ALL ports makes it fully trusted (a warning is
  shown). Deny rules go first and also cover ports published by Docker (e.g. Jitsi's media port).
  List and remove them in **IP rules** (10).
- **Lockout protection:**
  - restricting the SSH port always keeps the IP you're connected from
  - your own IP can't be removed from the SSH list or blocked, and an IP rule can't deny your
    own address on the SSH port (or on all ports)
  - the last SSH rule can't be deleted
  - turning the firewall on allows SSH first
  - turning it off needs `OFF` typed and leaves a local alert

### Rules belong to components

Every rule carries its owner (`ms:<component>`). Rules are added when a component installs
and removed when it is uninstalled, **unless another installed component still uses the same
port**.

| Rule | Owner | Removed on uninstall only when… |
|---|---|---|
| SSH port/tcp | Firewall & SSH | never (it would lock you out) |
| 80/tcp + 443/tcp | web proxy | no web component (Jitsi / ownCloud) is left |
| 10000/udp | Jitsi | no other component claims it |
| 1194/udp | OpenVPN | no other component claims it |
| 51820/udp | WireGuard | no other component claims it |
| your own rules | custom | never automatically |
| blocks | block | never automatically (6) Unblock) |

Uninstall shows exactly what happens before you confirm:

```
Firewall rules:
  10000/udp → will be removed
  80/443    → KEPT, still used by ownCloud
Its data:  1) Keep the data ★   2) Delete the data   0) Back (cancel)
Type jitsi to confirm:
```

The firewall is switched on only from **Firewall & SSH** (Secure the server, or on/off), never by a
component.

---

## Security & privacy

- **fail2ban:** jails for SSH, repeat offenders, Nginx, and ownCloud failed logins. It has its
  own menu: bans, unbans, whitelist, ban times, jail on/off. **Unban** lists every banned IP
  with its jails and ban time (your own address marked "← you"): pick a number, or Unban ALL,
  then optionally whitelist it so it is never banned again.
- **SSH:** a new port is opened before the old one closes. Key-only login is enabled only after
  you confirm a key login works in a second window.
- **Docker/UFW leak fix:** containers can't open ports past the firewall.
- **No outside "what is my IP" services:** the public IP is read from the server's own routing table.
- **Secrets never logged:** the script logs what it does, never the command lines (which may
  hold passwords).
- **Short log retention:** the script, Nginx and the system journal keep 3 days. Nginx keeps
  **no visitor access logs**.
- **Jitsi without third parties:** no Gravatar or external requests, no public STUN server, and
  no peer-to-peer, so participants never see each other's IP.
- **ownCloud without phone-home:** the update checker is off.
- **Alerts stay local:** they show on the dashboard and in the SSH login message. Nothing is sent anywhere.
- **Wipe traces** (Tools): clears the script's logs, root's shell history, temporary files
  and old backups. The components keep working.

- **Self-repairing web proxy:** before every reload the Nginx configuration is tested. Common
  breakages are repaired automatically: a setting Ubuntu's `nginx.conf` already has (Ubuntu
  26.04), a site whose certificate was deleted, broken links, or a missing default certificate.
  If something still fails, the real Nginx error is shown.
- **Let's Encrypt is asked only when it can succeed:** the script first checks locally that port 80
  serves the challenge folder for the domain. Let's Encrypt allows only 5 failed tries per hour.

> Let's Encrypt certificates are published in public Certificate Transparency logs, so a
> domain you use for Jitsi or ownCloud becomes publicly visible. VPNs need no domain.

---

## Backups & restore (encrypted)

- Uses [age](https://github.com/FiloSottile/age) with a **key pair**. The server keeps only the
  public key, so it can lock backups by itself every night but **can't open them**.
- The **private key is shown once** at setup. Save it on your own device; it's never written
  to the server.
- **Daily automatic backups** (time of your choice), keeping the last 7 per component.
- **Backed up:** ownCloud database + config (user files optional), Jitsi config + users,
  OpenVPN and WireGuard server keys + client profiles, script settings and certificates.
- **Restore:** paste the private key (it's held in memory only), pick a backup, and the
  component is stopped, restored, started and checked.

---

## Tools

| Tool | What it does |
|---|---|
| Server report | URLs, ports, users, file locations, certificate dates, on screen only |
| Disk & Docker cleanup | Disk usage, remove unused images and containers, clean packages |
| Self-healing | Every 5 minutes: restarts a stopped component and raises a local alert |
| Upgrade check | Installed/pinned versions vs. newest upstream (upgrade from each component's menu) |
| Answers file export | Your setup without passwords, for `--config` on another server |
| Wipe traces | See *Security & privacy* |
| Alerts | View and clear local alerts |

### Answers file (optional)

```ini
COMPONENTS="jitsi wireguard"
SECURE=yes
LE_EMAIL=test@test.com
JITSI_DOMAIN=meet.example.com
JITSI_PORT=10000          # optional: never asked, 10000/udp or the next free port
JITSI_ADMIN=admin
JITSI_GUESTS=yes
JITSI_LOBBY=yes           # optional: guests wait until a host admits them (default)
WIREGUARD_PORT=51820
WIREGUARD_DNS=cloudflare
WIREGUARD_CLIENT=phone
```

Missing values fall back to defaults. Missing passwords are generated and shown once.
The file is read as plain `KEY=VALUE` text and is never executed.

---

## Pinned, tested versions

| Component | Version |
|---|---|
| docker-jitsi-meet | `stable-11509-2` (IPv6 off inside Docker: `ENABLE_IPV6=0`) |
| ownCloud | `10.16.8` (MariaDB `10.11`, Redis `7`) |
| angristan/openvpn-install | commit `b330a02` |
| angristan/wireguard-install | commit `76c22c1` |

The Jitsi and ownCloud menus have **7) Upgrade**. It shows the newest upstream version, warns
if it hasn't been tested, and takes a backup first. OpenVPN and WireGuard software updates
arrive through automatic security updates.

---

## Before you run

- A fresh Ubuntu Server 24.04 or 26.04 with a public IPv4 address, root/sudo, ≥ 10 GB free disk.
- 4 GB+ RAM if you run Jitsi and ownCloud together (8 GB recommended).
- For Jitsi / ownCloud only: a DNS **A record** for the component's subdomain pointing to the server.
- Your cloud provider's firewall (if any) open for the ports in the table above and your SSH port.
- A server snapshot is a good idea before the first run.

## Where things live on the server

| Path | Contents |
|---|---|
| `/etc/master_script/` | settings, status checks, config backups, local alerts |
| `/opt/master_script/<component>/` | compose files and settings |
| `/root/ovpn-clients/` · `/root/wg-clients/` | VPN client profiles |
| `/var/backups/master_script/` | encrypted backups (`*.tar.gz.age`) |
| `/var/log/master_script.log` | log of every run (kept 3 days, no secrets) |

## Erase everything

Menu **11**. Type `ERASE EVERYTHING`, then a 10-second countdown that any key cancels.
It removes every component, Docker, Nginx, certificates, backups and the script's files.
The firewall stays on and your SSH port stays open.

## User guide

The illustrated guide with the full menu tree is in [`docs/user-guide.html`](docs/user-guide.html).
Download it and open it in a browser.
