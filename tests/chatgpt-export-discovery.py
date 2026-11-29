#!/usr/bin/env python3
"""Replay the Drive discovery probe against fabricated provider responses."""

import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
from zipfile import ZipFile

PROBE = Path(__file__).resolve().with_name("live-find-chatgpt-export.sh")
FAKE_CURL = """\
from pathlib import Path
import json
import os
import re
import sys

root = Path(os.environ["DRIVE_DISCOVERY_FIXTURE"])
args = sys.argv[1:]
output = Path(args[args.index("--output") + 1])
url = args[-1]
if url == "https://www.googleapis.com/drive/v3/files":
    output.write_text((root / "listing.json").read_text())
    print("200", end="")
    raise SystemExit(0)
match = re.fullmatch(r"https://www.googleapis.com/drive/v3/files/([a-z]+)\\?alt=media&supportsAllDrives=true", url)
assert match, url
identity = match[1]
content = (root / (identity + ".zip")).read_bytes()
range_header = args[args.index("--header") + 1]
start, stop = map(int, re.fullmatch(r"Range: bytes=(\\d+)-(\\d+)", range_header).groups())
headers = Path(args[args.index("--dump-header") + 1])
output.write_bytes(content[start:stop + 1])
headers.write_bytes(f"Content-Range: bytes {start}-{stop}/{len(content)}\\r\\n".encode())
print("403" if identity == "denied" else "206", end="")
"""


def write_archive(path, entries):
    with ZipFile(path, "w") as archive:
        for name, content in entries:
            archive.writestr(name, json.dumps(content))


def run_probe(root, files, expected, *, incomplete=False):
    rows = [{
        "id": identity,
        "size": str((root / (identity + ".zip")).stat().st_size),
        "capabilities": {"canDownload": True},
    } for identity in files]
    (root / "listing.json").write_text(json.dumps({"files": rows, "incompleteSearch": incomplete}))
    env = {
        **os.environ,
        "PATH": str(root / "bin") + ":" + os.environ["PATH"],
        "DRIVE_DISCOVERY_FIXTURE": str(root),
        "DRIVE_CURL_CONFIG": str(root / "unused"),
        "RUNNER_TEMP": str(root),
    }
    result = subprocess.run(["bash", PROBE], cwd=root, env=env, text=True, capture_output=True)
    if result.returncode != expected:
        raise AssertionError((expected, result.returncode, result.stdout, result.stderr))
    for hidden in ("opaquea", "opaqueb", "conversations-000.json", "PRIVATE-TEXT"):
        assert hidden not in result.stdout + result.stderr
    assert not list(root.glob("chatgpt-export-discovery.*"))
    return result.stdout


def main():
    with tempfile.TemporaryDirectory(prefix="drive-discovery-fixture-") as tmp:
        root = Path(tmp)
        fake = root / "bin/curl"
        fake.parent.mkdir()
        fake.write_text("#!" + sys.executable + "\n" + FAKE_CURL)
        fake.chmod(0o700)
        write_archive(root / "opaquea.zip", [
            ("nested/conversations-000.json", {"conversations": [{"title": "PRIVATE-TEXT"}]}),
            ("nested/CONVERSATIONS_001.JSON", []),
        ])
        write_archive(root / "opaqueb.zip", [("conversations.json", [{"title": "PRIVATE-TEXT"}])])
        write_archive(root / "takeout.zip", [
            ("Takeout/chat.html", "<title>Takeout</title>"),
            ("Takeout/conversations-copy.json", []),
        ])
        (root / "denied.zip").write_bytes((root / "opaquea.zip").read_bytes())
        (root / "broken.zip").write_bytes(b"PK\x03\x04broken central directory")
        witness = run_probe(root, ["takeout", "opaquea"], 0)
        assert "conversation_member_count=2" in witness
        assert "sample_member_conversation_count=1" in witness
        assert "conversation_member_count=1" in run_probe(root, ["opaqueb"], 0)
        run_probe(root, ["opaquea", "opaqueb"], 5)
        run_probe(root, ["takeout"], 4)
        run_probe(root, [], 4)
        run_probe(root, [], 6, incomplete=True)
        assert "drive_file_prefix_unavailable=1" in run_probe(root, ["denied"], 6)
        assert "drive_zip_inventory_unavailable=1" in run_probe(root, ["broken"], 6)
        print("PASS: numbered and classic members, ambiguity, empty inventory, unavailable ranges, and private output.")


if __name__ == "__main__":
    main()
