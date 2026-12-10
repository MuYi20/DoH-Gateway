# DoH Gateway — System-wide DoH forwarder for APatch (Android 15)

English | [简体中文](README.md)

> ## Disclaimer
>
> - This project **takes over all DNS traffic at the kernel netfilter layer** and requires root
>   (APatch / KernelSU). It is intended for **your own devices** only.
> - A misconfiguration can break name resolution on the device. The code ships with fail-open
>   guards (rules are removed the moment the proxy dies; repeated crashes trigger a circuit breaker),
>   but **no guarantee is made for every ROM/kernel combination**. Keep a recovery path at hand
>   (disable the module in APatch, then reboot).
> - Obey the laws of your jurisdiction. Do not use it to evade regulation or to hijack other
>   people's traffic. The author is not liable for misuse or damage.
> - License: MIT (see LICENSE). `dnsproxy` is fetched as a standalone GPL-3.0 process and is not
>   redistributed in this repository.

Every DNS query that leaves the device on port 53 is transparently redirected to a local
`dnsproxy` instance, which resolves it through a user-configured **DoH (RFC 8484)** endpoint.
A companion Compose app manages the upstream list and shows live status and diagnostics.

Target: Android 12–15 (validated on Android 15 / APatch), arm64 primary, x86_64 optional.

---

## 1. Scope

### Supported

- All system DNS (every uid, including the netd resolver) on **UDP/TCP 53** → local proxy → your DoH upstream
- IPv4 + IPv6 dual stack (auto-degrades to IPv4-only when the kernel lacks `IP6_NF_NAT`)
- Optional DoT (853) blocking so that "Private DNS / strict mode" or DoT-enabled apps cannot bypass the module
- Upstream forms: `https://…/dns-query` (DoH), `tls://host:853` (DoT), `ip:53` (plaintext)
- App: add / edit / delete / switch upstreams, master switch, live status, error reason, self-test, log viewer
- Module install auto-installs the app; module removal auto-uninstalls it and restores system DNS immediately
- Fail-open by design: when the proxy cannot start or keeps crashing, the rules are pulled instead of
  blackholing DNS

### Not supported

| Case | Reason |
|---|---|
| Apps with built-in DoH/DoQ/DoH3 (443) | cannot be separated from normal HTTPS without breaking TLS |
| "Private DNS" strict mode (DoT 853) | the module blocks 853 to force fallback; consider turning Private DNS off |
| DNS-type VPN apps (NextDNS, Intra, RethinkDNS) | they take over DNS at the app layer; running both splits traffic across two exits |
| IPv6-only / DNS64-NAT64 networks (AAAA synthesis) | dnsproxy has no DNS64 support |
| Per-app DNS policy / uid allow-list | current design is global |

---

## 2. Repository layout

```
module/                        # this part becomes the flashable zip (zip root == module/)
├── module.prop                # id=doh_gateway, version=v1.0.0
├── customize.sh               # arch check -> stop old instance -> seed config -> install APK
├── post-fs-data.sh            # early: dirs, default config, stale pid cleanup
├── service.sh                 # late_start: setsid worker.sh (non-blocking boot)
├── uninstall.sh               # pull rules -> kill procs -> uninstall app -> wipe data
├── bin/
│   ├── dnsproxy               # static binary, fetched at build time (git-ignored)
│   ├── cacert.pem             # Mozilla CA bundle (Go binaries have no Android CA store)
│   ├── dohlib.sh              # rules / process / state helpers
│   ├── worker.sh              # watchdog loop + circuit breaker
│   └── dohctl                 # status|start|stop|reload|rules|log|verify|diag
├── config/                    # default-config.json + default-runtime.env
└── app/DoHManager.apk         # build output (git-ignored)
app/                           # standalone Gradle project (Kotlin + Compose)
tools/{fetch-dnsproxy.sh,build.sh}
.github/workflows/release.yml  # tag push -> build both ABIs -> attach zip to Release
```

Runtime state lives in `/data/adb/doh_gateway/` (deliberately outside the module dir, so module
updates never wipe user configuration): `config.json`, `runtime.env`, `state.json`,
`dnsproxy.pid`, `worker.pid`, `log/doh.log`.

---

## 3. How it works

```
App / netd resolver / any process
        │  UDP|TCP  dport=53
        ▼
[nat OUTPUT: DOH_DNS]  ── DNAT ──►  127.0.0.1:1053 / [::1]:1053
        │                                  │
        │                       ┌──────────▼──────────┐
        │                       │  dnsproxy (root)    │
        │                       │  UDP+TCP listener   │
        │                       └──────────┬──────────┘
        │                                  │ HTTPS POST /dns-query (application/dns-message)
        │                                  ▼
        │                       user-configured DoH endpoint
        └── conntrack reverses the NAT: replies still appear to come from the original server
```

Key decisions:

1. **DNAT, not REDIRECT.** Android's `libnetd_resolv` uses `connect()`ed UDP sockets and validates the
   reply source. REDIRECT rewrites the reply source to `127.0.0.1` and the reply is dropped; DNAT lets
   conntrack rewrite it back, so netd and apps see nothing unusual.
