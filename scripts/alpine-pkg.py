#!/usr/bin/env python3
"""Finds and verifies an Alpine package, for when a pinned one is gone.

  alpine-pkg.py newest <APKINDEX.tar.gz> <name> <version prefix>
      print the newest version of <name> starting with <version prefix>
  alpine-pkg.py verify <file.apk> <keys dir> <name> <version>
      exit 0 if one of the keys signed the package and it is <name> <version>

The index is only used to learn a version; the package itself carries the
signature. An .apk is three gzip streams: a signature over the second one
(control, .PKGINFO), whose datahash is the sha256 of the third (the files).
"""
import hashlib
import io
import os
import re
import subprocess
import sys
import tarfile
import tempfile
import zlib


def streams(data):
    """The raw bytes and the content of each concatenated gzip stream."""
    out = []
    while data:
        z = zlib.decompressobj(31)
        content = z.decompress(data)
        if not z.eof:
            sys.exit("truncated package")
        out.append((data[:len(data) - len(z.unused_data)], content))
        data = z.unused_data
    return out


def files(content):
    with tarfile.open(fileobj=io.BytesIO(content), mode="r:") as t:
        return {m.name: t.extractfile(m).read() for m in t if m.isfile()}


def order(version):
    return [int(n) for n in re.findall(r"\d+", version)]


def newest(index, name, prefix):
    with tarfile.open(index) as t:
        text = t.extractfile("APKINDEX").read().decode()
    found = []
    for entry in text.split("\n\n"):
        fields = dict(l.split(":", 1) for l in entry.splitlines() if ":" in l)
        version = fields.get("V", "")
        # The version ends up in a URL and a file name.
        if fields.get("P") == name and version.startswith(prefix) and re.fullmatch(r"[0-9.]+-r[0-9]+", version):
            found.append(version)
    if not found:
        sys.exit(f"no {name} {prefix}* in the index")
    print(max(found, key=order))


def verify(apk, keys, name, version):
    with open(apk, "rb") as f:
        parts = streams(f.read())
    if len(parts) != 3:
        sys.exit("not a signed package")
    (_, signature), (control_raw, control), (data_raw, _) = parts
    for member, sig in files(signature).items():
        m = re.fullmatch(r"\.SIGN\.(RSA|RSA256)\.([A-Za-z0-9@._-]+\.rsa\.pub)", member)
        key = m and os.path.join(keys, m[2])
        if key and os.path.isfile(key) and signed(control_raw, sig, key, "sha256" if m[1] == "RSA256" else "sha1"):
            break
    else:
        sys.exit("no valid signature by a trusted Alpine key")
    info = dict(l.split(" = ", 1) for l in files(control)[".PKGINFO"].decode().splitlines() if " = " in l)
    if info.get("datahash") != hashlib.sha256(data_raw).hexdigest():
        sys.exit("the files don't match the signed hash")
    if (info.get("pkgname"), info.get("pkgver")) != (name, version):
        sys.exit(f"signed, but it is {info.get('pkgname')} {info.get('pkgver')}, not {name} {version}")


def signed(data, sig, key, digest):
    with tempfile.NamedTemporaryFile() as f:
        f.write(sig)
        f.flush()
        return subprocess.run(["openssl", "dgst", f"-{digest}", "-verify", key, "-signature", f.name],
                              input=data, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode == 0


if __name__ == "__main__":
    if len(sys.argv) == 5 and sys.argv[1] == "newest":
        newest(*sys.argv[2:])
    elif len(sys.argv) == 6 and sys.argv[1] == "verify":
        verify(*sys.argv[2:])
    else:
        sys.exit(__doc__)
