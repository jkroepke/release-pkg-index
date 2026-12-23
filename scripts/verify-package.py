"""Prints the name of a .deb or .rpm package and, with a keyring, checks its signature.

    verify-package.py <package> [<keyring>]

<keyring> is a binary OpenPGP keyring (gpg --export). The package passes only when a key
of the keyring made its signature; a signature by any other key, a revoked one, or none,
does not count:

* .deb: a detached signature in the ar member _gpgorigin (or _gpgmaint, _gpgarchive), as
  nfpm and debsigs write it, over debian-binary, control.tar.* and data.tar.* in this
  order. apt never checks it.
* .rpm: a header signature (RSAHEADER, DSAHEADER, or OPENPGP of rpm 6) over the header,
  whose PAYLOADDIGEST must then match the payload, or a header and payload signature
  (SIGPGP, SIGGPG) over both.

gpgv checks the signatures, with an empty home directory, so only the keys of <keyring>
count.

The name of a .deb is the one that both dpkg and apt-ftparchive, which writes the index,
read from it.

Exits 0 when the package passes, 1 when it does not or is no valid package, with the
reason on stderr, and 2 when the check itself can't run. The name is printed first, so it
is there also when the signature fails.
"""

import base64
import contextlib
import hashlib
import re
import shutil
import struct
import subprocess
import sys
import tempfile


class Refused(Exception):
    """The package does not pass; the message says why."""


# --- .deb ----------------------------------------------------------------------------

DEB_SIGNATURES = ("_gpgorigin", "_gpgmaint", "_gpgarchive")


def ar_members(data):
    """The members of an ar archive as (name, body) pairs."""
    if data[:8] != b"!<arch>\n":
        raise Refused("not a .deb package")
    members, pos = [], 8
    while pos < len(data):
        header = data[pos:pos + 60]
        if len(header) < 60 or header[58:60] != b"`\n":
            raise Refused("broken ar archive")
        name = header[:16].decode("ascii", "replace").rstrip().rstrip("/")
        try:
            size = int(header[48:58].decode("ascii"))
        except ValueError:
            raise Refused("broken ar archive") from None
        start = pos + 60
        if size < 0 or start + size > len(data):
            raise Refused("broken ar archive")
        members.append((name, data[start:start + size]))
        # Members start at even offsets.
        pos = start + size + size % 2
    return members


def tool(*args):
    """The output of a tool that reads the package, which refuses it by failing."""
    if shutil.which(args[0]) is None:
        print(f"{args[0]} is missing", file=sys.stderr)
        sys.exit(2)
    result = subprocess.run(args, capture_output=True, text=True, errors="replace", check=False)
    if result.returncode != 0:
        raise Refused(f"{args[0]} can't read it: {result.stderr.strip()}")
    return result.stdout


def deb_name(path):
    """The package name, as dpkg installs the package and as the APT index lists it. Each
    has its own way to read control.tar, and a parser here would be a third one: a package
    that gives them different names is refused."""
    installed = tool("dpkg-deb", "--field", path, "Package").strip()
    # apt-ftparchive takes a directory.
    with tempfile.TemporaryDirectory() as tmp:
        shutil.copy(path, f"{tmp}/package.deb")
        hashes = [arg for name in ("MD5", "SHA1", "SHA256", "SHA512")
                  for arg in ("-o", f"APT::FTPArchive::{name}=no")]
        stanzas = tool("apt-ftparchive", *hashes, "packages", tmp)
    indexed = re.findall(r"^Package:[ \t]*(.*?)[ \t]*$", stanzas, re.MULTILINE | re.IGNORECASE)
    if indexed != [installed]:
        raise Refused(f"dpkg reads the package name {installed!r}, "
                      f"the APT index {', '.join(map(repr, indexed)) or 'none'}")
    return installed


def deb(path, data):
    """The package name, the signatures, and None: they cover the whole package."""
    members = ar_members(data)
    names = [name for name, _ in members]
    if len(set(names)) != len(names):
        raise Refused("ar members with the same name")
    if (len(members) < 3 or names[0] != "debian-binary" or not names[1].startswith("control.tar")
            or not names[2].startswith("data.tar")):
        raise Refused("not a .deb package: debian-binary, control.tar and data.tar don't lead")
    # dpkg stops at data.tar, but apt finds a second control.tar behind it, which no
    # signature covers. dpkg skips names with an underscore, such as the signatures.
    extra = [name for name in names[3:] if not name.startswith("_")]
    if extra:
        raise Refused(f"unexpected ar member {extra[0]!r} after data.tar")
    signed = b"".join(body for _, body in members[:3])
    signatures = [(body, signed, True) for name, body in members[3:] if name in DEB_SIGNATURES]
    return deb_name(path), signatures, None


# --- .rpm ----------------------------------------------------------------------------

TAG_NAME = 1000
TAG_PAYLOADDIGEST = 5092
TAG_PAYLOADDIGESTALGO = 5093
HEADER_SIGNATURES = (267, 268, 278)  # DSAHEADER, RSAHEADER, OPENPGP (rpm 6)
HEADER_PAYLOAD_SIGNATURES = (1002, 1005)  # SIGPGP, SIGGPG
# OpenPGP hash algorithm IDs of PAYLOADDIGESTALGO.
DIGESTS = {2: "sha1", 8: "sha256", 9: "sha384", 10: "sha512", 11: "sha224"}
TYPE_INT32, TYPE_STRING, TYPE_BIN, TYPE_STRING_ARRAY = 4, 6, 7, 8


