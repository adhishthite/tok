# GitHub automation and releases

The application source is public in `adhishthite/tok` (Apache-2.0). Signed
binary releases and Sparkle feeds are published to the separate public binary
repository `adhishthite/tok-releases`.

## Continuous integration

`.github/workflows/lint.yml` is the fast pull-request check. It runs on Linux on
every pull-request push and every push to main: swift-format lint with the Swift
6.4 image, the license file and header checks, shell syntax, Ruff, the Python
regression tests, and actionlint. It needs no Xcode and takes a few minutes.

`.github/workflows/ci.yml` is the full build and XCTest run, using macOS 26 and
Xcode 26.6. It runs on pull requests and pushes to main that change a build input
(`Sources`, `Tests`, `Resources`, `Scripts`, `Tools`, `Config`, `project.yml`,
`Makefile`, or the workflows), and on manual requests. The repository is public,
so hosted runner minutes are free. Every run validates tooling and runs `make
check` under the documented 300-second hosted deadline. The Sparkle package
checkout is cached between runs, keyed on `project.yml`. Only manual runs also
package a development ZIP, bounded at 240 seconds and retained for 14 days.
These are development artifacts, not signed public releases. Test results are
uploaded only when a run fails, and kept for three days.

## Automated GitHub Actions release route

`.github/workflows/release.yml` builds, signs, notarizes, verifies, generates a
signed Sparkle `appcast.xml`, and publishes `Tok.dmg`, `Tok.zip`, `appcast.xml`,
and `checksums.txt` directly to `adhishthite/tok-releases` as the latest release.

It runs on `macos-26` inside the `release` GitHub environment when:

- A tag matching `v*.*.*` is pushed to `adhishthite/tok` on a commit reachable
  from `origin/main` whose `MARKETING_VERSION` in `project.yml` matches the tag,
  or
- `workflow_dispatch` is run manually on `main` (optional `tag` input defaults
  to `v<MARKETING_VERSION>`).

Tok 1.1.0 and later support only macOS 26 or later on Apple silicon. Before
publishing or staging, `release.py` checks that the app contains only arm64 code
and declares the `project.yml` minimum, that the ZIP and the DMG contain that exact
app, and that the only appcast entry is for this build and carries that
`sparkle:minimumSystemVersion` and an arm64 `sparkle:hardwareRequirements`. The
embedded Sparkle framework stays universal. Tok 1.0.1 is the last release for
macOS 15 and Intel.

Every release requires a new `CURRENT_PROJECT_VERSION` in `project.yml`, and the
workflow refuses to overwrite an existing release tag. Before loading any signing
credentials, the workflow runs `make check-ci` and `make check`. Signing files
and the temporary keychain live only in `RUNNER_TEMP` and are removed in an
`if: always()` cleanup step.

### Required `release` environment configuration

Variables:

- `APPLE_TEAM_ID`: Apple Developer Team ID (for example `ATQ45ZSG3M`)
- `NOTARY_PROFILE`: Optional notarytool Keychain profile name (defaults to `TokCI`)

Secrets:

- `DEVELOPER_ID_CERTIFICATE_BASE64`: Base64-encoded Developer ID Application `.p12`
- `DEVELOPER_ID_CERTIFICATE_PASSWORD`: Passphrase for the `.p12` export
- `KEYCHAIN_PASSWORD`: Password for the temporary CI keychain
- `APPLE_ID`: Apple Account email for `notarytool`
- `APPLE_APP_SPECIFIC_PASSWORD`: App-specific password for `notarytool`
- `SPARKLE_ED_PRIVATE_KEY`: Base64 Ed25519 private key matching `SUPublicEDKey` in
  `Config/Info.plist` (exported once from the local Keychain via Sparkle's
  `generate_keys --account com.adhishthite.tok -x <temp-file>`)
- `TOK_RELEASES_TOKEN`: Fine-grained GitHub personal access token with
  `contents: write` scoped only to `adhishthite/tok-releases`

The production feed URL is
`https://github.com/adhishthite/tok-releases/releases/latest/download/appcast.xml`.
Archive URLs use the exact release tag. The app never includes a GitHub token.

### Cutting a release via GitHub Actions

1. Bump `MARKETING_VERSION` and increment `CURRENT_PROJECT_VERSION` in `project.yml`.
2. Commit and push to `main` after verifying `make check` and `make check-ci`.
3. Push the matching tag (for example `git tag v1.1.0 && git push origin v1.1.0`),
   or trigger `Release` via `workflow_dispatch` on `main`.
4. Verify the published release in `adhishthite/tok-releases` and confirm Sparkle
   discovers and installs the update cleanly.

## Local staging and recovery fallback

Local signing and notarization using the macOS Keychain (`Developer ID
Application`, `TokNotary`, and Sparkle account `com.adhishthite.tok`) remains
supported via `make distribute`, `make notarize-app`, `make notarize-dmg`, and
`python3 Scripts/ci/release.py stage-assets` (see `DISTRIBUTION.md`).

Before local staging, set these nonsecret inputs, using the tag for the version
in `project.yml`:

```sh
export GITHUB_REPOSITORY=adhishthite/tok
export TOK_RELEASE_REPOSITORY=adhishthite/tok-releases
export TOK_RELEASE_HOSTING_COMMIT=EXACT_PUBLIC_MAIN_COMMIT
export TOK_RELEASE_TAG=v1.1.0
export NOTARY_PROFILE=TokNotary
export TOK_EXPECTED_TEAM_ID=ATQ45ZSG3M
```

Saved notarization IDs remain under `build/notary/`; an unfinished Apple review
reuses its saved submission. Recover an ambiguous upload with
`Scripts/notarize.py --submission` rather than retrying an upload blindly. If a
CI release fails after notarization starts, the workflow uploads
`build/release-recovery.tar` (excluding all credentials) so the submission state
can be inspected.

## Validation

`make check` includes the release Python regression tests. `make check-ci`
validates workflow syntax (`actionlint`), signing helper Swift typechecks, and
Ruff Python lint.
