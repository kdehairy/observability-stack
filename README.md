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
- `certbot_domains`: one Let's Encrypt certificate per domain, issued over DNS-01 through Cloudflare, under `/etc/letsencrypt/live/<domain>/` (`homeassistant`, `darwish`, `baloza`). Every deploy runs certbot, but it sends no request while a certificate has more than 30 days left. The package's `certbot-renew.timer` renews them, and a deploy hook reloads nginx after each renewal. WAN `:80` is closed by nftables, so DNS-01 is the only working challenge type — nothing here needs to be reachable from the internet to get or renew a certificate.
- `certbot_email`: only used to register an ACME account if the host has none

## Secrets

From OpenBao, written by the OpenBao Agent (`homelab/tango/ansible`, `openbao-clients.yml -l ai,cloud`). The deploy fails without them:
- `kv/application/grafana` (`admin_password`, `secret_key`) → `INSTALL_DIR/grafana/grafana.env`
- `kv/application/alertmanager` (`ntfy_token`) → `INSTALL_DIR/alertmanager/config/ntfy-token`
- `kv/application/certbot` (`cloudflare_api_token`, Zone:DNS:Edit) → `/etc/letsencrypt/cloudflare.ini`
- `kv/application/llama` (`api_key`) → `INSTALL_DIR/prometheus/etc/prometheus/llama-api-key` — the Bearer key Prometheus sends when scraping llama.cpp, which requires it on everything except `/health`. Re-read on every scrape, so rotating it needs no Prometheus restart.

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
- `ai-llama`: llama.cpp router at `model.cloud.home/metrics`, one target per model preset (`?model=<name>&autoload=false`). Keep in sync with ai-stack's `services/llama/models.ini`; a removed preset shows as `up=0`. The scrape authenticates with `authorization.credentials_file: /etc/prometheus/llama-api-key` — llama.cpp requires its API key on `/metrics` too, so an empty or stale file means `up=0` with a 401 upstream. Nothing alerts on that for this job yet.

**Blackbox probes:**
- `blackbox-probes`: HTTP to Home Assistant, OpenWebUI (`darwish.cloud.home/health`) and llama.cpp (`model.cloud.home/health`); ICMP to the router. Each target has a `name` label, which ProbeDown uses as its notification title (`llama.cpp is down`), so give a new target one too.
- `tang`: `http://192.168.50.82/adv`, must return the advertisement (`cloud` and `ai` unlock their disks through it at boot)
- `openbao`: `https://192.168.50.82:8200/v1/sys/health`, up only when unsealed; cert verified against `~/homelab-secrets/openbao/tls.crt`
- `blackbox-wan` (ICMP every 10s, by `segment`): `lan` 192.168.50.1, `isp_gateway` 195.190.228.4, `isp_core` 195.121.1.34, `internet` 1.1.1.1/8.8.8.8/9.9.9.9. If `isp_gateway` fails after a PPPoE reconnect, check `nvram get wan0_gateway` on the router

**Alerts** (`prometheus/etc/prometheus/rules/`):

| Alert | Severity | Fires when |
|---|---|---|
| `NetworkLatencyHigh` | warning | avg RTT > 20ms lan, 25ms isp, 50ms internet |
| `NetworkPacketLoss` | warning | > 5% probes lost |
| `NetworkJitterHigh` | warning | RTT stddev > 15ms |
| `TangDown` | critical | `/adv` probe failing 2m; NUC and AI box can't unlock on reboot |
| `TangHostExporterDown` | warning | exporter down 5m |
| `TangHostDiskLow` | warning | root < 15% free for 15m |
| `TangHostTemperatureHigh` | warning | SoC > 75°C for 10m |
| `TangHostRebootRequired` | info | reboot needed (never reboots itself) |
| `OpenBaoSealedOrDown` | warning | sealed or unreachable 15m; unseal after a reboot |
| `OpenBaoCertExpiringSoon` | warning | cert expires within 30 days |
| `ProbeDown` | — | any other probe failing |

Network alerts use `for: 3m` so the nightly PPPoE reconnect doesn't fire them.

**Alertmanager** → ntfy.sh topics `kdehairy_uptime_alert` and `kdehairy_home_monitors` (Grafana alerts). Severity → priority: critical = urgent, warning = high, info = low. Groups: 30s wait, 5m interval, 4h repeat; resolved alerts sent. The notification title is the rule's `summary` annotation, so give every rule one that says what is wrong and where; the `description` is the firing body, so make it about what to do. 

**Grafana alerts** (`grafana/etc/grafana/provisioning/alerting/homelab.yml`, with their contact point and policy; read-only in the UI, so edit the file and deploy `--tags grafana`):
- `AI Stack`: GPU VRAM near OOM, swap-out churn, `/data` and `/` space low, MoE expert pages evicted, llama model failed to load
- `cloud.home`: `/home` over 50% for a day
- `energy`: no solar energy data from Home Assistant for 18h

