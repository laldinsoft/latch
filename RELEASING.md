# Releasing Latch

The repository is `github.com/laldinsoft/latch`; the Release workflow needs the
five secrets below.

A release is a notarized `Latch.dmg` attached to a GitHub Release. Downloads
link to `releases/latest/download/Latch.dmg`, so publishing a release is all it
takes for new downloads to get it.

Signing uses the **Laldinsoft Ltd** team (`A8F2K75G7M`) and its
**Developer ID Application** certificate, the same one Curtain, DayScribe and
Trading Clock use.

## Publishing a release

1. Bump `CFBundleShortVersionString` and `CFBundleVersion` in
   `Resources/Info.plist`. 0.1.0 is build 1, as Trading Clock's first release was.
2. In `CHANGELOG.md`, rename `## Unreleased` to `## X.Y.Z — YYYY-MM-DD`. That
   section, up to the next `## ` heading, becomes the release notes. (0.1.0's
   section is already in place, dated 2026-12-24; change the date if it ships
   later.)
3. Commit, then tag and push:

   ```sh
   git tag vX.Y.Z
   git push origin main vX.Y.Z
   ```

The **Release** workflow checks the tag matches `Info.plist`, runs
`scripts/release.sh`, and publishes the release. Notarization uploads the app
twice (the app, then the disk image), so expect 10–20 minutes.

A release is always the release configuration: `scripts/build.sh` refuses a
release binary that contains the debug-only `--lock-for`.

## What the in-app updater relies on

The app updates itself from
`api.github.com/repos/laldinsoft/latch/releases/latest`, as Trading Clock does.
Every release must therefore:

- be tagged `vX.Y.Z` (numbers only) and not be a draft or pre-release; a
  pre-release is the way to publish a build the updater must not offer;
- carry the assets `Latch.dmg` and `Latch.dmg.sha256` under exactly those names;
- hold an app whose `CFBundleShortVersionString` equals the tag, with bundle id
  `com.laldinsoft.latch`, signed with the Developer ID of team `A8F2K75G7M` and
  notarized with the ticket stapled. `scripts/release.sh` already does all of this.

A release that misses any of these is refused by every installed copy, so it is
never half-installed. Publishing a release starts automatic installs on users'
Macs within a day, **only once Latch has been unlocked for a minute**: an
installed copy never swaps itself or relaunches while locked, while the unlock
prompt is up, or just after a lock is asked for. The replaced copy goes to the Trash.

## Releasing from a Mac instead

With the Developer ID certificate in your keychain and notary credentials
stored once:

```sh
xcrun notarytool store-credentials laldinsoft-notary \
  --key AuthKey_XXXXXXXXXX.p8 --key-id XXXXXXXXXX --issuer <issuer id>
make release
gh release create vX.Y.Z dist/Latch.dmg dist/Latch.dmg.sha256 \
  --title "Latch X.Y.Z" --notes-file <(awk '/^## /{n++} n==1' CHANGELOG.md | tail -n +2)
```

`LATCH_NOTARY_PROFILE` selects a different profile name.

## Repository secrets

The same five secrets as Curtain, on this repository or the organisation.
`scripts/set-release-secrets.sh` sets all five from the `.p12` and `.p8` in
`~/keys`, asking only for the `.p12` password and the Issuer ID:

| Secret | Value |
| --- | --- |
| `DEVELOPER_ID_P12_BASE64` | The Developer ID certificate and key exported from Keychain Access as `.p12`, base64-encoded |
| `DEVELOPER_ID_P12_PASSWORD` | The password chosen when exporting the `.p12` |
| `NOTARY_KEY_P8` | The full text of the App Store Connect API key, `AuthKey_XXXXXXXXXX.p8` |
| `NOTARY_KEY_ID` | That key's Key ID |
| `NOTARY_ISSUER_ID` | The Issuer ID shown above the keys list in App Store Connect |
