"""Puts the server address into a test version for a real iPhone: python iphone.py in.ipa https://address out.ipa
The address stays on this computer and never gets into the repository."""
import plistlib, sys, zipfile
from urllib.parse import urlparse

src, address, out = sys.argv[1:]
u = urlparse(address)
if u.scheme != "https" or not u.hostname or u.path not in ("", "/"):
    sys.exit("The address must look like https://name.example")
done = 0
with zipfile.ZipFile(src) as a, zipfile.ZipFile(out, "w", zipfile.ZIP_DEFLATED) as b:
    for i in a.infolist():
        data = a.read(i)
        if i.filename == "Payload/Ryadom.app/Info.plist":
            p = plistlib.loads(data)
            p["ServerURL"] = address.rstrip("/")
            data = plistlib.dumps(p, fmt=plistlib.FMT_BINARY)
            done += 1
        b.writestr(i, data)  # keeps the permissions of every file
if done != 1:
    sys.exit("Info.plist was not found")
print("ready:", out)
