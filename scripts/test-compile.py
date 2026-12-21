"""Run with the native geotool binary. No network or router required."""
from pathlib import Path
import json
import subprocess as sp
import sys
import tempfile

tool = Path(sys.argv[1]).resolve(strict=True)
with tempfile.TemporaryDirectory() as work:
    root = Path(work)
    src = root/"rules.json"

    def build(items, name, ok):
        src.write_text(json.dumps(items))
        result = sp.run([tool, "compile", "-i", src, "-o", root/name], capture_output=True)
        assert (result.returncode == 0) == ok, (name, result.stderr)
        return root/name

    items = [{"id":"test","domains":["example.org","domain:EXAMPLE.org","full:x.test","regexp:^Case","keyword:bar"],
              "ips":["2001:db8::1/64","192.0.2.99/24","::1/128","2001:db8:15:2::2/128","::/64"]}, {"id":"ip_only","ips":["192.0.2.7"]}]
    one = build(items,"first",True)
    two = build(items,"second",True)
    build([], "first", False)
    for path in one.iterdir():
        assert path.read_bytes() == (two/path.name).read_bytes()
    for command,file,expected in [
        ("export","geosite", ["domain:example.org","full:x.test","regexp:^Case","keyword:bar"]),
        ("geoip-export","geoip",["2001:db8::/64","192.0.2.0/24","::1/128","2001:db8:15:2::2/128","::/64"]),
    ]:
        got = sp.check_output([tool,command,"-i",one/(file+"_extra.dat"),"-c","test"]).decode().splitlines()
        assert got == expected, got
    for row in [{"id":"bad"},{"id":"../x","domains":["test"]},{"id":"bad","domains":["a..b"]},
                {"id":"bad","domains":["ext:x:y"]},{"id":"bad","ips":["::1/129"]},
                {"id":"bad","ips":["192.0.2.0/33"]},{"id":"TEST","ips":["192.0.2.0/24"]}]:
        assert not build(items+[row],"invalid",False).exists()
    print("DAT round trip, repeatability, no overwrite and invalid inputs passed")
