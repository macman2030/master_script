# master_script

A guided, gated bash script for **Ubuntu Server 24.04 / 26.04** that installs and manages:

- **Jitsi Meet**: latest stable docker-jitsi-meet, hosts log in, guests join with the link
- **ownCloud 10**: Docker, MariaDB + Redis, Marketplace, brute-force protection
- **OpenVPN**: angristan/openvpn-install
- **WireGuard**: wg-easy with web UI
- **Nginx + Let's Encrypt** as the single HTTPS entry point, one subdomain per service
- **Hardening**: UFW, fail2ban, SSH hardening, automatic security updates, Docker/UFW leak fix

## User guide

The full illustrated guide (menu tree, stages and gates, ports, uninstall, erase, test results) is in
[`docs/user-guide.html`](docs/user-guide.html). Download it and open it in a browser.

## Run

```bash
sudo bash master_script.sh
```

```bash
sudo bash master_script.sh --status
```

Every run opens with a status dashboard. Stages unlock in order and must pass their gate check:
Pre-flight → Base + Docker → Hardening → Nginx → Domains → Jitsi / ownCloud / OpenVPN / WireGuard.

Navigation: numbers open options, `0`/`b` back, `r` refresh, `l` logs, `q` quit.
The Logs menu (`l`) shows every component's logs, can follow them live, and searches all logs for a word or IP.
Each component opens only its own ports (UFW rules tagged `ms:<component>`) and can be uninstalled
without touching the others (menu `9`). Menu `x` erases everything after typing `ERASE EVERYTHING`
and a 10-second countdown; SSH access is kept.

## Before you run

- DNS A records for each subdomain (e.g. `meet.`, `cloud.`, `vpn.`) pointing to the server
- An e-mail address for Let's Encrypt
- 4 GB+ RAM for Jitsi + ownCloud together
- A working SSH key if you want password login disabled

## Files on the server

| Path | Contents |
|---|---|
| `/etc/master_script/` | state, gates, config backups |
| `/opt/master_script/<component>/` | compose files and settings |
| `/root/ovpn-clients/` | OpenVPN profiles |
| `/var/log/master_script.log` | log of every run |
