#!/bin/bash
# Run only from an owner-approved private job. No workflow invokes this script.
set -euo pipefail

if [ "$#" -ne 4 ]; then
  echo 'Usage: deliver-internal-ios-alpha.sh SIGNED.xcarchive INTERNAL-MANIFEST.json CLEAN-SOURCE-CHECKOUT LOCAL-RECEIPT.json' >&2
  exit 2
fi
archive="$1"
manifest="$2"
checkout="$3"
receipt="$4"
[[ ! -e "$receipt" && ! -L "$receipt" ]]
git_top="$(git rev-parse --show-toplevel)"
[[ "$PWD" == "$git_top" ]]
: "${APPLE_TEAM_ID:?}" "${APP_STORE_CONNECT_KEY_ID:?}" "${APP_STORE_CONNECT_ISSUER_ID:?}" "${ASC_KEY_PATH:?}" "${SIM_UDID:?}"

source_sha="$(jq -er '.source' "$manifest")"
version="$(jq -er '.surfaces.ios.version' "$manifest")"
build="$(jq -er '.surfaces.ios.build' "$manifest")"
node scripts/verify-internal-ios-alpha-ci.mjs "$source_sha"
[[ "$(git -C "$checkout" rev-parse HEAD)" == "$source_sha" ]]
[[ -z "$(git -C "$checkout" status --porcelain --untracked-files=all)" ]]

umask 077
work="$receipt.work"
mkdir -m 700 "$work"
work="$(cd "$work" && pwd)"
python3 scripts/internal-ios-alpha-export.py "$archive" "$manifest" "$work/verified" "$APPLE_TEAM_ID"
duo_type="$(xcrun simctl list devicetypes -j | jq -er '.devicetypes[] | select(.name == "iPhone Duo") | .identifier')"
xcrun simctl list devices booted -j | jq -e --arg id "$SIM_UDID" --arg type "$duo_type" '
  [.devices | to_entries[]
    | select(([.key | capture("^com[.]apple[.]CoreSimulator[.]SimRuntime[.]iOS-(?<major>[0-9]+)-(?<minor>[0-9]+)(-|$)")
      | (.major | tonumber), (.minor | tonumber)]) >= [27,1])
    | .value[] | select(.udid == $id and .deviceTypeIdentifier == $type and .state == "Booted")] | length == 1
' >/dev/null
(
  cd "$checkout"
  export PROJECT=PastaIOS/PastaIOS.xcodeproj SCHEME=PastaIOS
  export DERIVED_DATA="$work/DerivedData" STATE_DIR="$work/preflight"
  export RESULT_BUNDLE="$work/preflight/Duo.xcresult" DIAG_DIR="$work/preflight/diagnostics"
  scripts/ci-ios-e2e.sh build-for-testing
  scripts/ci-ios-e2e.sh test
)
# Recheck main CI and Apple group/build state immediately before mutation.
node scripts/verify-internal-ios-alpha-ci.mjs "$source_sha"
group="$(ruby scripts/internal-ios-alpha.rb preflight "$version" "$build")"
# Keep the local intent on failure, including an interrupted upload or polling
# run. Existing Apple builds are never adopted or re-uploaded by this command.
(set -o noclobber; jq -n --arg source "$source_sha" --arg version "$version" --arg build "$build" \
  '{source:$source,version:$version,build:$build,status:"upload_attempted"}' > "$receipt")

scripts/ci-xcodebuild.sh -exportArchive \
  -archivePath "$archive" \
  -exportOptionsPlist "$work/verified/ExportOptions.plist" \
  -exportPath "$work/export" \
  -authenticationKeyPath "$ASC_KEY_PATH" \
  -authenticationKeyID "$APP_STORE_CONNECT_KEY_ID" \
  -authenticationKeyIssuerID "$APP_STORE_CONNECT_ISSUER_ID"

ruby scripts/internal-ios-alpha.rb assign "$version" "$build" "$group" > "$work/apple.json"
# Update the local receipt only after Apple's audience and group readback.
jq --arg source "$source_sha" '. + {source:$source,status:"verified"}' "$work/apple.json" > "$work/receipt.json"
mv -f "$work/receipt.json" "$receipt"
