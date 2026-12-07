#!/bin/bash
set -euo pipefail
IFS=$'\n\t'
umask 022

readonly APP_NAME="Mando Chrome"
readonly REPOSITORY="MandoHQ/app"
# CI in MandoHQ/app (extension/RELEASING.md) turns every push to develop into a
# GitHub Release named "Extension <version> (develop)", tagged ext/v<version>,
# with dist-staging.zip attached. The asset's sha256 digest, published by GitHub
# alongside the asset, is the build identity used everywhere below.
readonly RELEASE_LABEL="develop"
readonly RELEASE_TAG_PREFIX="ext/v"
readonly ASSET_NAME="dist-staging.zip"
readonly MAX_RELEASES=30
readonly RELEASES_ENDPOINT="repos/${REPOSITORY}/releases?per_page=${MAX_RELEASES}"
readonly ASSETS_ENDPOINT="repos/${REPOSITORY}/releases/assets"
readonly BASE_DIR="$HOME/Mando"
readonly CACHE_DIR="$HOME/Library/Caches/MandoChrome"
readonly LOCK_DIR="$CACHE_DIR/update.lock"
readonly METADATA_FILENAME="mando-chrome-artifact.json"
readonly KEYCHAIN_SERVICE="com.mando.staging.github"
readonly EXPECTED_EXTENSION_NAME="Mando AI Docs - Staging"
# The staging extension's manifest key, which is also the key of its Chrome Web
# Store listing (MandoHQ/app extension/src/manifest.staging.json). Chrome derives
# the extension ID from it. When it changes, update the ID in native-host.js and
# scripts/install-native-host.js too; tests/identity.test.mjs holds them together.
readonly EXPECTED_MANIFEST_KEY="MIIBIjANBgkqhkiG9w0BAQEFAAOCAQ8AMIIBCgKCAQEAyEf+qDHqqWGXhmbVtgKYR6KqZh5lo/HbrGyO89knHDjgoDfTtEqNgl9QanJFnUd3xXrdQaJr8puLZ2xl3KKuqWKn9fqly4d1RZ5NX87YDnAQ06+EfOfzlCN4xUDx4OUSPai+CgWqaxwvW2+HryjlH7kwUpuYLkDmbnvbxvginE1+AUay+191jQPCCFfjhQU4A0G6JTOWuufg4l4tYa+ShPZ+BLChsXrQlC/xgwIWDlWY9BYZsnIc0q514xrI42JBf//oW86ELysqg4Y82W4mkLhHWyEhnO67iqp0K3UJRo51CTNpWAkmeUCAG8wv7n9GKxGofOxx9w49jV+3pv0afwIDAQAB"
readonly EXPECTED_EXTENSION_ID="fggnehdmbmlkfnipkodifajajdemajgb"
# One folder per extension identity. Chrome remembers an unpacked extension by
# ID and folder. After the key change, the old ID's record stays in the profile,
# hidden, still pointing at the old folder. While that folder holds a build,
# Chrome loads neither that record nor a new one on the same folder after a
# restart, so the extension vanishes every time Chrome reopens. A folder named
# after the ID never collides with an older identity's record.
readonly EXTENSION_DIR="$HOME/Mando/StagingExtension-${EXPECTED_EXTENSION_ID:0:8}"
readonly PREVIOUS_DIR="$EXTENSION_DIR.previous"
readonly TRANSACTION_BACKUP="$HOME/Mando/.StagingExtension-${EXPECTED_EXTENSION_ID:0:8}.transaction-backup"
# Where launchers before 1.2.4 kept staging, whatever its identity.
readonly LEGACY_EXTENSION_DIR="$HOME/Mando/StagingExtension"
readonly LEGACY_PREVIOUS_DIR="$HOME/Mando/StagingExtension.previous"
readonly LEGACY_TRANSACTION_BACKUP="$HOME/Mando/.StagingExtension.transaction-backup"
readonly RELOAD_PENDING_MARKER="$HOME/Mando/.load-unpacked-pending"
readonly RELOAD_MESSAGE="Staging moved to a new folder so Chrome keeps it between restarts. In Chrome, open the Extensions page, turn on Developer mode, click Load unpacked and choose $EXTENSION_DIR. You only do this once."
readonly STALE_MESSAGE="Mando Chrome has been updated. Close Chrome when convenient, then reopen it using Mando Chrome."
readonly AUTH_MESSAGE="Mando Chrome cannot read the private staging build. Sign in with GitHub CLI, or store a read-only token in macOS Keychain."
readonly VERIFY_MESSAGE="Mando Chrome could not verify the latest build. Existing extension files were left untouched."
readonly IDENTITY_MESSAGE="The staging extension changed its identity and this version of Mando Chrome does not recognise it. Existing extension files were left untouched. Install the latest Mando Chrome launcher, then open it again."
readonly DOWNLOAD_MESSAGE="GitHub did not finish the staging download after several automatic retries. Existing extension files were left untouched. Close Chrome and try Mando Chrome again in a minute."
readonly NO_RELEASE_MESSAGE="GitHub has no staging release that Mando Chrome recognises. Existing extension files were left untouched. Ask the extension team whether the release pipeline changed."
readonly CHROME_BUNDLE_ID="com.google.Chrome"
readonly MINIMUM_CHROME_MAJOR=116
readonly RESOURCE_DIR_LAUNCHER="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

