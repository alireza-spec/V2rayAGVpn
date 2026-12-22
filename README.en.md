<div align="center">

<img src="docs/banner.png" alt="V2rayAG" width="860">

# V2rayAG

**A fast, honest Android client for V2Ray/Xray, Psiphon and WARP**

[![Build APK](https://github.com/alireza-spec/V2rayAGVpn/actions/workflows/build.yml/badge.svg)](https://github.com/alireza-spec/V2rayAGVpn/actions/workflows/build.yml)
[![Latest release](https://img.shields.io/github/v/release/alireza-spec/V2rayAGVpn?label=latest)](https://github.com/alireza-spec/V2rayAGVpn/releases/latest)
[![Downloads](https://img.shields.io/github/downloads/alireza-spec/V2rayAGVpn/total?label=downloads)](https://github.com/alireza-spec/V2rayAGVpn/releases)

[Download](#download) · [Features](#features) · [Modes](#connection-modes) · [Privacy](#privacy-and-security) · [Build](#build-from-source) · [فارسی](README.md)

</div>

---

## What is V2rayAG?

V2rayAG is an Android client for V2Ray/Xray, Psiphon and WARP, built for
restricted and filtered networks. It has a complete Persian RTL and English
LTR interface and one simple rule:

> **No decorative numbers or fake states.** Ping means real delay through the
> tunnel, “connected” means real traffic passed, and exit IP means a measured
> exit IP — never a guess and never the server IP dressed up as an exit.

The app ranks servers by real tunnel delay, picks the best working option and
moves to the next one automatically if the connected server stops carrying
traffic.

## Download

Get the file for your phone from the
[latest release](https://github.com/alireza-spec/V2rayAGVpn/releases/latest):

| File | For |
|---|---|
| `V2rayAG-arm64-v8a.apk` | Most phones made after 2017 |
| `V2rayAG-armeabi-v7a.apk` | Older 32-bit phones |
| `V2rayAG-universal.apk` | Every phone; larger file |
| `SHA256SUMS.txt` | Verify the downloaded files |

Official releases use one stable signing key and update in place over the
previous version, without uninstalling or losing app data. The signing
certificate fingerprint is published in [docs/SIGNING.md](docs/SIGNING.md).

## Features

### Connection and server selection

- Ranking by **real delay through the tunnel**, not just an answering port
- Real-traffic proof before the app may say “connected”
- Automatic failover when the connected server stops carrying traffic
- Live subscription total, remaining volume and remaining time whenever the
  panel reports real usage
- Measured exit IP and location, with claimed-country mismatches shown openly
- Whole-device VPN or local proxy, per-app routing and a VPN bypass list

### Providers and subscriptions

- Built-in providers with enable/disable, custom order and manual refresh
- Clear refresh rules: ticking never downloads by itself, and Fast refreshes
  only on first run, its own row button or “Update all”
- Personal subscriptions, named profiles, text/file import and export
- Search, sorting, persistent favorites, invalid-config cleanup and bulk tests
- Last-known-good cache; an empty or broken response never wipes good data

### Anti-filter transport and routing

- TLS fragment presets — gentle, balanced and strong — plus custom values
- CDN fronting with a clean IP and front host
- Selectable DNS: automatic TCP, Cloudflare TCP, Google TCP, DoH or system only
- Direct routing for `.ir` domains and the local network, IPv6 DNS and an
  optional QUIC block
- Clean-IP scanner, DNS test, domain checker, leak test and kill-switch guide

### Tools and experience

- Speed test that honestly labels the path it measured
- Local-network tunnel sharing with a fresh username/password per session
- Persian and English AI assistant for questions and connect commands,
  including negation and destination-country understanding in Persian
- Categorized, searchable settings; changes affecting a live tunnel offer one
  reconnect instead of pretending to apply instantly
- Backup/restore, readable logs, Quick Settings tile and update check
- Five themes and six accent colors; full Persian RTL and English LTR

## Connection modes

Home has exactly four buttons: **Automatic**, **Psiphon**, **WARP** and
**More**. Personal servers and subscriptions connect directly from the
Servers and Subscriptions tabs with no mode selection; the blue check
lands on that tab.

| Mode | What it does |
|---|---|
| **Automatic** | Tries enabled providers strictly in your chosen order, best of each first |
| **Psiphon** | Whole-device Psiphon, local proxy, or Psiphon + config chain |
| **WARP** | MASQUE over HTTP/2/TCP first, then HTTP/3, then WireGuard; whichever proves real traffic |
| **More → Smart** | Tries providers, then CDN, then Psiphon until one carries real traffic |
| **More → CDN Fronting** | Runs CDN configs through your clean IP and front host |

WARP MASQUE and WireGuard identities are registered separately and kept on the
phone. A WARP exit may geolocate to Iran; the app shows the measured exit
country as it is.

## Privacy and security

- No account is required to use the app.
- Configs, subscriptions, favorites and settings stay on the phone.
- Backup files are not encrypted and may contain keys and subscription links;
  the app warns about this before export.
- Local-network sharing requires authentication and closes on disconnect.
- Official-build secrets live only in GitHub Actions Secrets, never in source.
- See [docs/PRIVACY.md](docs/PRIVACY.md) and [SECURITY.md](SECURITY.md).

## Build from source

Requires stable Flutter and the Android SDK.

```sh
flutter pub get
flutter analyze --no-fatal-infos
flutter test
flutter build apk --release --split-per-abi
```

APKs are written to `build/app/outputs/flutter-apk/`. The official build also
reads provider and signing secrets from GitHub Actions; see
[docs/BUILDING.md](docs/BUILDING.md).

## Architecture

```text
lib/
  main.dart                 App startup and session restore
  app/store.dart            Central state, settings, translations, persistence
  engine/
    pool_engine.dart        Server selection, real delay, proof and failover
    providers.dart          Provider definitions and parsing
    psiphon_engine.dart     Psiphon state and lifecycle
    warp.dart               WARP/MASQUE identity and config generation
    fronting.dart           CDN fronting and fragment
    scanner.dart            Clean-IP and host scanner
    share_relay.dart        Authenticated local-network sharing
    speed_test.dart         Speed test
  ui/
    pages.dart              Home, servers, subscriptions, tools and settings
    ai_chat.dart            AI assistant
    net_tools.dart          Network tools and leak test
    share_vpn.dart          Tunnel sharing
    speed_page.dart         Speed-test page
android/                    Psiphon bridge, Quick Settings tile and native code
test/                       Unit and regression tests
docs/                       Architecture, privacy, building, signing, release notes
.github/workflows/          Tests, build, signing verification and release
```

See [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) for the connection flow.

## Releases and updates

Every official release is built by GitHub Actions:

1. Tests and analysis run.
2. All three APKs are built.
3. Missing signing secrets fail the build; an official release is never
   debug-signed.
4. Every APK certificate is compared with the project's stable certificate.
5. `SHA256SUMS.txt` is generated and published with the APKs.
6. Release notes come from `docs/releases/vX.Y.Z.md`.

See [CHANGELOG.md](CHANGELOG.md) for version history.

## Support

- Telegram: https://t.me/V2rayAG
- Bugs and suggestions: [GitHub Issues](https://github.com/alireza-spec/V2rayAGVpn/issues)
- Include the app version, phone model, Android version, connection mode and
  error text. Never post keys, tokens or private subscription links publicly.

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md). Changes must be real and testable;
decorative features, invented numbers and fake states do not belong in V2rayAG.

---

<div align="center">

**Powered by HashtagAlireza**

</div>
