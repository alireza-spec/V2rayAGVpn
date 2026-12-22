# Privacy

V2rayAG does not require an account.

## Data stored on the phone

The app stores settings, personal configs and subscriptions, favorites,
provider cache, connection history needed for the interface, AI chat history,
and WARP/MASQUE identities in app-private storage.

## Network requests

Depending on the selected mode and actions, the app contacts:

- Provider and personal subscription URLs to download configs and usage data.
- The selected VPN/proxy servers to establish tunnels and measure real delay.
- Psiphon infrastructure in Psiphon and Smart fallback modes.
- WARP registration and gateway endpoints in WARP mode.
- IP/geolocation services to measure and display exit information.
- AI providers when the user sends a chat message or photo.
- GitHub to check for a newer release.

The app itself bypasses its own VPN tunnel for control-plane requests such as
AI chat and provider refresh. Tools label when a measurement uses the bare
network instead of the tunnel.

## Backups

Backup files are not encrypted. They can contain subscription links, provider
settings, AI keys and WARP/MASQUE identities. Treat a backup file like a
password file and do not share it publicly.

## Local-network sharing

Sharing is off unless the user starts it. Each sharing session generates a
username/password pair, and the relay stops when sharing is stopped or the
tunnel disconnects.

## Secrets

Official-build provider, AI and signing secrets are stored in GitHub Actions
Secrets and are not present in the source repository. A secret baked into a
distributed APK should be treated as extractable by a determined user; do not
put a high-value personal credential in a public build.