Set `noDataState` to OK unless the rule is about missing data: otherwise a host that is off sends every rule's summary as if it had fired. Notification links use Grafana's `root_url` (`grafana.ini`).

**Grafana dashboards** (`grafana-dashboards/`, `Homelab` folder; UI edits are overwritten when the file changes):
- `networking`: RTT, loss and jitter per WAN segment, plus router WAN/PPPoE and WiFi events from Loki
- `tang`: Tang availability, host health, OpenBao seal state and cert expiry

## Exposing services to the internet

Three vhosts in `nginx/sites-available/` face the internet, all terminated here and forwarded to a LAN host:

| Public name | Upstream | Authentication |
|---|---|---|
| `homeassistant.eldoheiri.com` | Home Assistant | HA's own |
| `darwish.eldoheiri.com` | `darwish.cloud.home` (OpenWebUI) | OpenWebUI's own |
| `baloza.eldoheiri.com` | `model.cloud.home` (llama.cpp on the AI box) | **llama.cpp**, via `LLAMA_API_KEY` — see ai-stack |

WAN `:80` is closed by nftables, so every certificate is DNS-01 through Cloudflare; nothing needs to be reachable from the internet to issue or renew one.

`baloza` is the only vhost here that publishes someone else's service, and it does **no authentication of its own**: it terminates TLS, allowlists paths, rate-limits, logs JSON and feeds fail2ban. A 401 in its access log originates on the AI box, not on this host. What it owns is the public surface:

- **Path allowlist.** `/health` plus the OpenAI-compatible inference routes (`/v1/chat/completions`, `/v1/completions`, `/v1/models`, `/v1/messages`, `/v1/messages/count_tokens`, `/v1/responses`, and the unversioned forms). Everything else returns **404**.
- **Scanner signatures** return **403** (same list as `openwebui.conf`). That 403 is reserved for them on purpose: `baloza-scanners` bans on it for 24h, so if the catch-all also returned 403, one authenticated user typing `/v1/embedding` by mistake would take a 24h ban — and through hairpin NAT that ban lands on the router's address, i.e. the whole house.
- **Limits** key on `$baloza_key`, built by `geo` → `map`: internal addresses get an empty key and nginx skips requests with an empty zone key, so the LAN is not counted at all. `map` cannot match CIDR ranges — it compares strings — so `geo` does the network matching and the map only turns 1 into `""`. Both `limit_conn` lines are repeated inside the inference location because a location-level `limit_conn` *replaces* the inherited one rather than adding to it. `limit_req_status` and `limit_conn_status` are both 429 (`limit_conn` defaults to 503).
- **fail2ban** (`fail2ban/filter.d/baloza-{auth,scanners,rate}.conf` + matching `jail.d/`): `baloza-auth` 401 → 1h (a typo must not lock the owner out of Home Assistant for a day), `baloza-scanners` 403 → 24h, `baloza-rate` 429 → 10m. The scanners filter matches only 403s **this nginx generated**, keyed on `"upstream_addr":"-"` — a `return` never reaches an upstream. That qualifier matters: llama.cpp produces its own 403s (a router child refusing a request that carries `Origin`/`Sec-Fetch-*`, and its CORS check whenever `--cors-origins` is not the default `*`), and without it a browser pointed at the endpoint would earn a 24h ban — through hairpin NAT, the router's address, so every published vhost for the whole house. A ban here is host-wide (all `*.eldoheiri.com` vhosts on 80+443), so **every** jail repeats `ignoreip = 127.0.0.1/8 ::1 192.168.50.0/24 10.6.0.0/24` and `action = nftables-multiport[...]`: neither setting is inherited from another jail's file, and fail2ban's default banaction is iptables on this nftables host. Escape hatch: `sudo fail2ban-client status baloza-auth`, `sudo fail2ban-client unban <ip>`.
- Deploy `--tags nginx` and `--tags fail2ban` together. A jail whose `logpath` does not exist yet fails to start, and `baloza_access.json` only appears when nginx opens its logs on the reload that installs the vhost; `fail2ban-client -t` validates syntax, not log files, so it will not warn you.

The `blackbox` probe of `https://baloza.eldoheiri.com/health` (`Baloza (public)`) probes through the router's hairpin, so it never proves the endpoint is reachable from the internet — test that once from a non-LAN network.

`model.cloud.home` and `darwish.cloud.home` (the upstreams of the baloza and OpenWebUI vhosts) must each resolve to exactly one address. nginx resolves them only at load and sends requests to every address it got, so a stale extra A record in the router's DNS means intermittent 502s; after fixing DNS, reload nginx.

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
