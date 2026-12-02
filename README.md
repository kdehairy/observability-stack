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

All critical parameters are chosen via a Kconfig-driven menu (`make menuconfig`) and written to `.config`:
- **DATA_DIR**: Directory for persistent volumes (default: repo directory)
- **SYSTEM_USER**: System username all containers run as (default: `monitoring`); PUID/PGID are resolved from this user, not prompted directly
- **DNS_SERVERS**: DNS server(s), comma-separated (default: `1.1.1.1`)
- **GRAFANA_PASSWORD**: Grafana admin password (default: `admin`)
- **Service ports**: Prometheus (9090), Grafana (3000), Blackbox Exporter (9115), Alertmanager (9093), Loki (3100), Fluent Bit (514)

`BASE_DIR` is not prompted — it's set automatically from the repo's location.

**Important**: `.config` is then translated by `sudo make config` into `/etc/monitoring/monitoring.conf` with permissions 600 — readable only by the system user to protect sensitive information.

## Installation

Two steps, run in order:

1. `make menuconfig` — as your normal user. Opens a curses menu to choose parameters and writes `.config`. Requires `python-kconfiglib` (`sudo pacman -S python-kconfiglib`).
2. `sudo make install` — as root. Translates `.config` into `/etc/monitoring/monitoring.conf` (permissions 600, owned by the configured system user), creates the external `monitoring_network` Docker network, creates `prometheus.service`, `grafana.service`, `fluent-bit.service`, `loki.service`, `alertmanager.service`, and `blackbox-exporter.service` systemd units, and creates Prometheus rules directory, Grafana configs, Alertmanager configs, and data directories with correct ownership. Does **not** enable or start any service automatically.

**Next steps after installation:**
- Start everything: `sudo make start-all` (or `sudo systemctl enable --now <unit>...` per unit for boot-persistent enablement)
- View logs: `sudo journalctl -u <unit>.service -f` per container

## Configuration Files

### Prometheus (`prometheus/etc/prometheus/prometheus.yml`)
- Scrapes: homeassistant.home:8123 (`/api/prometheus`), telegraf.cloud.home:9292 (`/metrics`), ai.home:9100, ai.home:5000
- `ai-llama` job: llama.cpp router metrics at `model.cloud.home/metrics`, one target per router model preset (currently just `Baloza-v0.3`), passed as `?model=<name>&autoload=false` so a scrape never loads or evicts a model. Add/remove a target when presets change in ai-stack's `services/llama/models.ini`; a target for a preset that no longer exists returns HTTP 400 and shows as `up=0`
- `tang` job: Blackbox probe of the Tang server on the Pi (`tango`, `http://192.168.50.82/adv`, module `http_tang_adv`), every 30s. The NUC unlocks its disk through Tang at boot, and the Pi's firewall only lets this host reach port 80, so the probe tests the exact path the NUC's initramfs uses
- `tango-node` job: node_exporter on the Pi (`192.168.50.82:9100`, every 60s). It's installed by `homelab/Tang/ansible` (`site.yml --tags monitoring,firewall`), whose firewall opens 9100 to this host only. Both Tang jobs label their series `instance="tango"`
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
All Nginx site configs must be symlinked to `/etc/nginx/sites-enabled/` on the host for nginx to load them
- Sites with `listen 443 ssl` (`homeassistant.conf`, `openwebui.conf`) share SSL/HTTP2 settings via `nginx/snippets/ssl-params.conf`, which must also be symlinked to `/etc/nginx/snippets/ssl-params.conf` on the host

## Volume Mappings

All services bind mount `${BASE_DIR}`/`${DATA_DIR}` directories directly into their `docker run` invocation (no Compose volumes):
- `prometheus/etc/prometheus/` → container `/etc/prometheus`
- `prometheus/prometheus/` → container `/prometheus` (TSDB)
- `grafana/var/lib/grafana/` → container `/var/lib/grafana`
- `grafana/etc/grafana/` → container `/etc/grafana`
- `grafana-dashboards/` → container `/var/lib/grafana-dashboards` (read-only)
- `blackbox-exporter/config/` → container `/config`
- `alertmanager/config/` → container `/etc/alertmanager`
- `alertmanager/` (data dir) → container `/alertmanager`
- `fluent-bit/etc/fluent-bit/` → container `/etc/fluent-bit`
- `fluent-bit/` (data dir) → container `/var/log/fluent-bit`
- `loki/etc/loki/` → container `/etc/loki`
- `loki/chunks` (data dir) → container `/etc/loki/chunks`
- `loki/rules` (data dir) → container `/etc/loki/rules`

## Network Configuration

`monitoring_network` is an externally-managed Docker network (created by `sudo make network`/`install`), shared by all six standalone containers so they can resolve each other by container name: Prometheus and Loki reach `alertmanager`; Prometheus reaches `blackbox-exporter`; Grafana and Fluent Bit reach `loki`.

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

Host firewall managed by `nftables.conf`:
- Default input policy: **drop**
- LAN (`192.168.50.0/24`): SSH (22), HTTP (80), internal ports (8181, 9292)
- HTTPS (443): open to all
- Docker bridge forwarding explicitly permitted
- Apply firewall rules: `sudo nft -f nftables.conf`

## Quick Commands

```bash
# Start/stop everything at once
sudo make start-all
sudo make stop-all

# Per-unit systemd control
sudo systemctl enable --now prometheus.service
sudo systemctl status prometheus.service
sudo journalctl -u prometheus.service -f
```

## Service Management

Control via systemd unit files or Makefile:
- **Config**: `sudo make config` - creates `/etc/monitoring/monitoring.conf` (600 permissions)
- **Network**: `sudo make network` - creates the external `monitoring_network` Docker network
- **Service file**: `sudo make service` - renders and installs all six systemd units
- **Firewall**: `sudo nft -f nftables.conf` - applies firewall rules (requires network interface input)
- **Start/stop everything**: `sudo make start-all` / `sudo make stop-all`
- **Per-service install/uninstall**: `make install-<name>` / `make uninstall-<name>` for `prometheus`, `grafana`, `fluent-bit`, `loki`, `alertmanager`, `blackbox-exporter`
- Operations: use `systemctl`/`journalctl` directly on individual units
