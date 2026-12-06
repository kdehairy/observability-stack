# Monitoring Stack

## Overview

Home monitoring stack. Every service is a Podman container defined as a Quadlet (a `.container` file systemd turns into a unit). There is no Docker and no Compose:
- **Rootless**, as `SYSTEM_USER` (`prometheus` on the NUC), in that user's systemd user manager, which runs at boot through linger. Quadlets in `/etc/containers/systemd/users/<uid>/`:
  - **Prometheus** (port 9090): metrics collection from multiple targets (homeassistant, cloud, AI services). `prometheus.service`
  - **Grafana** (port 3000): admin password and `secret_key` come from OpenBao (see below). `grafana.service`
  - **Blackbox Exporter** (port 9115): HTTP and ICMP probes. `blackbox-exporter.service`
  - **Alertmanager** (port 9093): alert routing and notifications. `alertmanager.service`
  - **Loki** (port 3100): log aggregation and storage. `loki.service`
- **Rootful**, a system unit with its Quadlet in `/etc/containers/systemd/`:
  - **Fluent Bit** (port 514 tcp+udp): receives syslog and forwards to Loki. `fluent-bit.service`. It's the one exception because it binds privileged port 514: it runs on the host network, still as `SYSTEM_USER`, with only the `NET_BIND_SERVICE` capability. So only this process may bind a low port, with no system-wide setting and no NAT. It sends to Loki at `127.0.0.1:3100`

## Parameterized Configuration

All parameters are chosen via a Kconfig-driven menu (`make menuconfig`) and written to `.config` (gitignored, mode 0600; `make menuconfig` sets the mode). It holds no secrets. The Ansible playbook reads `.config` on your workstation (`ansible/inventory/group_vars/all.yml`):
- **INSTALL_DIR**: where configs are installed on the host and mounted from (default: `/opt/observability`). Holds no runtime data
- **DATA_DIR**: directory for persistent volumes (Prometheus TSDB, Grafana DB, Loki chunks, Alertmanager state). On the NUC: `/home/prometheus/data`
- **SYSTEM_USER**: unprivileged user all containers run as, so they don't run as root or your login user (default: `monitoring`; on the NUC: `prometheus`). Created as a nologin system user if missing; an existing user is used as-is. PUID/PGID are looked up from it
- **DNS_SERVERS**: DNS server(s), comma-separated (default: `1.1.1.1`)
- **Service ports**: Prometheus (9090), Grafana (3000), Blackbox Exporter (9115), Alertmanager (9093), Loki (3100). Fluent Bit's 514 and its Loki address (`127.0.0.1:3100`) are set in `fluent-bit/etc/fluent-bit/fluent-bit.yaml`

## Secrets (OpenBao)

Grafana's secrets live in OpenBao on the Tang Pi, at `kv/application/grafana`: `admin_password` and `secret_key`. The OpenBao Agent on this host (installed from `homelab/tang/ansible`, `openbao-clients.yml -l cloud`) writes them to `INSTALL_DIR/grafana/grafana.env` (0600, owned by `SYSTEM_USER`). It restarts Grafana when they change. The Quadlet reads that file through `EnvironmentFile=`.
- This playbook never writes `grafana.env`. It stops if the file is missing, so install the agent before the first deploy.
- The same agent writes Alertmanager's ntfy.sh access token (`kv/application/alertmanager`, key `ntfy_token`) to `INSTALL_DIR/alertmanager/config/ntfy-token`, and restarts Alertmanager when it changes. The playbook stops if that file is missing too.
- `GF_SECURITY_ADMIN_PASSWORD` only applies when Grafana creates its database. To change the password later, run `grafana cli admin reset-admin-password` in the container.
- `GF_SECURITY_SECRET_KEY` encrypts what Grafana stores (data source passwords and the like). Never change it casually.
- Layout, access and recipes: `homelab/tang/docs/Homelab secrets in OpenBao.md`.

## Installation

Deployed with Ansible from your workstation over SSH, like `homelab/tang/ansible`. The host is `cloud` (the NUC) in `ansible/inventory/`.

1. `make menuconfig`: choose parameters, writes `.config`. Requires `python-kconfiglib` (`sudo pacman -S python-kconfiglib`)
2. `make check`: dry run, shows a diff of every file the playbook would change. Asks for the host's sudo password
3. `make deploy`: applies `ansible/site.yml`

Pass extra `ansible-playbook` arguments with `ARGS`, e.g. `make deploy ARGS="--tags prometheus"`. Tags: `prometheus`, `grafana`, `loki`, `fluent_bit`, `alertmanager`, `blackbox` (`containers` = all six), `nginx`, `syslog_ng`, `logrotate`, `fail2ban`, `firewall`.

