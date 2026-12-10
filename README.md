# Monitoring Stack

Monitoring stack on `cloud`, as Podman Quadlets:

| Service | Port | Runs as |
|---|---|---|
| Prometheus | 9090 | rootless (`prometheus` user) |
| Grafana | 3000 | rootless |
| Loki | 3100 | rootless |
| Alertmanager | 9093 | rootless |
| Blackbox Exporter | 9115 | rootless |
| Fluent Bit (syslog → Loki) | 514 tcp+udp | rootful, host network |

Also managed on the host: nginx (reverse proxy), certbot (Let's Encrypt), syslog-ng, logrotate, fail2ban, nftables.

## Settings

`ansible/inventory/host_vars/cloud.yml`:
- `install_dir`: configs, mounted into the containers (`/opt/observability`)
- `data_dir`: persistent state (`/home/prometheus/data`)
- `monitoring_user`: user the containers run as (`prometheus`)
- `dns_servers`, `ports`
- `certbot_domains`: one Let's Encrypt certificate per domain, issued over DNS-01 through Cloudflare, under `/etc/letsencrypt/live/<domain>/`. Every deploy runs certbot, but it sends no request while a certificate has more than 30 days left. The package's `certbot-renew.timer` renews them, and a deploy hook reloads nginx after each renewal.
- `certbot_email`: only used to register an ACME account if the host has none

## Secrets

From OpenBao, written by the OpenBao Agent (`homelab/tango/ansible`, `openbao-clients.yml -l cloud`). The deploy fails without them:
- `kv/application/grafana` (`admin_password`, `secret_key`) → `INSTALL_DIR/grafana/grafana.env`
- `kv/application/alertmanager` (`ntfy_token`) → `INSTALL_DIR/alertmanager/config/ntfy-token`
- `kv/application/certbot` (`cloudflare_api_token`, Zone:DNS:Edit) → `/etc/letsencrypt/cloudflare.ini`

The admin password only applies to a new Grafana database; change it with `grafana cli admin reset-admin-password`. Never change `secret_key` (encrypts stored credentials). See `homelab/tango/docs/Homelab secrets in OpenBao.md`.

## Deploy

```bash
make check                          # dry run with diff (sudo password from ~/.secrets/cloud.sudo-password)
make deploy                         # apply everything
make deploy ARGS="--tags grafana"   # one component
make uninstall                      # remove containers and units; configs, data and user are kept
```

Tags: `prometheus`, `grafana`, `loki`, `fluent_bit`, `alertmanager`, `blackbox` (`containers` = all six), `certbot`, `nginx`, `syslog_ng`, `logrotate`, `fail2ban`, `firewall`.

Files are copied, not synced: a file removed from the repo must be deleted from `INSTALL_DIR` by hand.

## Monitoring

**Prometheus scrapes:** Home Assistant (`homeassistant.home:8123`), Telegraf (`telegraf.cloud.home:9292`), `ai.home` node exporter (9100) and AMD GPU exporter (5000), and tango's node exporter (`192.168.50.82:9100`).
- `ai-llama`: llama.cpp router at `model.cloud.home/metrics`, one target per model preset (`?model=<name>&autoload=false`). Keep in sync with ai-stack's `services/llama/models.ini`; a removed preset shows as `up=0`.

**Blackbox probes:**
- `blackbox-probes`: HTTP to Home Assistant, OpenWebUI (`darwish.cloud.home/health`) and llama.cpp (`model.cloud.home/health`); ICMP to the router. Each target has a `name` label, which ProbeDown uses as its notification title (`llama.cpp is down`), so give a new target one too.
- `tang`: `http://192.168.50.82/adv`, must return the advertisement (`cloud` unlocks its disk through it at boot)
- `openbao`: `https://192.168.50.82:8200/v1/sys/health`, up only when unsealed; cert verified against `~/homelab-secrets/openbao/tls.crt`
- `blackbox-wan` (ICMP every 10s, by `segment`): `lan` 192.168.50.1, `isp_gateway` 195.190.228.4, `isp_core` 195.121.1.34, `internet` 1.1.1.1/8.8.8.8/9.9.9.9. If `isp_gateway` fails after a PPPoE reconnect, check `nvram get wan0_gateway` on the router

**Alerts** (`prometheus/etc/prometheus/rules/`):

| Alert | Severity | Fires when |
|---|---|---|
| `NetworkLatencyHigh` | warning | avg RTT > 20ms lan, 25ms isp, 50ms internet |
| `NetworkPacketLoss` | warning | > 5% probes lost |
| `NetworkJitterHigh` | warning | RTT stddev > 15ms |
| `TangDown` | critical | `/adv` probe failing 2m; NUC can't unlock on reboot |
| `TangHostExporterDown` | warning | exporter down 5m |
| `TangHostDiskLow` | warning | root < 15% free for 15m |
| `TangHostTemperatureHigh` | warning | SoC > 75°C for 10m |
| `TangHostRebootRequired` | info | reboot needed (never reboots itself) |
| `OpenBaoSealedOrDown` | warning | sealed or unreachable 15m; unseal after a reboot |
| `OpenBaoCertExpiringSoon` | warning | cert expires within 30 days |
| `ProbeDown` | — | any other probe failing |

Network alerts use `for: 3m` so the nightly PPPoE reconnect doesn't fire them.

**Alertmanager** → ntfy.sh topics `kdehairy_uptime_alert` and `kdehairy_home_monitors` (Grafana alerts). Severity → priority: critical = urgent, warning = high, info = low. Groups: 30s wait, 5m interval, 4h repeat; resolved alerts sent. The notification title is the rule's `summary` annotation, so give every rule one that says what is wrong and where; the `description` is the firing body, so make it about what to do.

**Grafana dashboards** (`grafana-dashboards/`, `Homelab` folder; UI edits are overwritten when the file changes):
- `networking`: RTT, loss and jitter per WAN segment, plus router WAN/PPPoE and WiFi events from Loki
- `tang`: Tang availability, host health, OpenBao seal state and cert expiry

## Network and firewall

- Rootless containers share `monitoring_network` and reach each other by name; Fluent Bit reaches Loki at `127.0.0.1:3100`.
- nftables: input policy drop. LAN (`192.168.50.0/24`): SSH, HTTP, 514, 8181, 9292. HTTPS: all. Container ports only through nginx (`grafana.cloud.home`, `prometheus.cloud.home`, …). No forwarding.

## On the host

```bash
# rootless containers
sudo systemctl --user -M prometheus@ status prometheus.service
sudo journalctl --user -M prometheus@ -u prometheus.service -f
sudo -u prometheus XDG_RUNTIME_DIR=/run/user/$(id -u prometheus) podman ps

# Fluent Bit
sudo systemctl status fluent-bit.service
sudo journalctl -u fluent-bit.service -f
```
