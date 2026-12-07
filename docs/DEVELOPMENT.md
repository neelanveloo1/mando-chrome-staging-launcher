# Development

## Local checks

Use **Node.js 22** and macOS for the full test suite. Node is needed by contributors, not by teammates running the packaged launcher.

```bash
npm ci
npm run format:check
npm test
bash tests/test-package.sh
npm run build
npm run package
```

Use `npm run format` to apply the checked-in formatting rules.

The package is written to `work/Mando-Chrome-Team-Installer.zip`. Packaging starts from a new archive each time, validates it, then replaces the output. Private staging artifacts, credentials, logs, dependencies, and web deployment files are excluded.

## Code map

| Area                                              | Responsibility                                                                 |
| ------------------------------------------------- | ------------------------------------------------------------------------------ |
| `Mando Chrome.app/Contents/Resources/launcher.sh` | Resolve Chrome/GitHub, verify downloads, install transactionally, open Chrome. |
| `prepare-bridge.js`                               | Add the narrow live-status adapter to a verified candidate.                    |
| `bridge-content.js` / `bridge-worker.js`          | Dashboard request → running staging worker → live response.                    |
| `native-host.js` / `live-status.sh`               | Bounded native messaging and a fixed, read-only GitHub releases query.         |
| `monitor.sh`                                      | Background updates only while Chrome is closed.                                |
| `web/`                                            | Plain HTML/CSS/JavaScript dashboard, with a separately tested status decision. |
| `scripts/`                                        | Build, packaging, and per-user installer configuration.                        |
| `tests/`                                          | Live protocol, error states, origin checks, update transactions, packaging.    |

There are no production JavaScript package dependencies. macOS built-in Bash, JavaScript for Automation, curl, and archive tools run the installed launcher.

## Live check

The dashboard communicates only with the current profile’s staging extension. The content script is limited to the exact dashboard origin. The worker validates the sender’s extension ID, origin, top-level frame, request type, and nonce.

The running worker reports its manifest version and an **upstream artifact SHA baked into its module**. It never substitutes an on-disk version marker for running identity. Its read-only native host queries the latest GitHub release through the user’s locally stored credential.

## Where the staging build comes from

CI in `MandoHQ/app` (see its `extension/RELEASING.md`) turns every push to `develop` into a GitHub Release tagged `ext/v<version>` and named `Extension <version> (develop)`, with every flavour’s zip attached. The launcher lists the newest releases, takes the newest non-draft one with that tag prefix and label that has `dist-staging.zip` attached, and uses the asset’s `digest` (`sha256:…`, published by GitHub for every asset) as the build identity. Rollback builds (`(rollback)`), listing branches (`(main)`, `(partner-…)`) and a release whose assets are still uploading are skipped. The asset is downloaded through the releases asset endpoint with `Accept: application/octet-stream`.

The zip committed at `extension/dist-staging.zip` is a leftover of the old hand-built process and is no longer refreshed; nothing here reads it.

A result expires after 45 seconds. A missing response, failed GitHub request, invalid build ID, unsupported Chrome, or running/latest mismatch cannot produce green. The worker coalesces concurrent requests and reuses a result for at most five seconds.

The page checks every 15 seconds while visible. A live GitHub request has a 10-second network timeout; the bridge and page have bounded response deadlines.

## Safe installation

The updater verifies the upstream ZIP’s expected size, sha256 digest, integrity, safe paths, absence of symlinks, Manifest V3, staging name, and stable key. Only then does it add the adapter to the isolated candidate.

The adapter adds nativeMessaging permission, a dashboard-only content script, and a distinct background entry point. Upstream source files are not rewritten; manifest additions and adapter files are explicit. This local adapter is not part of the upstream ZIP.

**Keep the entry point unique per artifact SHA and adapter revision.** Chrome can reuse an older MV3 worker registration when the URL is unchanged. Increment the adapter revision in both `prepare-bridge.js` and `launcher.sh` whenever the installed adapter changes; update its integration test too.

Files are replaced transactionally only while Chrome is closed, with a prior-version backup. Tests use isolated fixtures, never the user’s real extension directory.

## Staging identity

The launcher installs only a build whose manifest carries the key in `EXPECTED_MANIFEST_KEY`. That key is the staging extension’s identity in `MandoHQ/app` (`extension/src/manifest.staging.json`) and Chrome derives the extension ID from it. Since 24 November 2026 it is the key of the staging Chrome Web Store listing, ID `fggnehdmbmlkfnipkodifajajdemajgb`.

If the extension team changes the key again, every newer build is refused with “Staging extension identity changed”. Update all three places together and release a new installer:

- `EXPECTED_MANIFEST_KEY` and `EXPECTED_EXTENSION_ID` in `launcher.sh`
- the allowed origin in `native-host.js`
- `allowed_origins` in `scripts/install-native-host.js`

`tests/identity.test.mjs` fails if they disagree.

The extension folder is named after the first eight letters of the ID, today `~/Mando/StagingExtension-fggnehdm`, and that name follows `EXPECTED_EXTENSION_ID` on its own. Keep it that way. Chrome remembers an unpacked extension by ID and folder, and when a folder's manifest starts hashing to another ID Chrome keeps the old record, hides it, and then refuses to load anything from that folder after a restart. A new ID therefore needs a new folder, and teammates load that folder once with **Load unpacked**. The launcher removes the folders older launchers wrote and reminds the person on the next launch they can see. Update the folder name in the installer text and the docs when the ID changes; the same test checks them.

## Releases

1. Update `package.json`, its lockfile, `BUILD_INFO.json`, and the app’s `Info.plist`.
2. Increment the adapter revision if required.
3. Run all checks above and verify the live page in Chrome.
4. Commit and push to `main`; confirm macOS CI and Vercel succeed.
5. Tag the same commit `v<version>` (it must match `package.json`) and push the tag. CI builds the installer on macOS and publishes the GitHub release with asset name **Mando-Chrome-Team-Installer.zip**.
6. Verify the public latest-release download. Do not replace a published release silently.

The installer signs and verifies a temporary app before replacing the installed app. Source bundles are unsigned; shipped installers do not contain stale source signatures.

## Hosting

The Vercel project is connected to this repository and uses `vercel.json`. The current dashboard needs **no server-side GitHub token, device token, database, or Blob store**. The retired `/api/status` route returns HTTP 410 so old clients cannot keep uploading reports.

For another domain, update the exact origin in both adapter files, `prepare-bridge.js`, and `Open Mando Status.command`, then release an installer with a new adapter revision. Preview deployments intentionally cannot access the production-origin bridge.

Read [SECURITY.md](../SECURITY.md) and Chrome’s [native messaging documentation](https://developer.chrome.com/docs/extensions/develop/concepts/native-messaging).