What the playbook does:
- Checks the settings and creates the system user if missing (with a home, where rootless Podman keeps its images)
- Sets up rootless Podman for that user:
  - installs `podman netavark aardvark-dns passt`;
  - gives the user a subordinate uid/gid range if it has none;
  - enables linger, so its user manager starts at boot;
  - writes `~/.config/containers/containers.conf` (pasta address, see Network Configuration);
  - installs the `observability.network` Quadlet
- Per container:
  - pulls its image;
  - copies its configs from this repo into `INSTALL_DIR`;
  - creates **missing** data dirs (existing data is never chowned, moved or deleted);
  - installs its Quadlet and starts it.

  A container restarts only when its Quadlet or one of its configs changed. Grafana dashboard changes don't restart Grafana, it rescans them.
- `alertmanager.yml` is rendered from `ansible/roles/observability/templates/alertmanager.yml.j2` and `alertmanager/config/ntfy-template.yml`
- Nginx, syslog-ng, logrotate, fail2ban and the firewall: see below. Each config is checked (`nginx -t`, `syslog-ng --syntax-only`, `fail2ban-client -t`, `logrotate --debug`, `nft -c`) before the service is reloaded

Files are copied, not synced: a file deleted from the repo (e.g. a Prometheus rule file) must also be deleted from `INSTALL_DIR` on the host.

- Uninstall: `make uninstall` stops the containers and removes their Quadlets and the network. Configs, data, the system user and its images are kept

## Configuration Files