WORK_ROOT=""
LOCK_HELD=0
GITHUB_MODE=""
GH_BIN=""
GITHUB_TOKEN=""
# Set by select_staging_release from the GitHub Releases response.
REMOTE_TAG=""
REMOTE_VERSION=""
REMOTE_ASSET_ID=""
REMOTE_SIZE=""
REMOTE_SHA=""

log() {
  /bin/echo "$(/bin/date -u '+%Y-%m-%dT%H:%M:%SZ') $*"
}

show_alert() {
  local title="$1"
  local message="$2"
  log "ALERT: $title: $message"
  if [[ "${MANDO_STAGING_NO_UI:-0}" == "1" || "${MANDO_STAGING_BACKGROUND:-0}" == "1" ]]; then
    return 0
  fi
  /usr/bin/osascript - "$title" "$message" <<'APPLESCRIPT' >/dev/null 2>&1 || true
on run argv
  display alert (item 1 of argv) message (item 2 of argv) as critical buttons {"OK"} default button "OK"
end run
APPLESCRIPT
}

show_notification() {
  local message="$1"
  log "NOTIFICATION: $message"
  if [[ "${MANDO_STAGING_NO_UI:-0}" == "1" || "${MANDO_STAGING_BACKGROUND:-0}" == "1" ]]; then
    return 0
  fi
  /usr/bin/osascript - "$message" <<'APPLESCRIPT' >/dev/null 2>&1 || true
on run argv
  display notification (item 1 of argv) with title "Mando Chrome"
end run
APPLESCRIPT
}

cleanup() {
  local exit_code=$?
  trap - EXIT HUP INT TERM
  if [[ -n "$WORK_ROOT" && -d "$WORK_ROOT" ]]; then
    /bin/rm -rf -- "$WORK_ROOT"
  fi
  if [[ "$LOCK_HELD" == "1" && -d "$LOCK_DIR" ]]; then
    /bin/rm -rf -- "$LOCK_DIR"
  fi
  exit "$exit_code"
}
trap cleanup EXIT HUP INT TERM

fail() {
  local title="$1"
  local user_message="$2"
  local technical_message="${3:-$2}"
  log "ERROR: $technical_message"
  show_alert "$title" "$user_message"
  exit 1
}

