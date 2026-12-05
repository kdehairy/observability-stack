# Monitoring Stack

## Overview

Home monitoring stack. Every service runs as a standalone Docker container managed by its own systemd unit — there is no Docker Compose involved:
- **Prometheus** (port 9090): metrics collection from multiple targets (homeassistant, cloud, AI services). `prometheus.service`
- **Grafana** (port 3000): admin password configurable (default: admin). `grafana.service`
- **Blackbox Exporter** (port 9115): HTTP and ICMP probes. `blackbox-exporter.service`
- **Alertmanager** (port 9093): alert routing and notifications. `alertmanager.service`
- **Fluent Bit** (host port 514, internal 5140): receives syslog and forwards to Loki. `fluent-bit.service`
- **Loki** (port 3100): log aggregation and storage. `loki.service`

## Parameterized Configuration

All parameters are chosen via a Kconfig-driven menu (`make menuconfig`) and written to `.config` (gitignored: it holds the Grafana password). The Ansible playbook reads `.config` on your workstation (`ansible/inventory/group_vars/all.yml`):
- **INSTALL_DIR**: where configs are installed on the host and mounted from (default: `/opt/observability`). Holds no runtime data
- **DATA_DIR**: directory for persistent volumes (Prometheus TSDB, Grafana DB, Loki chunks, Alertmanager state). On the NUC: `/home/prometheus/data`
- **SYSTEM_USER**: unprivileged user all containers run as, so they don't run as root or your login user (default: `monitoring`; on the NUC: `prometheus`). Created as a nologin system user if missing; an existing user is used as-is. PUID/PGID are looked up from it
- **LAN_INTERFACE**: the host's wired LAN interface (the NUC also has wifi). nftables forwards container traffic out through it. Required
- **DNS_SERVERS**: DNS server(s), comma-separated (default: `1.1.1.1`)
- **GRAFANA_PASSWORD**: Grafana admin password, only used when Grafana creates its database. On the host it's in a root-only 0600 env file (`INSTALL_DIR/grafana/grafana.env`), not in the unit
- **Service ports**: Prometheus (9090), Grafana (3000), Blackbox Exporter (9115), Alertmanager (9093), Loki (3100), Fluent Bit (514)

## Installation

Deployed with Ansible from your workstation over SSH, like `homelab/tang/ansible`. The host is `cloud` (the NUC) in `ansible/inventory/`.

1. `make menuconfig`: choose parameters, writes `.config`. Requires `python-kconfiglib` (`sudo pacman -S python-kconfiglib`)
2. `make check`: dry run, shows a diff of every file the playbook would change. Asks for the host's sudo password
3. `make deploy`: applies `ansible/site.yml`

Pass extra `ansible-playbook` arguments with `ARGS`, e.g. `make deploy ARGS="--tags prometheus"`. Tags: `prometheus`, `grafana`, `loki`, `fluent_bit`, `alertmanager`, `blackbox`, `nginx`, `syslog_ng`, `logrotate`, `fail2ban`, `firewall`.

