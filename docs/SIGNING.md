# Release signing

Official V2rayAG releases are signed with one stable Android signing key so a
new version updates in place over the previous official version. Users should
not need to uninstall, and app data stays in place.

## Certificate

- Subject: `CN=V2rayAG, O=V2rayAG, C=US`
- SHA-256 fingerprint:

```text
86:84:1C:3D:85:CD:51:44:27:DC:DA:71:6F:0F:6A:B2:00:4B:FF:FE:3C:CE:03:3F:A7:D7:27:A8:50:C9:7A:14
```

## Release rules

The GitHub Actions release workflow enforces all of the following:

1. `KEYSTORE_BASE64`, `KEYSTORE_PASSWORD`, `KEY_ALIAS` and `KEY_PASSWORD`
   must all be present. A missing secret fails the build.
2. The release build must use the decoded keystore. There is no debug-signing
   fallback in the official workflow.
3. `apksigner verify --print-certs` runs on every APK.
4. Every APK certificate SHA-256 fingerprint must equal the fingerprint
   above. A mismatch fails the workflow before publishing.
5. `SHA256SUMS.txt` is generated from the exact APK files being published.

The keystore and its passwords live only in GitHub Actions Secrets. They must
never be committed, pasted into issues, or included in release notes.

## Verify a download

On Linux or macOS:

```sh
sha256sum -c SHA256SUMS.txt
```

With the Android SDK build tools:

```sh
apksigner verify --print-certs V2rayAG-arm64-v8a.apk
```

Compare the printed SHA-256 certificate digest with the fingerprint above.

## If Android refuses an update

Android only allows an in-place update when the package name and signing
certificate match and the new version code is higher. A build from another
source with a different signature cannot update over the official build; that
is an Android protection, not an app-data problem.