acquire_lock() {
  /bin/mkdir -p "$CACHE_DIR"
  /bin/chmod 700 "$CACHE_DIR" 2>/dev/null || true

  if /bin/mkdir "$LOCK_DIR" 2>/dev/null; then
    LOCK_HELD=1
    /bin/echo "$$" > "$LOCK_DIR/pid"
    return 0
  fi

  local now modified age
  now=$(/bin/date +%s)
  modified=$(/usr/bin/stat -f '%m' "$LOCK_DIR" 2>/dev/null || /bin/echo 0)
  age=$((now - modified))

  if (( age > 900 )); then
    log "Removing updater lock older than 15 minutes"
    /bin/rm -rf -- "$LOCK_DIR"
    if /bin/mkdir "$LOCK_DIR" 2>/dev/null; then
      LOCK_HELD=1
      /bin/echo "$$" > "$LOCK_DIR/pid"
      return 0
    fi
  fi

  show_alert "Mando Chrome is already running" "Another update check is already in progress."
  exit 0
}

is_chrome_running() {
  if [[ -n "${MANDO_STAGING_TEST_CHROME_RUNNING:-}" ]]; then
    [[ "$MANDO_STAGING_TEST_CHROME_RUNNING" == "1" ]]
    return
  fi

  local result
  result=$(/usr/bin/osascript -l JavaScript -e \
    'ObjC.import("AppKit"); $.NSRunningApplication.runningApplicationsWithBundleIdentifier("com.google.Chrome").count > 0' \
    2>/dev/null || /bin/echo "false")
  [[ "$result" == "true" ]]
}

resolve_chrome_version() {
  local version
  version=$(/usr/bin/osascript -l JavaScript <<'JAVASCRIPT' 2>/dev/null || true
(function () {
  ObjC.import("AppKit");
  ObjC.import("Foundation");
  const appURL = $.NSWorkspace.sharedWorkspace.URLForApplicationWithBundleIdentifier("com.google.Chrome");
  if (!appURL) return "";
  const bundle = $.NSBundle.bundleWithURL(appURL);
  const value = bundle.objectForInfoDictionaryKey("CFBundleShortVersionString");
  return value ? ObjC.unwrap(value) : "";
})();
JAVASCRIPT
)
  [[ "$version" =~ ^[0-9]+(\.[0-9]+)*$ ]] || return 1
  /bin/echo "$version"
}

