# Building V2rayAG

## Requirements

- Stable Flutter
- Android SDK
- Java 17

## Local build

```sh
flutter pub get
flutter analyze --no-fatal-infos
flutter test
flutter build apk --release --split-per-abi
```

Outputs are written to `build/app/outputs/flutter-apk/`.

A local release build without signing environment variables uses debug signing
so development remains possible. It is not an official release and will not
update over the official signed app.

## Official GitHub Actions build

The workflow in `.github/workflows/build.yml`:

1. Checks out the repository.
2. Requires and decodes the release keystore secrets.
3. Runs analysis and tests.
4. Builds split-per-ABI and universal APKs with provider/AI build defines.
5. Verifies every APK exists.
6. Verifies every APK signing certificate against [SIGNING.md](SIGNING.md).
7. Generates `SHA256SUMS.txt`.
8. Publishes a GitHub Release using `docs/releases/vX.Y.Z.md` when present.

Provider and AI values are read from GitHub Actions Secrets and passed as
base64 `--dart-define` values. Secret values must never be committed or printed
in logs.

## Versioning

`pubspec.yaml` carries both the public version and Android version code:

```yaml
version: 10.1.12+24
```

For an in-place update, the version code after `+` must increase. The release
tag is `v` plus the public version, for example `v10.1.12`.

Before a release:

1. Update `version` in `pubspec.yaml`.
2. Update `kAppVersion` in `lib/app/store.dart`.
3. Add `docs/releases/vX.Y.Z.md`.
4. Update `CHANGELOG.md`.
5. Run analysis and the full test suite.
6. Push only when the release is intended; the workflow publishes from `main`.