### Prometheus (`prometheus/etc/prometheus/prometheus.yml`)
- Scrapes: homeassistant.home:8123 (`/api/prometheus`), telegraf.cloud.home:9292 (`/metrics`), ai.home:9100, ai.home:5000
- `ai-llama` job: llama.cpp router metrics at `model.cloud.home/metrics`, one target per router model preset (currently just `Baloza-v0.3`), passed as `?model=<name>&autoload=false` so a scrape never loads or evicts a model. Add/remove a target when presets change in ai-stack's `services/llama/models.ini`; a target for a preset that no longer exists returns HTTP 400 and shows as `up=0`
- `tang` job: Blackbox probe of the Tang server on the Pi (`tango`, `http://192.168.50.82/adv`, module `http_tang_adv`), every 30s. The NUC unlocks its disk through Tang at boot, and the Pi's firewall only lets this host reach port 80, so the probe tests the exact path the NUC's initramfs uses
- `openbao` job: Blackbox probe of OpenBao on the same Pi (`https://192.168.50.82:8200/v1/sys/health`, module `http_openbao_health`), every 30s, `instance="tango"`. The probe verifies OpenBao's self-signed certificate, which the playbook copies from `~/homelab-secrets/openbao/tls.crt` on your workstation to `INSTALL_DIR/blackbox-exporter/config/openbao-ca.crt`. The copy is skipped until that file exists
- `tango-node` job: node_exporter on the Pi (`192.168.50.82:9100`, every 60s). It's installed by `homelab/tang/ansible` (`site.yml --tags monitoring,firewall`), whose firewall opens 9100 to this host only. Both Tang jobs label their series `instance="tango"`
- Intervals: 60s (general), 30s (AI targets and blackbox probes)
- Routes alerts to alertmanager:9093
- Reads rules from `/etc/prometheus/rules/*.yml`
- `rules/network_alerts.yml` (all `warning`, per `segment`, 2m window with `for: 3m` so the nightly PPPoE reconnect doesn't fire):
  - `NetworkLatencyHigh`: avg RTT above 20ms (lan), 25ms (isp_gateway/isp_core) or 50ms (internet)
  - `NetworkPacketLoss`: more than 5% of probes failing
  - `NetworkJitterHigh`: RTT standard deviation above 15ms
- `rules/tang_alerts.yml`:
  - `TangDown` (`critical`, 2m): `/adv` probe failing. While it fires, the NUC can't unlock by itself on reboot. `ProbeDown` skips the `tang` job, so this doesn't alert twice
  - `TangHostExporterDown` (`warning`, 5m), `TangHostDiskLow` (`warning`, root below 15% free for 15m), `TangHostTemperatureHigh` (`warning`, SoC above 75°C for 10m)
  - `TangHostRebootRequired` (`info`, 1h): an update needs a reboot. Unattended upgrades on the Pi never reboot it by themselves
- `rules/openbao_alerts.yml`:
  - `OpenBaoSealedOrDown` (`warning`, 15m): sealed, uninitialized or unreachable. After a Pi reboot this is the reminder to unseal (`bao operator unseal` or the web UI)
  - `OpenBaoCertExpiringSoon` (`warning`): OpenBao's certificate expires within 30 days
- `ProbeDown` skips the `tang` and `openbao` jobs, which have their own alerts

### Alertmanager (`alertmanager/config/alertmanager.yml`)
- Routes alerts via `ntfy.sh` webhooks:
  - `kdehairy_uptime_alert` for general alerts
  - `kdehairy_home_monitors` for Grafana-originated alerts
- Both topics are reserved on ntfy.sh. Each webhook sends the account's access token as a Bearer token (`credentials_file: /etc/alertmanager/ntfy-token`, from OpenBao). Without it ntfy.sh answers 403 and nothing is delivered
- Within each topic, the `severity` label picks the ntfy priority: `critical` → urgent, `warning` → high, `info` → low, anything else → ntfy's default
- Alert grouping: 30s wait, 5m interval, 4h repeat
- Sends resolved alerts

### Blackbox Exporter (`blackbox-exporter/config/blackbox.yml`)
- HTTP probes for: homeassistant.home:8123, darwish.cloud.home/health, music.home/api/v1/ping
- ICMP probes for: 192.168.50.1
- `http_tang_adv` module: HTTP 200 **and** a body containing `"payload"` (Tang's signed advertisement), so another server answering on that address fails the probe
- `http_openbao_health` module: HTTP 200 **and** `"sealed": false`, with OpenBao's certificate verified against `/config/openbao-ca.crt`. Sealed (503) and not initialized (501) count as down
- WAN ICMP probes (`icmp_wan` module, Prometheus job `blackbox-wan`, every 10s), labelled by `segment`:
  `lan` 192.168.50.1, `isp_gateway` 195.190.228.4 (KPN PPPoE gateway), `isp_core` 195.121.1.34 (KPN DNS),
  `internet` 1.1.1.1 / 8.8.8.8 / 9.9.9.9. Comparing segments shows where latency or loss starts.
  The KPN gateway can change after a PPPoE reconnect; check `nvram get wan0_gateway` on the router if `isp_gateway` starts failing.

### Grafana dashboards (`grafana-dashboards/`)
- Dashboard JSON files here are provisioned into the `Homelab` folder by `grafana/etc/grafana/provisioning/dashboards/homelab.yml` (rescanned every 60s; UI edits are allowed but get overwritten when the file changes)
- `networking.json` (uid `networking`): RTT, packet loss and jitter per `segment` from the `blackbox-wan` probes, the older 30s router probe for long history, and router WAN/PPPoE and mesh/WiFi events from Loki (also shown as annotations)
- `tang.json` (uid `tang`): Tang up/down and response time as seen from the NUC, plus the Pi's uptime (reboots shown as annotations), SoC temperature, CPU, memory, root free space and pending reboot, and an OpenBao row: unsealed or not, days until its certificate expires, availability
- Dashboards pick their Prometheus and Loki datasources through the `ds_prometheus`/`ds_loki` variables, so no datasource UIDs are hard-coded

### Nginx Reverse Proxy (on host, not in a container)
The `nginx` tag copies `nginx/nginx.conf` to `/etc/nginx/nginx.conf`, copies `nginx/sites-available/` and `nginx/snippets/` to `INSTALL_DIR/nginx/`, and symlinks every site into `/etc/nginx/sites-enabled/` and every snippet into `/etc/nginx/snippets/`
- Sites with `listen 443 ssl` (`homeassistant.conf`, `openwebui.conf`) share SSL/HTTP2 settings via `nginx/snippets/ssl-params.conf`

The `syslog_ng` tag installs `syslog-ng/conf.d/*.conf` into `/etc/syslog-ng/conf.d/`, `logrotate` installs `nginx/logrotate.d/monitoring-stack.conf` as `/etc/logrotate.d/monitoring-stack`, and `fail2ban` installs `fail2ban/jail.d/` and `fail2ban/filter.d/` into `/etc/fail2ban/`

## Volume Mappings

All services bind mount `INSTALL_DIR` (configs) and `DATA_DIR` (state) directories (`Volume=` in their Quadlets, templates in `ansible/roles/observability/templates/quadlets/`). The rootless containers use `UserNS=keep-id`, so uid/gid inside the container equal `SYSTEM_USER`'s on the host, and files keep their owner:
- `INSTALL_DIR/prometheus/etc/prometheus/` → container `/etc/prometheus`
- `DATA_DIR/prometheus/` → container `/prometheus` (TSDB)
- `DATA_DIR/grafana/var/lib/grafana/` → container `/var/lib/grafana`
- `INSTALL_DIR/grafana/etc/grafana/` → container `/etc/grafana`
- `INSTALL_DIR/grafana-dashboards/` → container `/var/lib/grafana-dashboards` (read-only)
- `INSTALL_DIR/blackbox-exporter/config/` → container `/config`
- `INSTALL_DIR/alertmanager/config/` → container `/etc/alertmanager`
- `DATA_DIR/alertmanager/` → container `/alertmanager`
- `INSTALL_DIR/fluent-bit/etc/fluent-bit/` → container `/etc/fluent-bit`
- `DATA_DIR/fluent-bit/` → container `/var/log/fluent-bit`
- `INSTALL_DIR/loki/etc/loki/` → container `/etc/loki`
- `DATA_DIR/loki/chunks`, `DATA_DIR/loki/rules`, `DATA_DIR/loki/compactor` → container `/etc/loki/chunks`, `/etc/loki/rules`, `/etc/loki/compactor`
- `DATA_DIR/loki/prefix` → container `/loki` (Loki's `path_prefix`: WAL, active TSDB index, cache)

## Network Configuration

`monitoring_network` is a rootless Podman network (the `observability.network` Quadlet), shared by the five rootless containers so they resolve each other by container name (aardvark-dns): Prometheus and Loki reach `alertmanager`; Prometheus reaches `blackbox-exporter`; Grafana reaches `loki` and `prometheus`. Fluent Bit is on the host network and reaches Loki at `127.0.0.1:3100`.

The network lives in `SYSTEM_USER`'s own network namespace, so Podman adds no rules to the host firewall:
- **Published ports** are ordinary sockets of that user on the host, filtered by nftables' `input` chain.
- **Outbound traffic** leaves through host sockets (pasta) with the host's own IP, which the router's VPN exemption and the WAN probes rely on.
- **The host's own LAN IP:** by default pasta gives the namespace a copy of that IP, which would make it unreachable from the containers (`telegraf.cloud.home` resolves to it). So `~/.config/containers/containers.conf` gives pasta a separate address (`podman_pasta_options` in the role defaults).

Services also resolve via `.local` and `.cloud.home` FQDNs on the host's DNS:
- `homeassistant.home:8123` (Prometheus, Home Assistant)
- `telegraf.cloud.home:9292` (Telegraf)
- `ai.home:9100` (Node exporter)
- `ai.home:5000` (AMD GPU exporter)
- `192.168.50.82` (Tang Pi, `tango`): `/adv` on port 80 via Blackbox, node_exporter on 9100. By IP, as the Pi has no DNS name here
- `grafana.cloud.home` (via Nginx)
- `prometheus.cloud.home` (via Nginx)
- `192.168.50.0/24` LAN for ICMP probes (Blackbox Exporter)

## Firewall

Host firewall from `ansible/roles/observability/templates/nftables.conf.j2`, installed by the `firewall` tag to `/etc/nftables.conf` (checked with `nft -c` first):
- Default input policy: **drop**
- LAN (`192.168.50.0/24`): SSH (22), HTTP (80), internal ports (8181, 9292), syslog (514 tcp+udp, Fluent Bit)
- HTTPS (443): open to all
- The containers' other ports (9090, 3000, …) stay closed to the LAN; nginx reaches them on 127.0.0.1
- Forward: policy drop, no rules. This host routes nothing; rootless Podman needs no forwarding or NAT
- The file starts with `flush ruleset`, which also wipes fail2ban's table, so after applying it the playbook restarts fail2ban (bans are restored)

## Quick Commands

```bash
# From your workstation
make check                          # dry run with diff
make deploy                         # apply everything
make deploy ARGS="--tags grafana"   # one component

# On the host: rootless containers (SYSTEM_USER's user manager)
sudo systemctl --user -M prometheus@ status prometheus.service
sudo systemctl --user -M prometheus@ restart prometheus.service
sudo journalctl --user -M prometheus@ -u prometheus.service -f
sudo -u prometheus XDG_RUNTIME_DIR=/run/user/$(id -u prometheus) podman ps

# On the host: Fluent Bit (rootful system unit)
sudo systemctl status fluent-bit.service
sudo journalctl -u fluent-bit.service -f
sudo podman ps
```

Quadlet units are generated, so `systemctl enable` doesn't apply to them: their `[Install]` section starts them at boot.
