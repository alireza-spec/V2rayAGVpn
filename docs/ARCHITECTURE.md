# Architecture

V2rayAG is a Flutter Android app with a central store, a connection engine and
small, focused transport/tool modules. The design rule is that a state or
number shown to the user must come from a real measurement or a clearly
labelled fallback.

## Main parts

| Area | Responsibility |
|---|---|
| `lib/main.dart` | Startup, bounded pool loading, session restore, Quick Settings action |
| `lib/app/store.dart` | Central state, settings, translations, persistence, providers, backup |
| `lib/engine/pool_engine.dart` | Candidate gathering, probing, real-delay ranking, traffic proof, failover |
| `lib/engine/providers.dart` | Provider definitions and secret/fallback source parsing |
| `lib/engine/psiphon_engine.dart` | Psiphon lifecycle, verification, regions and live state |
| `lib/engine/warp.dart` | WARP WireGuard and MASQUE identity/config generation |
| `lib/engine/fronting.dart` | CDN fronting and TLS fragment transforms |
| `lib/engine/scanner.dart` | Clean-IP and host scanning |
| `lib/engine/share_relay.dart` | Authenticated local-network SOCKS relay |
| `lib/ui/pages.dart` | Home, servers, subscriptions, tools and settings |
| `lib/ui/ai_chat.dart` | AI chat and connect actions |
| `android/` | Psiphon bridge, Quick Settings tile and native helpers |

## Connection flow

1. The selected mode gathers candidates from providers, subscriptions, CDN
   configs, Psiphon or WARP.
2. Handshake probing removes obviously unreachable endpoints where that probe
   is meaningful. JSON candidates keep their deliberate order.
3. Candidates are ranked by real delay through a standalone core where
   possible.
4. The best candidates are started one by one.
5. A candidate becomes “connected” only after real traffic passes, unless the
   user explicitly disabled strict verification.
6. While connected, health checks update delay and can fail over to the next
   working server.
7. Exit IP/location are measured through the tunnel proxy when available.
   Server-host geography is labelled as server information, not exit proof.

## Persistence

Settings and data are stored as JSON in app-private storage. Writes are
debounced, written to a temporary file, the previous good file is kept as a
backup, and the temporary file is renamed into place. Provider and
subscription caches keep last-known-good data when a refresh returns an empty
or broken response.

## Refresh rules

- Ticking or unticking a provider never refreshes it.
- “Update selected” refreshes enabled providers except Fast.
- “Update all” and a provider row refresh button force-refresh, including Fast.
- Other providers become stale after 12 hours.
- Fast is sealed per source set after its first successful attempt; changing
  its source set allows one fresh automatic fetch on existing installs.

## Security boundaries

- Official-build provider/AI/signing secrets are GitHub Actions Secrets.
- Backup export is plaintext and the UI warns before export.
- Local-network sharing requires per-session credentials and stops on
  disconnect.
- Provider subscription fetching uses strict TLS; lenient TLS is limited to
  personal subscription panels and is logged.
