#!/bin/bash
# Poll App Store Connect until the build just uploaded by release-ios.yml has
# finished processing. `xcodebuild -exportArchive -destination upload` returns
# as soon as the upload is accepted; Apple then processes the binary for
# 5-30+ minutes and can still reject it (processingState INVALID / FAILED)
# without anything in the workflow noticing. This closes that gap.
#
#   VALID            -> exit 0 (the build is available in TestFlight)
#   rejected upload or unavailable linked build -> exit 1 with Apple diagnostics
#   timeout          -> exit 1: acceptance remains unverified (do not re-upload)
#
# Usage: scripts/ci-asc-wait-for-build.sh <marketing-version> <build-number>
#
# Environment:
#   APP_STORE_CONNECT_KEY_ID      the 10-character key id            (secret)
#   APP_STORE_CONNECT_ISSUER_ID   the issuer UUID                    (secret)
#   ASC_KEY_PATH                  path to the decoded AuthKey_<id>.p8 (installed by the workflow)
#   BUNDLE_ID                     app bundle id (default com.pasta.ios) - resolved to the ASC app id
#   ASC_TIMEOUT_MINUTES           default 45
#   ASC_POLL_SECONDS              default 60
#
# The JWT is minted with openssl (ES256) and re-minted on every request so it
# never outlives the 20-minute limit App Store Connect imposes.

set -euo pipefail

VERSION="${1:-}"
BUILD_NUMBER="${2:-}"
if [ -z "$VERSION" ] || [ -z "$BUILD_NUMBER" ]; then
  echo "usage: $0 <marketing-version> <build-number>" >&2
  exit 2
fi

: "${APP_STORE_CONNECT_KEY_ID:?APP_STORE_CONNECT_KEY_ID is required}"
: "${APP_STORE_CONNECT_ISSUER_ID:?APP_STORE_CONNECT_ISSUER_ID is required}"
: "${ASC_KEY_PATH:?ASC_KEY_PATH (path to the .p8 key) is required}"
BUNDLE_ID="${BUNDLE_ID:-com.pasta.ios}"
ASC_TIMEOUT_MINUTES="${ASC_TIMEOUT_MINUTES:-45}"
ASC_POLL_SECONDS="${ASC_POLL_SECONDS:-60}"
API="https://api.appstoreconnect.apple.com"

b64url() { openssl base64 -A | tr '+/' '-_' | tr -d '='; }

# ES256 JWT for the App Store Connect API. openssl emits an ASN.1 DER ECDSA
# signature; JOSE wants the raw 64-byte r||s, which python extracts here
# without any third-party module.
mint_jwt() {
  local now header payload signing_input der sig
  now=$(date +%s)
  header=$(printf '{"alg":"ES256","kid":"%s","typ":"JWT"}' "$APP_STORE_CONNECT_KEY_ID" | b64url)
  payload=$(printf '{"iss":"%s","iat":%s,"exp":%s,"aud":"appstoreconnect-v1"}' \
    "$APP_STORE_CONNECT_ISSUER_ID" "$now" "$((now + 600))" | b64url)
  signing_input="$header.$payload"
  der=$(printf '%s' "$signing_input" | openssl dgst -sha256 -sign "$ASC_KEY_PATH" | openssl base64 -A)
  sig=$(python3 - "$der" <<'PY'
import base64, sys
der = base64.b64decode(sys.argv[1])
# SEQUENCE { INTEGER r, INTEGER s }
assert der[0] == 0x30
i = 2 if der[1] < 0x80 else 2 + (der[1] & 0x7f)
def read_int(pos):
    assert der[pos] == 0x02
    length = der[pos + 1]
    value = der[pos + 2:pos + 2 + length]
    return int.from_bytes(value, "big"), pos + 2 + length
r, i = read_int(i)
s, _ = read_int(i)
raw = r.to_bytes(32, "big") + s.to_bytes(32, "big")
print(base64.urlsafe_b64encode(raw).decode().rstrip("="))
PY
)
  printf '%s.%s' "$signing_input" "$sig"
}

asc_get() {
  local url="$1" token
  token=$(mint_jwt)
  curl -sS --fail-with-body --max-time 30 \
    -H "Authorization: Bearer $token" \
    -H "Accept: application/json" \
    "$url"
}

echo "==> Resolving App Store Connect app id for $BUNDLE_ID"
APP_JSON=$(asc_get "$API/v1/apps?filter%5BbundleId%5D=$BUNDLE_ID&fields%5Bapps%5D=bundleId,name&limit=200") || {
  echo "::error::Could not query App Store Connect for app '$BUNDLE_ID'. Check APP_STORE_CONNECT_* secrets and the key's role."
  echo "$APP_JSON"
  exit 1
}
APP_ID=$(printf '%s' "$APP_JSON" | python3 -c '
import json, sys
data = json.load(sys.stdin)["data"]
matches = [app for app in data if app.get("attributes", {}).get("bundleId") == sys.argv[1]]
if len(matches) != 1 or not matches[0].get("id"):
    raise SystemExit(f"Expected one exact App Store Connect identity for {sys.argv[1]}; found {len(matches)} matching records")
print(matches[0]["id"])' "$BUNDLE_ID") || {
  echo "::error::Could not resolve a unique App Store Connect app for bundle id '$BUNDLE_ID'; refusing to poll another app."
  exit 1
}
echo "    app id: $APP_ID"

# Use the same upload identity and acceptance rules as app-ci v1.2.0.
# The vendored module is byte-for-byte from de84525fcece8403cb4e2bc8a22e9d51f17c9f30.
WAITER="$(dirname "$0")/asc-upload.mjs"
QUERY=$(node "$WAITER" url "$APP_ID" "$VERSION" "$BUILD_NUMBER")
DEADLINE=$(( $(date +%s) + ASC_TIMEOUT_MINUTES * 60 ))
echo "==> Waiting up to ${ASC_TIMEOUT_MINUTES} min for $VERSION ($BUILD_NUMBER)"
while :; do
  if RESP=$(asc_get "$QUERY"); then
    if ! STATE=$(node "$WAITER" inspect "$APP_ID" "$VERSION" "$BUILD_NUMBER" <<< "$RESP"); then
      exit 1
    fi
    echo "    $STATE"
    if [[ "$STATE" == "VALID "* ]]; then
      if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
        echo "App Store Connect processing: **VALID** (linked build ${STATE#VALID })" >> "$GITHUB_STEP_SUMMARY"
      fi
      exit 0
    fi
  else
    echo "App Store Connect request failed; retrying until the deadline." >&2
  fi
  if [ "$(date +%s)" -ge "$DEADLINE" ]; then
    echo "::error::Could not verify App Store Connect acceptance of $VERSION ($BUILD_NUMBER). Check the existing upload. Do not re-upload the same build number."
    exit 1
  fi
  sleep "$ASC_POLL_SECONDS"
done
