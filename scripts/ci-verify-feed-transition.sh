#!/bin/bash
# Check the candidate using the trust settings of a real, previously shipped Mac.
set -euo pipefail
train=${1:?expected stable or alpha}
app=${2:?expected signed app}
dmg=${3:?expected candidate DMG}
feed=${4:?expected generated appcast}
case "$train" in
  stable)
    baseline=v1.11.0/Pasta-1.11.0.dmg
    digest=8803c401ebadb49251553e6e828dfde05b2517080abb5e014233b2abb87e8b28
    name=Pasta
    feed_path=/appcast.xml
    ;;
  alpha)
    baseline=alpha-build-54/Pasta-Alpha-1.9.0.dmg
    digest=1a28bdc811a54e2bce50948009447479057cae4202a8bee989b56df80c4bcb63
    name='Pasta Alpha'
    feed_path=/alpha/appcast.xml
    ;;
  *) echo "Unknown release train: $train" >&2; exit 2 ;;
esac
scratch=$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/pasta-legacy.XXXXXX")
mkdir "$scratch/mount"
cleanup() {
  if mount | grep -Fq " on $scratch/mount "; then
    hdiutil detach "$scratch/mount" || return 1
  fi
  rm -rf "$scratch"
}
trap cleanup EXIT
curl --fail --location --retry 3 --max-time 120 --proto '=https' --proto-redir '=https' \
  "https://github.com/crmitchelmore/pasta/releases/download/$baseline" -o "$scratch/baseline.dmg"
printf '%s  %s\n' "$digest" "$scratch/baseline.dmg" | shasum -a 256 -c -
hdiutil attach "$scratch/baseline.dmg" -mountpoint "$scratch/mount" -nobrowse -readonly -noautoopen
old="$scratch/mount/$name.app"
codesign --verify --deep --strict "$old"
# Only an immutable candidate that predates the migration may retain its old URL.
# New descendants cannot opt out by putting a legacy hostname back into config.
introduced=$(git log -1 --first-parent --diff-filter=A --format=%H "$GITHUB_SHA" -- scripts/ci-verify-feed-transition.sh)
test -n "$introduced"
expected_origin=https://pasta.thinkplay.chatgpt.site
if git merge-base --is-ancestor "$(git rev-parse HEAD)" "$introduced^"; then
  expected_origin=https://pasta-app.com
fi
python3 - "$old" "$app" "$feed_path" "$feed" "$dmg" "$expected_origin" <<'PY'
from pathlib import Path
import plistlib
import subprocess
import sys
import xml.etree.ElementTree as ET

old_app, new_app, feed_path, feed, dmg, expected_origin = sys.argv[1:]
def info(bundle):
    with (Path(bundle) / "Contents/Info.plist").open("rb") as file:
        return plistlib.load(file)
old, new = info(old_app), info(new_app)
for key in ("CFBundleIdentifier", "SUPublicEDKey"):
    if not old.get(key) or old[key] != new.get(key):
        raise SystemExit(f"Legacy client mismatch: {key}")
if old["SUFeedURL"] != "https://pasta-app.com" + feed_path:
    raise SystemExit("Unexpected baseline feed")
if new["SUFeedURL"] != expected_origin + feed_path:
    raise SystemExit("Unexpected candidate feed")
item = ET.parse(feed).find("./channel/item")
ns = "{http://www.andymatuschak.org/xml-namespaces/sparkle}"
build = int(new["CFBundleVersion"])
if int(old["CFBundleVersion"]) >= build or int(item.findtext(ns + "version")) != build:
    raise SystemExit("Candidate build must advance the installed channel")
enclosure = item.find("enclosure")
if int(enclosure.attrib["length"]) != Path(dmg).stat().st_size:
    raise SystemExit("Candidate feed length mismatch")
subprocess.run(["scripts/ci-verify-eddsa.sh", dmg, enclosure.attrib[ns + "edSignature"], old["SUPublicEDKey"]], check=True)
print(f"Signed candidate {build} matches the installed trust key and channel of build {old['CFBundleVersion']}")
PY
