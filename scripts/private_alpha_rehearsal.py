"""Run the Pasta Alpha Sparkle rehearsal in a disposable Apple silicon macOS guest."""
import argparse
from contextlib import contextmanager
import hashlib
from http.server import BaseHTTPRequestHandler, HTTPServer
import os
from pathlib import Path
import plistlib
import secrets
import shutil
import subprocess
import sys
import tempfile
from xml.etree import ElementTree as ET


BASELINE_SHA256 = "1a28bdc811a54e2bce50948009447479057cae4202a8bee989b56df80c4bcb63"
BASELINE_BUILD = "202612012027"
BUNDLE = "com.pasta.clipboard.alpha"
LEGACY = "https://pasta-app.com/alpha/appcast.xml"
CANONICAL = "https://pasta.thinkplay.chatgpt.site/alpha/appcast.xml"
SPARKLE = "{http://www.andymatuschak.org/xml-namespaces/sparkle}"
ET.register_namespace("sparkle", SPARKLE[1:-1])


def require(condition, reason):
    if not condition:
        raise ValueError(reason)


def guest_only():
    require(sys.platform == "darwin" and os.geteuid() != 0 and not os.environ.get("CI")
            and sys.stdin.isatty() and sys.stdout.isatty(),
            "Use an interactive, non-root account in a disposable macOS guest.")
    model = subprocess.check_output(["/usr/sbin/sysctl", "-n", "hw.model"], text=True).strip()
    require(model.startswith("VirtualMac"), "This procedure requires an Apple silicon VirtualMac guest.")
    require(input("Confirm a fresh guest with synthetic clipboard only; type SYNTHETIC: ") == "SYNTHETIC",
            "Guest setup was not confirmed.")


@contextmanager
def mounted(dmg, mount):
    mount.mkdir()
    subprocess.run(["/usr/bin/hdiutil", "attach", "-readonly", "-nobrowse", "-noautoopen",
                    "-mountpoint", str(mount), str(dmg)], check=True)
    try:
        yield mount / "Pasta Alpha.app"
    finally:
        subprocess.run(["/usr/bin/hdiutil", "detach", str(mount)], check=True)


def signed_bundle(app):
    require(app.is_dir() and not app.is_symlink(), "Expected the actual Pasta Alpha.app bundle.")
    subprocess.run(["/usr/bin/codesign", "--verify", "--deep", "--strict", str(app)], check=True)
    output = subprocess.run(["/usr/bin/codesign", "-d", "--verbose=4", str(app)],
                            check=True, capture_output=True, text=True).stderr
    fields = dict(line.split("=", 1) for line in output.splitlines() if "=" in line)
    require(fields.get("TeamIdentifier") not in (None, "", "not set") and fields.get("CDHash"),
            "Missing Team ID or CodeDirectory hash.")
    with (app / "Contents/Info.plist").open("rb") as handle:
        info = plistlib.load(handle)
    require(info.get("CFBundleIdentifier") == BUNDLE, "Expected the Alpha bundle ID.")
    return info, fields["TeamIdentifier"], fields["CDHash"]


def checked_item(feed, candidate, size):
    items = ET.parse(feed).findall("./channel/item")
    require(len(items) > 0, "The appcast contains no candidate.")
    item = items[0]
    enclosures = item.findall("enclosure")
    require(len(enclosures) == 1, "Expected a single full-update enclosure.")
    enclosure = enclosures[0]
    known = {"title", "description", "pubDate", "enclosure", SPARKLE + "version",
             SPARKLE + "shortVersionString", SPARKLE + "minimumSystemVersion"}
    require(all(child.tag in known for child in item), "Unsupported candidate selection rules in appcast.")
    require(set(enclosure.attrib) <= {"url", "length", "type", SPARKLE + "edSignature"},
            "Unsupported candidate enclosure attributes.")
    version = item.findtext(SPARKLE + "version")
    short = item.findtext(SPARKLE + "shortVersionString")
    require(version == candidate["CFBundleVersion"] and int(version) > int(BASELINE_BUILD),
            "The candidate build must match the feed and advance Alpha 54.")
    require(short == candidate["CFBundleShortVersionString"], "The candidate version differs from the feed.")
    require(int(enclosure.get("length", "-1")) == size, "The candidate DMG length differs from the feed.")
    signature = enclosure.get(SPARKLE + "edSignature")
    require(signature, "The feed has no Sparkle enclosure signature.")
    return version, short, signature, item.findtext(SPARKLE + "minimumSystemVersion")


def private_xml(item, length, url):
    build, version, signature, minimum_system = item
    rss = ET.Element("rss", version="2.0")
    channel = ET.SubElement(rss, "channel")
    ET.SubElement(channel, "title").text = "Private Pasta Alpha rehearsal"
    entry = ET.SubElement(channel, "item")
    ET.SubElement(entry, "title").text = "Pasta Alpha " + version
    ET.SubElement(entry, SPARKLE + "version").text = build
    ET.SubElement(entry, SPARKLE + "shortVersionString").text = version
    if minimum_system:
        ET.SubElement(entry, SPARKLE + "minimumSystemVersion").text = minimum_system
    ET.SubElement(entry, "enclosure", {"url": url, "length": str(length), "type": "application/octet-stream",
                                      SPARKLE + "edSignature": signature})
    return ET.tostring(rss, encoding="utf-8", xml_declaration=True)


