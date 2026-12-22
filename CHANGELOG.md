# Changelog

## v10.1.22

- New antlered-V navy logo/icon everywhere; faster Automatic + Psiphon Wild; merged Servers/Subscriptions; unified glass theme/chat; connecting-only animation; dead sources/logs removed; hosts/domains/tools refreshed; scanners, blockers, Telegram proxy, share links, smart group. 214 tests.

## v10.1.21

- Stage 5+6 combined (v10.1.20 build failed from mid-push edits, superseded): perf, Psiphon/WARP, secret-free backup+restore preserve, AI attachment compaction, provider dedupe, README modes. 131 tests.

## v10.1.20

- Stage 5: rebuild scoping/ticker pause, Psiphon serialization/state, WARP IPv6+reregister, secret-free backup default, Speed EN/FA, row-tap connect. 129 tests.

## v10.1.19

- Stage 4 audit fixes: Psiphon watchdog/generation, WARP corrupt-account heal, VMess ech/cs/fm, chat race/scroll, onboarding once. 106 tests.

## v10.1.18

- Stage 2+3 overhaul combined (v10.1.17 build failed, superseded): chain, QR, flags, glass, search/bulk, speed sort, clean-IP validation, diagnostics, ECH/TLS, battery, in-app update. 104 tests.

## v10.1.17

- Config chaining (dialerProxy) with Tools UI, QR sharing, per-server speed test.
- Real flags in lists, glass tool cards, Psiphon fixed ports/meek-first, WARP last-winner.
- Persian AI disconnect/negation fixes, converter SNI/Host fix. 101 tests pass.

All notable changes to V2rayAG are recorded here. Release notes for each
version also live in `docs/releases/`.

## v10.1.16

- Fixed false `timeout` / `Traffic failed` verdicts on healthy configs: real-delay tests now run sequentially (the native delay executor is single-threaded), test the raw config without forced tunnel DNS, and treat timeouts as unknown instead of failure.
- Cleared false failure marks left by v10.1.12 on first launch.
- Home mode buttons: Automatic, Psiphon, WARP, More (Smart/CDN inside); Personal button removed, Servers/Subscriptions tab shows a blue check when it started the connection.
- Connecting solar system: smaller sun, rounder clearer orbits, planets no longer hidden behind the sun.
- Background prewarm on app open: update all providers/personal subs, test and remember the best server per provider/sub.
- Psiphon region fallback, connected-event ports, diagnostic logs.
- Connect now falls back to the raw config when the tuned variant is rejected, and a catch-all core rejection no longer excludes a config from later connects.

## v10.1.12 — Unreleased

### Added

- WARP MASQUE transport: HTTP/2 over TCP first, HTTP/3 over QUIC next, then
  WireGuard as the fallback lane.
- Separate MASQUE and WireGuard identities, with fresh-key registration and
  identity removal in Settings.
- Categorized, searchable Settings with DNS resolver choices, QUIC control,
  automatic failover control, fragment presets, clean-IP/front-host fields,
  WARP status, update/version information and reconnect-needed guidance.
- Claimed-country versus measured-exit-country mismatch display.
- Authenticated local-network sharing with per-session credentials.

### Changed

- Server selection and displayed ping use real delay through the tunnel.
- Connected subscription usage is shown live when the panel reports it.
- Exit IP/location provenance is explicit; server IP is never labelled as a
  measured exit IP.
- Persian AI command parsing handles negation, whole-word country tokens and
  exact country verification; provider quota/auth failures fall through.
- Psiphon checks fail closed without a known local proxy port, tunnel exit and
  upstream-proxy errors surface in the app, and egress regions can refresh
  from the live tunnel report.
- DNS and domain tools reject spoofed, failed and block-page responses instead
  of reporting them as healthy.
- Speed-test path labels and cancellation reflect the actual measurement path.

### Fixed

- Atomic persistence with an internal backup; corrupt or empty responses no
  longer wipe last-known-good provider/subscription data.
- Empty or malformed backups cannot overwrite current data; restore keeps a
  pre-restore snapshot.
- Fast refresh sealing is keyed to its source set with a stable hash, so a new
  Fast source is fetched once on existing installs and then follows the manual
  refresh rule.
- Provider refresh overlap, stuck loading states and one provider stopping the
  rest of the refresh chain.
- Startup hangs on blackholed network/core initialization.
- Update-version comparison and stale update badges.
- Dead provider sources removed and the Fast source replaced.

### Release integrity

- Official releases fail instead of debug-signing when signing secrets are
  missing.
- Every APK certificate is verified against the stable project certificate.
- `SHA256SUMS.txt` is published with the APKs.
- Release notes are read from `docs/releases/v10.1.12.md`.

## v10.1.11

- Baked-in V2rayAG AI provider with model fallback.
- Update badge, favorites bulk actions and credits.
- Smarter AI chat actions and country handling.
- Psiphon fallback improvements.
- Stable signing certificate verified for in-place updates.
