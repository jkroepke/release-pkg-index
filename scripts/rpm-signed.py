"""Exits 0 if the RPM package has an OpenPGP signature, 1 if not, 2 if it is no RPM package.

    rpm-signed.py <package>

It reads the tags of the signature header itself, so it also knows the OPENPGP tag of
rpm 6, which older rpm versions on the runner can't query: RSA signatures are in
RSAHEADER, EdDSA, ECDSA and DSA ones in DSAHEADER, rpm 6 keeps them all in OPENPGP, and
SIGPGP and SIGGPG hold the header and payload signatures of old rpm versions.
"""

import struct
import sys

SIGNATURE_TAGS = {
    267,  # DSAHEADER
    268,  # RSAHEADER
    278,  # OPENPGP
    1002,  # SIGPGP
    1005,  # SIGGPG
}

with open(sys.argv[1], "rb") as f:
    lead = f.read(96)
    header = f.read(16)
    if lead[:4] != b"\xed\xab\xee\xdb" or header[:3] != b"\x8e\xad\xe8":
        print(f"{sys.argv[1]}: not an RPM package", file=sys.stderr)
        sys.exit(2)
    count = struct.unpack(">I", header[8:12])[0]
    index = f.read(16 * count)
tags = {struct.unpack(">I", index[i:i + 4])[0] for i in range(0, len(index), 16)}
sys.exit(0 if tags & SIGNATURE_TAGS else 1)
