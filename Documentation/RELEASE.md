# Releasing Quill

Quill uses the shared [`dbuskariol/macos-release-kit`](https://github.com/dbuskariol/macos-release-kit) GitHub Actions release pipeline (`.github/workflows/release.yml`), which builds a universal (`arm64` + `x86_64`) Xcode archive with Developer ID signing, Hardened Runtime, and secure timestamps, notarizes and staples both the `.app` and `.dmg`, generates and signs the Sparkle 2 `appcast.xml` and update ZIP, writes `SHA256SUMS` and `release.json`, uploads dSYMs and notarization logs as workflow artifacts, and publishes the GitHub Release.

## Release identity

- Bundle: `com.dbuskariol.quill`; minimum macOS: 26.0.
- Feed: `https://github.com/dbuskariol/Quill/releases/latest/download/appcast.xml`.
- Sparkle key: EdDSA keypair generated specifically for Quill. The public key is committed in `Configuration/Quill-Info.plist` (`SUPublicEDKey`); the private key is stored in the GitHub `release` environment secret `SPARKLE_PRIVATE_KEY_BASE64` and is never committed. Sparkle's documented key rotation rules apply if the key is lost or compromised.
- Signing & notarization credentials: configured as GitHub secrets in the `release` deployment environment (`DEVELOPER_ID_P12_BASE64`, `DEVELOPER_ID_P12_PASSWORD`, `APPLE_DEVELOPMENT_TEAM`, `APP_STORE_CONNECT_KEY_P8_BASE64`, `APP_STORE_CONNECT_KEY_ID`, `APP_STORE_CONNECT_ISSUER_ID`). The workflow imports them into an ephemeral keychain and destroys all temporary credentials after the job completes.

Automatic update checks, downloads, and system profiling default off. Manual checking uses the signed feed. Feed verification and archive verification before extraction are required.

## Cutting a release

1. Update `MARKETING_VERSION` and increment `CURRENT_PROJECT_VERSION` in `project.yml` (and regenerate `Quill.xcodeproj` with `make generate` if `xcodegen` is installed, or update `Quill.xcodeproj` in sync).
2. Update `Documentation/RELEASE_NOTES.md`.
3. Run the local verification gate:
   ```sh
   make verify
   ```
4. Commit the verified changes using the repository's `dbuskariol` identity policy.
5. Tag and push (the tag must match `v<MARKETING_VERSION>`):
   ```sh
   git tag v0.1.7
   git push origin v0.1.7
   ```
6. GitHub Actions (`.github/workflows/release.yml`) automatically builds, signs, notarizes, staples, packages the DMG and Sparkle ZIP + `appcast.xml`, generates `SHA256SUMS` and `release.json`, uploads dSYMs/notarization logs as workflow artifacts, and publishes the GitHub Release.

You can also trigger `.github/workflows/release.yml` manually via `workflow_dispatch` on a branch to rehearse signing, notarization, and packaging without publishing a GitHub Release.

## Acceptance boundaries

Artifact validation does not establish permission-enabled expansion, VoiceOver, Zendesk editor paste behavior, or an actual older-to-newer Sparkle installation. Those remain explicit acceptance work. Test update rejection, interruption, offline behavior, and library preservation before claiming updater end-to-end acceptance. Quill supports SQLite schema v1 and JSON interchange v3, with no legacy migration or downgrade shim.

Official references: [Sparkle distribution and signing](https://sparkle-project.org/documentation/) and [Apple notarization](https://developer.apple.com/documentation/security/notarizing-macos-software-before-distribution).
