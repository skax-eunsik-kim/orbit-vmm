#!/bin/bash
# What alpine-pkg.py accepts as an Alpine-signed package. Needs no VM or network.
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
export COPYFILE_DISABLE=1
fail=0
pkg() { python3 -I "$ROOT/scripts/alpine-pkg.py" "$@"; }
accepts() { pkg verify "$2" "$T/keys" linux-virt "${3:-6.18.9-r0}" 2>/dev/null || { echo "FAIL rejects $1"; fail=1; }; }
rejects() { ! pkg verify "$2" "$T/keys" linux-virt "${3:-6.18.9-r0}" 2>/dev/null || { echo "FAIL accepts $1"; fail=1; }; }

mkdir "$T/keys"
for k in trusted other; do openssl genrsa -out "$T/$k.pem" 2048 2>/dev/null; done
openssl rsa -in "$T/trusted.pem" -pubout -out "$T/keys/trusted.rsa.pub" 2>/dev/null
segment() { (cd "$T/s" && tar cf - "$@" | gzip -n); }
build() { # build <key> <file>: a package signed with that key, claiming to be the trusted one
  rm -rf "$T/s"; mkdir -p "$T/s/boot"
  echo kernel > "$T/s/boot/vmlinuz-virt"
  segment boot > "$T/data"
  printf 'pkgname = linux-virt\npkgver = 6.18.9-r0\ndatahash = %s\n' "$(shasum -a 256 "$T/data" | cut -d' ' -f1)" > "$T/s/.PKGINFO"
  segment .PKGINFO > "$T/control"
  openssl dgst -sha1 -sign "$T/$1.pem" -out "$T/s/.SIGN.RSA.trusted.rsa.pub" "$T/control"
  segment .SIGN.RSA.trusted.rsa.pub > "$T/sig"
  cat "$T/sig" "$T/control" "$T/data" > "$2"
}
build other "$T/forged.apk"
build trusted "$T/good.apk"
accepts "a package signed by a trusted key" "$T/good.apk"
rejects "another key's signature" "$T/forged.apk"
rejects "an older version under the new name" "$T/good.apk" 6.18.10-r0
cat "$T/control" "$T/data" > "$T/unsigned.apk"
rejects "an unsigned package" "$T/unsigned.apk"
echo evil > "$T/s/boot/vmlinuz-virt"; segment boot > "$T/evil"
cat "$T/sig" "$T/control" "$T/evil" > "$T/swapped.apk"
rejects "files the signature doesn't cover" "$T/swapped.apk"

printf 'P:linux-virt\nV:6.18.9-r0\n\nP:linux-virt\nV:6.18.10-r1\n\nP:linux-virt\nV:7.0.1-r0\n\nP:linux-virt-dev\nV:6.18.11-r0\n\nP:linux-virt\nV:6.18.99-r0/../x\n' > "$T/s/APKINDEX"
segment APKINDEX > "$T/APKINDEX.tar.gz"
got=$(pkg newest "$T/APKINDEX.tar.gz" linux-virt 6.18.)
[ "$got" = 6.18.10-r1 ] || { echo "FAIL newest: got '$got'"; fail=1; }

[ $fail = 0 ] && echo "alpine-pkg tests: ok"
exit $fail