chrome_version_is_supported() {
  local version="$1"
  local major="${version%%.*}"
  [[ "$version" =~ ^[0-9]+(\.[0-9]+)*$ ]] || return 1
  (( 10#$major >= MINIMUM_CHROME_MAJOR ))
}

ensure_supported_chrome() {
  local version
  version="$(resolve_chrome_version || true)"
  if [[ -z "$version" ]]; then
    fail "Google Chrome was not found" "Install Google Chrome, then open Mando Chrome again."
  fi
  if ! chrome_version_is_supported "$version"; then
    fail "Google Chrome needs an update" "Mando Chrome requires Google Chrome 116 or later. Update Chrome from Chrome > About Google Chrome, then open Mando Chrome again." "Unsupported Google Chrome version $version; minimum is $MINIMUM_CHROME_MAJOR"
  fi
  log "Google Chrome version $version satisfies minimum $MINIMUM_CHROME_MAJOR"
}

open_chrome() {
  [[ "${MANDO_STAGING_BACKGROUND:-0}" == "1" ]] && return 0
  log "Opening Chrome by bundle identifier"
  if ! /usr/bin/open -b "$CHROME_BUNDLE_ID"; then
    fail "Google Chrome was not found" "Install Google Chrome, then open Mando Chrome again."
  fi
}

resolve_gh() {
  local candidate
  for candidate in \
    "${MANDO_STAGING_GH_BIN:-}" \
    "/opt/homebrew/bin/gh" \
    "/usr/local/bin/gh" \
    "/usr/bin/gh"; do
    if [[ -n "$candidate" && -x "$candidate" ]]; then
      /bin/echo "$candidate"
      return 0
    fi
  done
  return 1
}

configure_github_auth() {
  local cli_token=""
  GH_BIN="$(resolve_gh || true)"
  # Credential discovery must stay local. A live `gh api user` probe makes a
  # transient GitHub/API/network failure look like a missing login even when
  # Finder-launched apps can read the same Keychain credential as Terminal.
  if [[ -n "$GH_BIN" ]]; then
    cli_token="$("$GH_BIN" auth token -h github.com 2>/dev/null || true)"
  fi
  if [[ -n "$cli_token" ]]; then
    # Use the same curl path as the direct-Keychain fallback. gh 2.87.2 can
    # corrupt/fail on binary Contents API output with "transform: short source
    # buffer" even though metadata requests work. curl receives the raw bytes
    # without putting the credential in its process arguments.
    GITHUB_MODE="token"
    GITHUB_TOKEN="$cli_token"
    log "Using GitHub CLI credential from $GH_BIN"
    return 0
  fi

  if [[ -x /usr/bin/security ]]; then
    GITHUB_TOKEN=$(/usr/bin/security find-generic-password \
      -a "$USER" \
      -s "$KEYCHAIN_SERVICE" \
      -w 2>/dev/null || true)
  fi

  if [[ -n "$GITHUB_TOKEN" ]]; then
    GITHUB_MODE="token"
    log "Using GitHub token from macOS Keychain"
    return 0
  fi

  return 1
}

curl_github_to_file() {
  local accept_header="$1"
  local url="$2"
  local destination="$3"

  # Read the credential through stdin rather than exposing it in curl's process arguments.
  {
    printf 'url = "%s"\n' "$url"
    printf 'header = "Authorization: Bearer %s"\n' "$GITHUB_TOKEN"
    printf 'header = "Accept: %s"\n' "$accept_header"
    printf 'header = "X-GitHub-Api-Version: 2022-11-28"\n'
    printf 'header = "User-Agent: mando-chrome-launcher"\n'
  } | /usr/bin/curl \
    --config - \
    --fail \
    --location \
    --silent \
    --show-error \
    --connect-timeout 10 \
    --max-time 120 \
    --retry 4 \
    --retry-delay 2 \
    --retry-max-time 90 \
    --retry-all-errors \
    --proto '=https' \
    --tlsv1.2 \
    --output "$destination"
}

# The newest releases of MandoHQ/app, newest first. Each carries its assets
# with GitHub's own sha256 digest for every file.
fetch_metadata() {
  local destination="$1"
  curl_github_to_file \
    "application/vnd.github+json" \
    "https://api.github.com/${RELEASES_ENDPOINT}" \
    "$destination"
}

# The asset endpoint answers with a redirect to GitHub's download host; curl
# follows it and, because the host changes, drops the Authorization header
# on the way, which is what that host expects.
fetch_artifact() {
  local destination="$1"
  curl_github_to_file \
    "application/octet-stream" \
    "https://api.github.com/${ASSETS_ENDPOINT}/${REMOTE_ASSET_ID}" \
    "$destination"
}

plist_extract() {
  local key="$1"
  local file="$2"
  /usr/bin/plutil -extract "$key" raw -o - "$file" 2>/dev/null
}

# Pick the staging build from a releases response: the newest non-draft
# release whose tag starts with ext/v, whose name ends in "(develop)" and
# which has dist-staging.zip attached with a sha256 digest. Rollback builds
# ("(rollback)") and listing branches (main, partner-*) are skipped, and a
# release whose assets are still uploading falls through to the one before.
select_staging_release() {
  local metadata="$1"
  local index asset_index tag name draft asset_name digest

  REMOTE_TAG=""
  REMOTE_VERSION=""
  REMOTE_ASSET_ID=""
  REMOTE_SIZE=""
  REMOTE_SHA=""

  for (( index = 0; index < MAX_RELEASES; index++ )); do
    tag="$(plist_extract "$index.tag_name" "$metadata" || true)"
    [[ -n "$tag" ]] || break
    name="$(plist_extract "$index.name" "$metadata" || true)"
    draft="$(plist_extract "$index.draft" "$metadata" || true)"
    [[ "$tag" == "$RELEASE_TAG_PREFIX"* ]] || continue
    [[ "$name" == *"($RELEASE_LABEL)" ]] || continue
    [[ "$draft" != "true" ]] || continue

    for (( asset_index = 0; asset_index < 64; asset_index++ )); do
      asset_name="$(plist_extract "$index.assets.$asset_index.name" "$metadata" || true)"
      [[ -n "$asset_name" ]] || break
      [[ "$asset_name" == "$ASSET_NAME" ]] || continue
      digest="$(plist_extract "$index.assets.$asset_index.digest" "$metadata" || true)"
      REMOTE_TAG="$tag"
      REMOTE_VERSION="${tag#"$RELEASE_TAG_PREFIX"}"
      REMOTE_ASSET_ID="$(plist_extract "$index.assets.$asset_index.id" "$metadata" || true)"
      REMOTE_SIZE="$(plist_extract "$index.assets.$asset_index.size" "$metadata" || true)"
      REMOTE_SHA="${digest#sha256:}"
      break 2
    done
  done

  [[ "$REMOTE_SHA" =~ ^[0-9a-f]{64}$ ]] || return 1
  [[ "$REMOTE_ASSET_ID" =~ ^[0-9]+$ ]] || return 1
  [[ "$REMOTE_SIZE" =~ ^[0-9]+$ ]] || return 1
  return 0
}

file_size() {
  /usr/bin/stat -f '%z' "$1"
}

compute_sha256() {
  /usr/bin/shasum -a 256 "$1" | /usr/bin/awk '{print $1}'
}

bridge_is_current() {
  local marker="$EXTENSION_DIR/mando-health-bridge.json"
  [[ -f "$marker" ]] && [[ "$(plist_extract version "$marker" || true)" == "4" ]] && [[ "$(plist_extract artifactSha "$marker" || true)" == "$(read_installed_sha || true)" ]]
}

read_installed_sha() {
  local metadata="$EXTENSION_DIR/$METADATA_FILENAME"
  if [[ ! -f "$metadata" ]]; then
    return 1
  fi
  plist_extract "artifact_sha" "$metadata"
}

validate_zip_entry() {
  local entry="$1"
  local normalized="${entry%/}"

  [[ -n "$entry" ]] || return 0
  [[ "$entry" != /* ]] || return 1
  [[ "$entry" != *'\\'* ]] || return 1
  [[ "$entry" != *$'\r'* ]] || return 1
  [[ "$normalized" != *:* ]] || return 1

  case "/$normalized/" in
    *"/../"*) return 1 ;;
  esac

  return 0
}

validate_zip_paths() {
  local zip_file="$1"
  local entry
  while IFS= read -r entry; do
    if ! validate_zip_entry "$entry"; then
      log "Unsafe ZIP entry rejected: $entry"
      return 1
    fi
  done < <(/usr/bin/unzip -Z1 "$zip_file")
}

validate_manifest() {
  local root="$1"
  local manifest="$root/manifest.json"
  local manifest_version name key

  [[ -f "$manifest" ]] || return 1

  manifest_version="$(plist_extract "manifest_version" "$manifest" || true)"
  name="$(plist_extract "name" "$manifest" || true)"
  key="$(plist_extract "key" "$manifest" || true)"

  [[ "$manifest_version" == "3" ]] || return 1
  [[ "$name" == "$EXPECTED_EXTENSION_NAME" ]] || return 1
  [[ "$key" == "$EXPECTED_MANIFEST_KEY" ]] || return 1

  return 0
}

# A build that is the Mando staging extension in every respect except its key:
# the extension team gave staging a new identity and this launcher predates it.
manifest_identity_changed() {
  local root="$1"
  local manifest="$root/manifest.json"
  local manifest_version name key

  [[ -f "$manifest" ]] || return 1

  manifest_version="$(plist_extract "manifest_version" "$manifest" || true)"
  name="$(plist_extract "name" "$manifest" || true)"
  key="$(plist_extract "key" "$manifest" || true)"

  [[ "$manifest_version" == "3" ]] || return 1
  [[ "$name" == "$EXPECTED_EXTENSION_NAME" ]] || return 1
  [[ -n "$key" && "$key" != "$EXPECTED_MANIFEST_KEY" ]]
}

find_extension_root() {
  local extract_dir="$1"
  local item
  local -a top_entries=()

  if [[ -f "$extract_dir/manifest.json" ]]; then
    /bin/echo "$extract_dir"
    return 0
  fi

  while IFS= read -r -d '' item; do
    top_entries+=("$item")
  done < <(/usr/bin/find "$extract_dir" \
    -mindepth 1 \
    -maxdepth 1 \
    ! -name '__MACOSX' \
    ! -name '.DS_Store' \
    -print0)

  if [[ "${#top_entries[@]}" -ne 1 ]]; then
    return 1
  fi

  if [[ ! -d "${top_entries[0]}" || ! -f "${top_entries[0]}/manifest.json" ]]; then
    return 1
  fi

  /bin/echo "${top_entries[0]}"
}

write_artifact_metadata() {
  local root="$1"
  local artifact_sha="$2"
  local release_tag="${3:-}"
  local version="${4:-}"
  local installed_at
  installed_at=$(/bin/date -u '+%Y-%m-%dT%H:%M:%SZ')

  /bin/cat > "$root/$METADATA_FILENAME" <<JSON
{
  "artifact_sha": "$artifact_sha",
  "release_tag": "$release_tag",
  "version": "$version",
  "installed_at": "$installed_at"
}
JSON
}

fail_update_and_open_chrome() {
  local title="$1"
  local user_message="$2"
  local technical_message="${3:-$2}"
  log "ERROR: $technical_message"
  show_alert "$title" "$user_message"
  open_chrome
  exit 1
}

recover_interrupted_install() {
  [[ -e "$TRANSACTION_BACKUP" ]] || return 0

  log "Recovering an interrupted staging extension transaction"
  if [[ ! -e "$EXTENSION_DIR" ]]; then
    /bin/mv -- "$TRANSACTION_BACKUP" "$EXTENSION_DIR"
    return 0
  fi

  local recovered_sha
  recovered_sha="$(read_installed_sha || true)"
  if validate_manifest "$EXTENSION_DIR" && [[ "$recovered_sha" =~ ^[0-9a-f]{64}$ ]]; then
    /bin/rm -rf -- "$PREVIOUS_DIR"
    /bin/mv -- "$TRANSACTION_BACKUP" "$PREVIOUS_DIR"
    return 0
  fi

  /bin/rm -rf -- "$EXTENSION_DIR"
  /bin/mv -- "$TRANSACTION_BACKUP" "$EXTENSION_DIR"
}

install_candidate_transactionally() {
  local candidate="$1"
  local artifact_sha="$2"
  local had_previous=0
  local installed_sha

  /bin/rm -rf -- "$TRANSACTION_BACKUP"

  if [[ -e "$EXTENSION_DIR" ]]; then
    /bin/mv -- "$EXTENSION_DIR" "$TRANSACTION_BACKUP"
    had_previous=1
  fi

  if ! /bin/mv -- "$candidate" "$EXTENSION_DIR"; then
    if [[ "$had_previous" == "1" && -e "$TRANSACTION_BACKUP" ]]; then
      /bin/mv -- "$TRANSACTION_BACKUP" "$EXTENSION_DIR" || true
    fi
    return 1
  fi

  installed_sha="$(read_installed_sha || true)"
  if ! validate_manifest "$EXTENSION_DIR" || [[ "$installed_sha" != "$artifact_sha" ]]; then
    /bin/rm -rf -- "$EXTENSION_DIR"
    if [[ "$had_previous" == "1" && -e "$TRANSACTION_BACKUP" ]]; then
      /bin/mv -- "$TRANSACTION_BACKUP" "$EXTENSION_DIR" || true
    fi
    return 1
  fi

  if [[ "$had_previous" == "1" && -e "$TRANSACTION_BACKUP" ]]; then
    /bin/rm -rf -- "$PREVIOUS_DIR"
    if ! /bin/mv -- "$TRANSACTION_BACKUP" "$PREVIOUS_DIR"; then
      log "Could not rotate last-known-good backup; leaving $TRANSACTION_BACKUP in place"
    fi
  fi

  /bin/chmod -R u+rwX,go+rX "$EXTENSION_DIR" 2>/dev/null || true
  return 0
}

# Remove the pre-1.2.4 folders once this identity's folder is installed, so the
# hidden record Chrome keeps for the old identity has nothing left to load.
# Only folders this launcher wrote are removed, and only while Chrome is closed.
retire_legacy_install() {
  local dir retired=0

  [[ -d "$EXTENSION_DIR" ]] || return 0
  for dir in "$LEGACY_EXTENSION_DIR" "$LEGACY_PREVIOUS_DIR" "$LEGACY_TRANSACTION_BACKUP"; do
    [[ -d "$dir" && ! -L "$dir" ]] || continue
    if [[ -f "$dir/$METADATA_FILENAME" || "$(plist_extract "name" "$dir/manifest.json" || true)" == "$EXPECTED_EXTENSION_NAME" ]]; then
      /bin/rm -rf -- "$dir"
      retired=1
      log "Removed legacy staging folder $dir"
    else
      log "Left $dir in place: it is not a folder this launcher wrote"
    fi
  done

  if [[ "$retired" == "1" ]]; then
    : > "$RELOAD_PENDING_MARKER"
  fi
}

# Every successful path ends here. Chrome has to be pointed at the new folder
# once; the reminder waits for a launch a person can see.
finish_and_open_chrome() {
  if ! is_chrome_running; then
    retire_legacy_install
  fi
  if [[ -e "$RELOAD_PENDING_MARKER" && "${MANDO_STAGING_BACKGROUND:-0}" != "1" && "${MANDO_STAGING_NO_UI:-0}" != "1" ]]; then
    show_alert "One step left in Chrome" "$RELOAD_MESSAGE"
    /bin/rm -f -- "$RELOAD_PENDING_MARKER"
  fi
  open_chrome
}

main() {
  local metadata_file remote_sha remote_size installed_sha
  local chrome_was_running zip_file actual_size computed_sha extract_dir candidate

  [[ "$(/usr/bin/uname -s)" == "Darwin" ]] || fail "$APP_NAME" "This launcher only runs on macOS."

  ensure_supported_chrome

  /bin/mkdir -p "$BASE_DIR" "$CACHE_DIR"
  /bin/chmod 700 "$BASE_DIR" "$CACHE_DIR" 2>/dev/null || true
  acquire_lock

  chrome_was_running=0
  if is_chrome_running; then
    chrome_was_running=1
  fi

  if [[ -e "$TRANSACTION_BACKUP" ]]; then
    if [[ "$chrome_was_running" == "1" ]]; then
      show_alert "Mando Chrome recovery required" "A prior update was interrupted. Close Chrome normally, then reopen it using Mando Chrome. No extension files were changed while Chrome was running."
      open_chrome
      exit 0
    fi
    if ! recover_interrupted_install; then
      fail_update_and_open_chrome "Staging recovery failed" "$VERIFY_MESSAGE"
    fi
  fi

  if ! configure_github_auth; then
    show_alert "GitHub sign-in required" "$AUTH_MESSAGE"
    open_chrome
    exit 1
  fi

  WORK_ROOT=$(/usr/bin/mktemp -d "$BASE_DIR/.staging-update.XXXXXX")
  metadata_file="$WORK_ROOT/github-metadata.json"

  if ! fetch_metadata "$metadata_file"; then
    fail_update_and_open_chrome "Unable to check for a staging update" "$VERIFY_MESSAGE"
  fi

  if ! select_staging_release "$metadata_file"; then
    fail_update_and_open_chrome "No staging release found" "$NO_RELEASE_MESSAGE" "None of the latest $MAX_RELEASES releases of $REPOSITORY is a non-draft ${RELEASE_TAG_PREFIX}* release labelled ($RELEASE_LABEL) with $ASSET_NAME and a sha256 digest"
  fi
  remote_sha="$REMOTE_SHA"
  remote_size="$REMOTE_SIZE"

  installed_sha="$(read_installed_sha || true)"
  chrome_was_running=0
  if is_chrome_running; then
    chrome_was_running=1
  fi

  log "Installed SHA: ${installed_sha:-none}; latest release: $REMOTE_TAG (asset $REMOTE_ASSET_ID, sha256 $remote_sha); Chrome running: $chrome_was_running"

  if [[ "$installed_sha" == "$remote_sha" ]] && bridge_is_current; then
    finish_and_open_chrome
    exit 0
  fi

  if [[ "$chrome_was_running" == "1" ]]; then
    show_alert "Mando Chrome update required" "$STALE_MESSAGE"
    open_chrome
    exit 0
  fi

  show_notification "Installing staging extension $REMOTE_VERSION"
  zip_file="$WORK_ROOT/$ASSET_NAME"

  if ! fetch_artifact "$zip_file"; then
    fail_update_and_open_chrome "Update download failed" "$DOWNLOAD_MESSAGE"
  fi

  actual_size="$(file_size "$zip_file")"
  if [[ "$actual_size" != "$remote_size" ]]; then
    fail_update_and_open_chrome "Incomplete staging download" "$VERIFY_MESSAGE" "Expected $remote_size bytes, received $actual_size"
  fi

  computed_sha="$(compute_sha256 "$zip_file")"
  if [[ "$computed_sha" != "$remote_sha" ]]; then
    fail_update_and_open_chrome "Staging verification failed" "$VERIFY_MESSAGE" "Expected sha256 $remote_sha, computed $computed_sha"
  fi

  if ! /usr/bin/unzip -tq "$zip_file" >/dev/null; then
    fail_update_and_open_chrome "Invalid staging ZIP" "$VERIFY_MESSAGE"
  fi

  if ! validate_zip_paths "$zip_file"; then
    fail_update_and_open_chrome "Unsafe staging ZIP" "$VERIFY_MESSAGE"
  fi

  extract_dir="$WORK_ROOT/extracted"
  /bin/mkdir -p "$extract_dir"
  if ! /usr/bin/unzip -qq "$zip_file" -d "$extract_dir"; then
    fail_update_and_open_chrome "Staging extraction failed" "$VERIFY_MESSAGE"
  fi

  if [[ -n "$(/usr/bin/find "$extract_dir" -type l -print -quit)" ]]; then
    fail_update_and_open_chrome "Invalid staging contents" "$VERIFY_MESSAGE" "ZIP contained a symbolic link"
  fi

  candidate="$(find_extension_root "$extract_dir" || true)"
  if [[ -n "$candidate" ]] && manifest_identity_changed "$candidate"; then
    fail_update_and_open_chrome "Staging extension identity changed" "$IDENTITY_MESSAGE" "Manifest key in $REMOTE_TAG is not the key this launcher pins for extension ID $EXPECTED_EXTENSION_ID"
  fi
  if [[ -z "$candidate" ]] || ! validate_manifest "$candidate"; then
    fail_update_and_open_chrome "Wrong staging extension" "$VERIFY_MESSAGE" "ZIP did not contain exactly one valid Mando staging extension root"
  fi

  write_artifact_metadata "$candidate" "$remote_sha" "$REMOTE_TAG" "$REMOTE_VERSION"

  # Add the adapter only to the verified candidate, never the running extension.
  if ! /usr/bin/osascript -l JavaScript "$RESOURCE_DIR_LAUNCHER/prepare-bridge.js" "$candidate" "$RESOURCE_DIR_LAUNCHER" "$remote_sha"; then
    fail_update_and_open_chrome "Live status setup failed" "$VERIFY_MESSAGE"
  fi

  if is_chrome_running; then
    show_alert "Mando Chrome update required" "$STALE_MESSAGE"
    open_chrome
    exit 0
  fi

  if ! install_candidate_transactionally "$candidate" "$remote_sha"; then
    fail_update_and_open_chrome "Staging installation failed" "$VERIFY_MESSAGE" "Transactional install failed and prior files were restored"
  fi

  log "Installed staging release $REMOTE_TAG ($remote_sha)"
  show_notification "Mando Chrome is current: staging $REMOTE_VERSION"
  finish_and_open_chrome
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