What the playbook does:
- Checks the settings, creates the system user if missing, creates `monitoring_network`
- Per container: copies its configs from this repo into `INSTALL_DIR`, creates **missing** data dirs (existing data is never chowned, moved or deleted), installs its systemd unit, enables and starts it. A container restarts only when its unit or one of its configs changed (Grafana dashboard changes don't restart Grafana, it rescans them)
- `alertmanager.yml` is rendered from `ansible/roles/observability/templates/alertmanager.yml.j2` and `alertmanager/config/ntfy-template.yml`
- Nginx, syslog-ng, logrotate, fail2ban and the firewall: see below. Each config is checked (`nginx -t`, `syslog-ng --syntax-only`, `fail2ban-client -t`, `logrotate --debug`, `nft -c`) before the service is reloaded

Files are copied, not synced: a file deleted from the repo (e.g. a Prometheus rule file) must also be deleted from `INSTALL_DIR` on the host.

**Migrating from the old Makefile install** (done once, already on the NUC): the old units read `/etc/monitoring/monitoring.conf`. Migrate the containers one tag at a time, then remove that file with `make deploy ARGS="--tags cleanup"`.

- View logs: `sudo journalctl -u <unit>.service -f` per container
- Uninstall: `make uninstall` stops the containers and removes their units and the network. Configs, data and the system user are kept

## Configuration Files

### Prometheus (`prometheus/etc/prometheus/prometheus.yml`)
- Scrapes: homeassistant.home:8123 (`/api/prometheus`), telegraf.cloud.home:9292 (`/metrics`), ai.home:9100, ai.home:5000
- `ai-llama` job: llama.cpp router metrics at `model.cloud.home/metrics`, one target per router model preset (currently just `Baloza-v0.3`), passed as `?model=<name>&autoload=false` so a scrape never loads or evicts a model. Add/remove a target when presets change in ai-stack's `services/llama/models.ini`; a target for a preset that no longer exists returns HTTP 400 and shows as `up=0`
- `tang` job: Blackbox probe of the Tang server on the Pi (`tango`, `http://192.168.50.82/adv`, module `http_tang_adv`), every 30s. The NUC unlocks its disk through Tang at boot, and the Pi's firewall only lets this host reach port 80, so the probe tests the exact path the NUC's initramfs uses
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

### Alertmanager (`alertmanager/config/alertmanager.yml`)
- Routes alerts via `ntfy.sh` webhooks:
  - `kdehairy_uptime_alert` for general alerts
  - `kdehairy_home_monitors` for Grafana-originated alerts
- Within each topic, the `severity` label picks the ntfy priority: `critical` → urgent, `warning` → high, `info` → low, anything else → ntfy's default
- Alert grouping: 30s wait, 5m interval, 4h repeat
- Sends resolved alerts

### Blackbox Exporter (`blackbox-exporter/config/blackbox.yml`)
- HTTP probes for: homeassistant.home:8123, darwish.cloud.home/health, music.home/api/v1/ping
- ICMP probes for: 192.168.50.1
- `http_tang_adv` module: HTTP 200 **and** a body containing `"payload"` (Tang's signed advertisement), so another server answering on that address fails the probe
- WAN ICMP probes (`icmp_wan` module, Prometheus job `blackbox-wan`, every 10s), labelled by `segment`:
  `lan` 192.168.50.1, `isp_gateway` 195.190.228.4 (KPN PPPoE gateway), `isp_core` 195.121.1.34 (KPN DNS),
  `internet` 1.1.1.1 / 8.8.8.8 / 9.9.9.9. Comparing segments shows where latency or loss starts.
  The KPN gateway can change after a PPPoE reconnect; check `nvram get wan0_gateway` on the router if `isp_gateway` starts failing.

### Grafana dashboards (`grafana-dashboards/`)
- Dashboard JSON files here are provisioned into the `Homelab` folder by `grafana/etc/grafana/provisioning/dashboards/homelab.yml` (rescanned every 60s; UI edits are allowed but get overwritten when the file changes)
- `networking.json` (uid `networking`): RTT, packet loss and jitter per `segment` from the `blackbox-wan` probes, the older 30s router probe for long history, and router WAN/PPPoE and mesh/WiFi events from Loki (also shown as annotations)
- `tang.json` (uid `tang`): Tang up/down and response time as seen from the NUC, plus the Pi's uptime (reboots shown as annotations), SoC temperature, CPU, memory, root free space and pending reboot
- Dashboards pick their Prometheus and Loki datasources through the `ds_prometheus`/`ds_loki` variables, so no datasource UIDs are hard-coded

### Nginx Reverse Proxy (on host, not in Docker)
The `nginx` tag copies `nginx/nginx.conf` to `/etc/nginx/nginx.conf`, copies `nginx/sites-available/` and `nginx/snippets/` to `INSTALL_DIR/nginx/`, and symlinks every site into `/etc/nginx/sites-enabled/` and every snippet into `/etc/nginx/snippets/`
- Sites with `listen 443 ssl` (`homeassistant.conf`, `openwebui.conf`) share SSL/HTTP2 settings via `nginx/snippets/ssl-params.conf`

The `syslog_ng` tag installs `syslog-ng/conf.d/*.conf` into `/etc/syslog-ng/conf.d/`, `logrotate` installs `nginx/logrotate.d/monitoring-stack.conf` as `/etc/logrotate.d/monitoring-stack`, and `fail2ban` installs `fail2ban/jail.d/` and `fail2ban/filter.d/` into `/etc/fail2ban/`

## Volume Mappings

All services bind mount `INSTALL_DIR` (configs) and `DATA_DIR` (state) directories directly into their `docker run` invocation (no Compose volumes). The units are templates in `ansible/roles/observability/templates/units/`:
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
- `DATA_DIR/loki/prefix` → container `/loki` (Loki's `path_prefix`: WAL, active TSDB index, cache). Before the Ansible move it was `/etc/loki`, inside the config mount. `tasks/loki_migrate.yml` copies that state over once when `loki_legacy_prefix` is set in the host's vars; the NUC is migrated, so it's no longer set

## Network Configuration

`monitoring_network` is an externally-managed Docker network (created by the playbook), shared by all six standalone containers so they can resolve each other by container name: Prometheus and Loki reach `alertmanager`; Prometheus reaches `blackbox-exporter`; Grafana and Fluent Bit reach `loki`.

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
- LAN (`192.168.50.0/24`): SSH (22), HTTP (80), internal ports (8181, 9292)
- HTTPS (443): open to all
- Docker bridge forwarding explicitly permitted, out through `LAN_INTERFACE` only
- The file starts with `flush ruleset`, which also wipes Docker's NAT rules and fail2ban's table. So after applying it the playbook restarts Docker (the containers come back through their units) and fail2ban (bans are restored)

## Quick Commands

```bash
# From your workstation
make check                          # dry run with diff
make deploy                         # apply everything
make deploy ARGS="--tags grafana"   # one component

# On the host, per unit
sudo systemctl status prometheus.service
sudo systemctl restart prometheus.service
sudo journalctl -u prometheus.service -f
```