2. **Loopback-only listener.** `-l 127.0.0.1,::1`; nothing is exposed to the LAN.
3. **No uid-based exemption.** The module never assumes which uid netd runs as. The only bypasses are the
   bootstrap DNS IPs and the gateway, derived automatically.
4. **Loop prevention.** dnsproxy needs plaintext bootstrap DNS to resolve the DoH hostname. Those packets
   also target port 53, so `BYPASS_IPS` (bootstrap + gateway + plaintext/DoT upstream IPs) return early in
   the chain. The proxy's own DoH traffic uses 443 and is never captured.
5. **Idempotent rules.** Every apply does `-F` then rebuild then `-C` before adding the jump, so the module
   can co-exist with other iptables/nft modules and self-heal after a ROM flush.

Two hard requirements discovered on real hardware:

- `net.ipv4.conf.{all,lo}.route_localnet=1` — without it the kernel silently drops DNAT'ed packets whose
  source is not loopback (`enable_route_localnet()` handles this before every apply).
- `SSL_CERT_FILE=bin/cacert.pem` — a Go static binary on Android has no system CA store, otherwise every
  upstream fails with `x509: certificate signed by unknown authority`.

---

## 4. Install / uninstall

**Install** (`customize.sh`): verify ABI and binary → stop old worker/proxy (without resetting the user's
on/off switch) → create `/data/adb/doh_gateway` and seed defaults **only if missing** → fix permissions →
`pm install -r -d -g module/app/DoHManager.apk` (falls back to a plain install, then to a printed manual
path) → reboot. `service.sh` starts the worker, which only takes over when `ENABLED=1` (default is off,
so a brand-new install cannot blackhole DNS on an unreachable upstream).

**Uninstall** (`uninstall.sh`), in this exact order: delete `DOH_DNS`/`DOH_DOT` chains (DNS returns to
system default immediately) → kill worker and proxy → `pm uninstall --user 0 com.doh.gateway` →
`rm -rf /data/adb/doh_gateway` (`KEEP_CONFIG=1` preserves it).

---

## 5. Configuration

- Source of truth: `/data/adb/doh_gateway/config.json`, read/written by the app through `su` and an
  atomic base64 write (`> tmp && chmod 600 && mv -f`).
- Derived runtime file: `runtime.env` (plain `KEY=VALUE`) which the shell simply sources — avoids JSON
  parsing on a system with no `jq`.
- Save flow: app writes `config.json` → writes `runtime.env` → `dohctl reload` (stop proxy, start proxy,
  re-apply rules) → refresh `state.json`.
- The app has no direct read access; everything goes through `su`, so a sandboxed app cannot bypass policy.

---

## 6. Takeover scope and timing

| Stage | Action |
|---|---|
| `post-fs-data.sh` | dirs, default config, stale pid cleanup — **no netfilter touched** (network not up yet) |
| `service.sh` (late_start) | `setsid worker.sh`, returns immediately |
| worker boot | reads `runtime.env`; only proceeds when `ENABLED=1` |
| network gate | `ip route show table all` (Android keeps `default` in per-network tables, not `main`) |
| steady state | every 10s: process alive? rules present? → rebuild if missing |
| network switch (Wi-Fi ↔ cellular ↔ VPN) | nothing to do: nat OUTPUT rules are interface-agnostic |
| user turns it off | `dohctl stop` pulls rules and kills the proxy immediately, no reboot needed |

Captured: every uid's UDP/TCP 53 egress, including the netd resolver and queries relayed by the device's
own dnsmasq for tethered clients. Not captured: 443, 853 (rejected rather than forwarded), and bootstrap
IPs.

---

## 7. Companion app

Four tabs: **Status** (state lamp, master switch, current upstream, listen address, backend, rule state,
error reason, restart count, Private-DNS warning with one-tap fix, advanced toggles), **Servers**
(card list, tap-to-switch with hot reload, edit/delete, FAB to add), **Diagnostics** (7 checks: root,
module, worker+rules, direct DoH, local proxy, system resolution, Private DNS), **Log** (tail of
`doh.log`).

All privileged work goes through `su -c /data/adb/modules/doh_gateway/bin/dohctl`; the app needs no
system signature and no `priv-app` slot. Before switching upstreams it probes reachability and, when the
endpoint is unreachable, automatically enables plaintext fallback so the device cannot lose DNS.

---

## 8. Permissions

| Subject | Requirement |
|---|---|
| module scripts | APatch/KernelSU root shell (netfilter, process control, `pm`) |
| dnsproxy | runs as root (`u:r:su:s0`), binds the unprivileged port 1053 |
| app | `INTERNET` (diagnostics), `ACCESS_NETWORK_STATE`; root granted via APatch prompt |

If a ROM reports `avc: denied { bind }` under enforcing, add a `module/sepolicy.rule`
(`allow su node:{ tcp_socket udp_socket } { create bind listen read write ioctl };`). Most devices don't need it.

---

## 9. Compatibility