def loopback_server(item, dmg):
    # Only two in-memory GET/HEAD resources. No filesystem traversal, directory listing or upload handler.
    token = secrets.token_urlsafe(32)
    feed_path = "/" + token + "/appcast.xml"
    dmg_path = "/" + token + "/candidate.dmg"
    resources = {}

    class Handler(BaseHTTPRequestHandler):
        def log_message(self, *_):
            pass  # Keep the private fixture URL out of logs.

        def do_HEAD(self):
            self.serve(False)

        def do_GET(self):
            self.serve(True)

        def serve(self, body):
            resource = resources.get(self.path) if self.headers.get("Host") == authority else None
            if resource is None:
                self.send_error(404)
                return
            content_type, data = resource
            self.send_response(200)
            self.send_header("Content-Type", content_type)
            self.send_header("Content-Length", str(len(data)))
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            if body:
                self.wfile.write(data)
                print("Local fixture served " + ("Alpha feed" if self.path == feed_path else "verified DMG"), flush=True)

    server = HTTPServer(("127.0.0.1", 0), Handler)
    authority = "127.0.0.1:" + str(server.server_port)
    origin = "http://" + authority
    resources[feed_path] = ("application/rss+xml", private_xml(item, len(dmg), origin + dmg_path))
    resources[dmg_path] = ("application/octet-stream", dmg)
    return server, origin + feed_path


def run(args):
    guest_only()
    installed = Path.home() / "Applications/Pasta Alpha.app"
    verifier = Path(__file__).resolve().with_name("ci-verify-eddsa.sh")
    with tempfile.TemporaryDirectory(prefix="pasta-private-alpha-") as temp:
        work = Path(temp)
        old_dmg, new_dmg = work / "alpha-54.dmg", work / "candidate.dmg"
        shutil.copyfile(args.baseline, old_dmg)
        shutil.copyfile(args.candidate, new_dmg)
        require(hashlib.sha256(old_dmg.read_bytes()).hexdigest() == BASELINE_SHA256,
                "Baseline is not the published Alpha 54 DMG.")
        image_digest = hashlib.sha256(new_dmg.read_bytes()).hexdigest()
        require(image_digest == args.candidate_sha256.lower(), "Candidate differs from the signing receipt.")
        with mounted(old_dmg, work / "old") as old_app, mounted(new_dmg, work / "new") as new_app:
            old, old_team, old_hash = signed_bundle(old_app)
            new, new_team, new_hash = signed_bundle(new_app)
            require(old["CFBundleVersion"] == BASELINE_BUILD and old["SUFeedURL"] == LEGACY,
                    "Unexpected Alpha 54 baseline.")
            require(old_team == new_team and old.get("SUPublicEDKey") and old["SUPublicEDKey"] == new.get("SUPublicEDKey"),
                    "Candidate signing identity or Sparkle key changed.")
            require(new.get("SUFeedURL") == CANONICAL, "Candidate does not embed the canonical Alpha feed.")
            require(not old.get("SURequireSignedFeed"), "This baseline requires a separately signed private feed.")
            subprocess.run(["/usr/bin/xcrun", "stapler", "validate", str(new_dmg)], check=True)
            subprocess.run(["/usr/sbin/spctl", "--assess", "--type", "execute", str(new_app)], check=True)
            image = new_dmg.read_bytes()
            item = checked_item(args.appcast, new, len(image))
            subprocess.run(["bash", str(verifier), str(new_dmg), item[2], old["SUPublicEDKey"]], check=True)
            _, installed_team, installed_hash = signed_bundle(installed)
            expected_hash = old_hash if args.phase == "serve" else new_hash
            require((installed_team, installed_hash) == (old_team, expected_hash),
                    "The installed Alpha does not match the expected signed bundle.")
        if args.phase == "verify-installed":
            print("Installed Alpha matches signed private build " + item[0] + ".")
            print("Complete the in-app history and network checks in Docs/private-alpha-rehearsal.md.")
            return
        server, url = loopback_server(item, image)
        with server:
            print("Private guest feed (do not share): " + url, flush=True)
            print("Press Ctrl-C after Sparkle installs the candidate.", flush=True)
            try:
                server.serve_forever()
            except KeyboardInterrupt:
                pass


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--candidate-sha256", required=True, help="Digest from the private signing receipt")
    parser.add_argument("phase", choices=("serve", "verify-installed"))
    parser.add_argument("baseline", type=Path)
    parser.add_argument("candidate", type=Path)
    parser.add_argument("appcast", type=Path)
    try:
        run(parser.parse_args())
    except (OSError, ValueError, KeyError, ET.ParseError, subprocess.CalledProcessError) as error:
        sys.exit(str(error))