def rpm_header(data, pos):
    """The header at <pos>: its end and {tag: value}, a value as bytes, [str] or [int]."""
    intro = data[pos:pos + 16]
    if len(intro) < 16 or intro[:4] != b"\x8e\xad\xe8\x01":
        raise Refused("broken RPM header")
    count, size = struct.unpack(">II", intro[8:16])
    index = pos + 16
    store = index + 16 * count
    end = store + size
    if end > len(data):
        raise Refused("broken RPM header")
    tags, seen = {}, set()
    for i in range(count):
        tag, kind, offset, n = struct.unpack(">IIII", data[index + 16 * i:index + 16 * i + 16])
        # rpm could take the other one.
        if tag in seen:
            raise Refused(f"RPM header tag {tag} appears twice")
        seen.add(tag)
        start = store + offset
        if offset >= size:
            continue
        if kind == TYPE_BIN:
            tags[tag] = data[start:min(start + n, end)]
        elif kind in (TYPE_STRING, TYPE_STRING_ARRAY):
            strings = data[start:end].split(b"\0")[:1 if kind == TYPE_STRING else n]
            tags[tag] = [s.decode("utf-8", "replace") for s in strings]
        elif kind == TYPE_INT32:
            tags[tag] = list(struct.unpack(f">{n}I", data[start:start + 4 * n]))
    return end, tags


def rpm(data):
    """The package name, the signatures, and the check of the payload that a header
    signature needs."""
    if data[:4] != b"\xed\xab\xee\xdb":
        raise Refused("not an RPM package")
    try:
        sig_end, sig_tags = rpm_header(data, 96)
        # The signature header is padded to a multiple of 8 bytes.
        start = sig_end + (8 - sig_end % 8) % 8
        end, tags = rpm_header(data, start)
    except struct.error:
        raise Refused("broken RPM header") from None
    name = tags.get(TAG_NAME)
    if not name:
        raise Refused("no package name")
    header = data[start:end]
    signatures = []
    for tag in HEADER_SIGNATURES:
        value = sig_tags.get(tag)
        if isinstance(value, bytes):
            signatures.append((value, header, False))
        elif isinstance(value, list):
            # rpm 6 keeps the OpenPGP signatures base64-encoded.
            for text in value:
                with contextlib.suppress(ValueError):
                    signatures.append((base64.b64decode(text, validate=True), header, False))
    for tag in HEADER_PAYLOAD_SIGNATURES:
        value = sig_tags.get(tag)
        if isinstance(value, bytes):
            signatures.append((value, data[start:], True))

    def payload_ok():
        """Whether the payload matches PAYLOADDIGEST of the header."""
        digest = tags.get(TAG_PAYLOADDIGEST)
        algo = DIGESTS.get((tags.get(TAG_PAYLOADDIGESTALGO) or [8])[0])
        if not digest or not algo:
            return False
        return hashlib.new(algo, data[end:]).hexdigest() == digest[0].lower()

    return name[0], signatures, payload_ok


# --- signatures ----------------------------------------------------------------------


def verified(signature, signed, keyring, home):
    """Whether a key of the keyring made the detached signature over signed."""
    with tempfile.NamedTemporaryFile(dir=home, suffix=".sig") as f:
        f.write(signature)
        f.flush()
        result = subprocess.run(
            ["gpgv", "--homedir", home, "--status-fd", "1", "--keyring", keyring, f.name, "-"],
            input=signed, capture_output=True, check=False)
    # gpgv accepts a revoked key. An expired one stays good for the packages it signed.
    return (result.returncode == 0 and b"[GNUPG:] VALIDSIG " in result.stdout
            and b"[GNUPG:] REVKEYSIG " not in result.stdout)


def main():
    if len(sys.argv) not in (2, 3):
        print(__doc__.split("\n\n")[1], file=sys.stderr)
        sys.exit(2)
    path = sys.argv[1]
    keyring = sys.argv[2] if len(sys.argv) == 3 else None
    if keyring is not None and shutil.which("gpgv") is None:
        print("gpgv is missing", file=sys.stderr)
        sys.exit(2)
    with open(path, "rb") as f:
        data = f.read()
    try:
        if path.endswith(".deb"):
            name, signatures, payload_ok = deb(path, data)
        elif path.endswith(".rpm"):
            name, signatures, payload_ok = rpm(data)
        else:
            print(f"{path}: neither .deb nor .rpm", file=sys.stderr)
            sys.exit(2)
        # build.sh reads one line.
        if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9+._~^-]*", name):
            raise Refused(f"{name!r} is not a package name")
        print(name, flush=True)
        if keyring is None:
            return
        if not signatures:
            raise Refused("not signed")
        reason = "not signed by a key of the key file"
        with tempfile.TemporaryDirectory() as home:
            keyring = shutil.copy(keyring, f"{home}/keyring.gpg")
            for signature, signed, whole in signatures:
                if verified(signature, signed, keyring, home):
                    # A header signature covers the payload through its digest only.
                    if whole or payload_ok():
                        return
                    reason = "signed, but the payload does not match the digest in the header"
        raise Refused(reason)
    except Refused as e:
        print(e, file=sys.stderr)
        sys.exit(1)
    except (ValueError, IndexError, struct.error) as e:
        print(f"broken package: {e}", file=sys.stderr)
        sys.exit(1)


main()
