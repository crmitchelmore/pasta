import importlib.util
import io
from pathlib import Path
import threading
import unittest
from urllib.error import HTTPError
from urllib.request import Request, urlopen
from xml.etree import ElementTree as ET


spec = importlib.util.spec_from_file_location("private_alpha_rehearsal",
        Path(__file__).resolve().parents[1] / "private_alpha_rehearsal.py")
fixture = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fixture)


class PrivateAlphaTests(unittest.TestCase):
    item = ("202612080001", "1.9.0", "synthetic-signature", "14.0")
    candidate = {"CFBundleVersion": item[0], "CFBundleShortVersionString": item[1]}

    def test_checks_candidate_metadata(self):
        xml = fixture.private_xml(self.item, 5, "https://example.invalid/private")
        self.assertEqual(fixture.checked_item(io.BytesIO(xml), self.candidate, 5), self.item)
        restricted = ET.fromstring(xml)
        ET.SubElement(restricted.find("./channel/item"), fixture.SPARKLE + "channel").text = "other"
        with self.assertRaises(ValueError):
            fixture.checked_item(io.BytesIO(ET.tostring(restricted)), self.candidate, 5)
        for build, size in [(self.item[0], 4), ("202612080002", 5)]:
            with self.subTest(build=build, size=size), self.assertRaises(ValueError):
                candidate = dict(self.candidate, CFBundleVersion=build)
                fixture.checked_item(io.BytesIO(xml), candidate, size)
        old = fixture.private_xml((fixture.BASELINE_BUILD, *self.item[1:]), 5, "unused")
        with self.assertRaises(ValueError):
            fixture.checked_item(io.BytesIO(old), dict(self.candidate, CFBundleVersion=fixture.BASELINE_BUILD), 5)

    def test_guest_fixture_serves_only_two_private_resources(self):
        data = b"synthetic disk image"
        server, url = fixture.loopback_server(self.item, data)
        self.assertEqual(server.server_address[0], "127.0.0.1")
        thread = threading.Thread(target=server.serve_forever)
        thread.start()
        try:
            with urlopen(url, timeout=4) as response:
                doc = ET.fromstring(response.read())
            enclosure = doc.find("./channel/item/enclosure")
            self.assertEqual(enclosure.get(fixture.SPARKLE + "edSignature"), self.item[2])
            candidate_url = enclosure.get("url")
            self.assertEqual(candidate_url, url.rsplit("/", 1)[0] + "/candidate.dmg")
            with urlopen(candidate_url, timeout=4) as response:
                self.assertEqual(response.read(), data)
            with urlopen(Request(url, method="HEAD"), timeout=4) as response:
                self.assertEqual(response.read(), b"")
            origin = "http://127.0.0.1:" + str(server.server_port)
            for request, status in [(Request(origin + "/"), 404), (Request(origin + "/candidate.dmg"), 404),
                                    (Request(url, headers={"Host": "example.invalid"}), 404),
                                    (Request(url, data=b"synthetic", method="PUT"), 501)]:
                with self.subTest(status=status), self.assertRaises(HTTPError) as error:
                    urlopen(request, timeout=4)
                self.assertEqual(error.exception.code, status)
        finally:
            server.shutdown()
            thread.join()
            server.server_close()


if __name__ == "__main__":
    unittest.main()
