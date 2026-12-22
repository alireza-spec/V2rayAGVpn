# Contributing

Thanks for helping improve V2rayAG.

## Ground rules

- No decorative features, invented numbers or fake connection states.
- A ping, speed, IP, location or usage value must be measured, or clearly
  labelled as a fallback/estimate.
- New user-visible strings need both English and Persian translations.
- Do not commit keys, tokens, private subscription links, keystores or backup
  files.
- Keep provider refresh rules intact unless the change explicitly redesigns
  them and updates the tests/docs.
- Signing changes must preserve in-place updates over official releases.

## Development

```sh
flutter pub get
flutter analyze --no-fatal-infos
flutter test
```

Run the full test suite before opening a pull request. For connection changes,
also describe the real-device test: phone model, Android version, network,
mode, what connected, and what the exit IP/country showed.

## Pull requests

Please include:

- What changed and why
- How it was tested
- Screenshots for visible UI changes, in Persian and English when layout changes
- Any migration or settings-default change
- Confirmation that no secret or private link is included

## Issues

Use the issue templates. Include the app version, phone model, Android
version, connection mode, network type and exact error text. Never post a
private subscription link, API key, token or backup file in a public issue.