- Kernel needs netfilter `nat` (`CONFIG_NF_NAT`, `CONFIG_NETFILTER_XT_TARGET_DNAT`); IPv6 takeover also needs
  `CONFIG_IP6_NF_NAT` (missing → IPv4 only, no functional loss).
- `/system/bin/iptables` unavailable → falls back to `nft`; both missing → status `error` and no rules are applied.
- Upstreams: `https://…/dns-query`, `tls://host:853`, `ip:53`.
- **DNS-type VPNs are incompatible.** NextDNS / Intra / RethinkDNS take over DNS inside a VpnService;
  running them together with this module splits queries across two exits (multiple ISPs in leak tests). Pick one.
- **DoH/DoT may be SNI-blocked.** If the upstream hostname resolves abroad and the TLS handshake is reset by
  SNI (NextDNS and AdGuard DNS behave this way from mainland China), that service is only usable as a
  plaintext `ip:53` upstream (NextDNS gives each profile its own IPv4), or switch to a reachable DoH such as
  `doh.pub`, `dns.alidns.com`, `doh.360.cn`.
- App: minSdk 26 / targetSdk 35, AGP 8.7 + Kotlin 2.0, JDK 17 + SDK 35.
- HyperOS/MIUI and ColorOS may periodically flush netfilter; the 10s watchdog re-applies.

---

## 10. Failure policy

| Level | Trigger | Behaviour |
|---|---|---|
| L0 | invalid config (non-https, empty bootstrap…) | rejected in the app, never persisted |
| L1 | proxy fails to start | **rules never applied**; 5 consecutive failures → 60s cooldown |
| L2 | proxy dies at runtime | **rules removed first** (fail-open), then retry with 5s backoff |
| L3 | ≥5 crashes in 5 minutes | rules pulled + 60s circuit breaker |
| L4 | upstream unreachable | SERVFAIL by default; plaintext fallback if enabled |
| L5 | no network yet | rules not applied, status `waiting` |
| L6 | uninstall | rules → processes → app → data, DNS back to system default |

Guiding rule: **never blackhole DNS.** Applying rules always happens *after* the proxy is alive; pulling
rules is always the *first* reaction to a dead proxy.

---

## 11. Build

Requirements: JDK 17–21, Android SDK (platform 35 + build-tools 35.0.0), Gradle 8.9+ (no wrapper is
committed — install Gradle or let Android Studio provide one).
On Windows without Android Studio see `docs/SETUP-WINDOWS.md` (mirror-based manual SDK install).

```bash
export ANDROID_HOME=/path/to/Android/Sdk       # or put sdk.dir in app/local.properties
bash tools/build.sh arm64                      # -> out/DoH-Gateway-v1.0.0-arm64.zip
bash tools/build.sh x86_64                     # emulator / x86 devices
```

`tools/build.sh` builds the APK, fetches the matching `dnsproxy` release (`GH_PROXY=…` is honoured when
GitHub assets are blocked), downloads the CA bundle if absent, fixes script modes and zips the module.

Releases are produced by `.github/workflows/release.yml`: push a `v*` tag (or run the workflow manually)
and both ABI zips are attached to the GitHub Release.

Install: APatch → Modules → Install from local → select the zip → reboot. The app installs automatically;
if a ROM blocks `pm` from the root shell, install `module/app/DoHManager.apk` manually.

---

## 12. Acceptance checklist

**Install / uninstall**

| # | Action | Expected |
|---|---|---|
| A1 | flash zip, reboot | app appears in launcher; `pm list packages` shows `com.doh.gateway` |
| A2 | open app | no "module not found"; default upstream list loaded |
| A3 | remove module | app gone, `/data/adb/doh_gateway` gone |
| A4 | upgrade (same id, new version) | user upstreams and switch state preserved |

**Takeover**

| # | Action | Expected |
|---|---|---|
| B1 | enable, wait 15s | `iptables -t nat -S OUTPUT` contains `-j DOH_DNS`; `pidof dnsproxy` non-empty |
| B2 | run diagnostics | local proxy = NOERROR, direct DoH = NOERROR, system resolution returns addresses |
| B3 | **negative test** | point the upstream at `https://127.0.0.1:9/dns-query` → whole-device DNS must FAIL; revert → recovers. Only a *failing* negative test proves the takeover is real |
| B4 | packet check | no public port-53 traffic leaves the device, only loopback ↔ 1053 |
| B5 | switch Wi-Fi → cellular | resolution keeps working, rules still present |
| B6 | enable a transport VPN | resolution still works (DNS is captured at OUTPUT) |

**Self-healing**

| # | Action | Expected |
|---|---|---|
| C1 | `kill -9` the dnsproxy pid | new pid within ~15s, no DNS blackhole during the gap |
| C2 | repeat C1 six times | status `error`, rules pulled, DNS back to system default |
| C3 | turn the switch off | chains gone, process gone, resolution uses carrier DNS, no reboot |
| C4 | delete `bin/dnsproxy`, reload | status `error`, **no rules applied**, device still online |

**UI**: add/edit/delete takes effect within ~3s; switching updates the status page; `http://…` and empty
bootstrap are rejected with inline errors; failures show a red reason and the diagnostics tab can localise them.
