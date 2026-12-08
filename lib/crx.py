"""Chrome extension packages (CRX3), for publish-crx.sh and the apps' release scripts.

    crx.py pack KEY.pem SRC_DIR OUT.crx   pack SRC_DIR signed with KEY; prints the extension id
    crx.py id KEY.pem                     the id KEY gives an extension
    crx.py inspect FILE.crx               check every signature; prints id, version, update_url
                                          and name as JSON

The format is Chrome's components/crx_file/crx3.proto: "Cr24", version 3, the length of a
CrxFileHeader protobuf, that header, then the zip. Each proof signs "CRX3 SignedData\\0",
the length of signed_header_data, that data and the zip. The extension id is the first 16
bytes of the SHA-256 of the signing key's public half, written with the letters a to p.

Signing and checking go through the openssl command, so only the standard library is
imported. A package from `google-chrome --pack-extension` reads the same.
"""

import hashlib
import io
import json
import os
import struct
import subprocess
import sys
import tempfile
import zipfile

MAGIC = b"Cr24"
SIGNED_DATA_PREFIX = b"CRX3 SignedData\x00"
# CrxFileHeader's fields.
RSA_PROOF, ECDSA_PROOF, SIGNED_HEADER_DATA = 2, 3, 10000


class CrxError(Exception):
    pass


def _varint(n):
    out = bytearray()
    while True:
        byte = n & 0x7F
        n >>= 7
        out.append(byte | (0x80 if n else 0))
        if not n:
            return bytes(out)


def _field(number, payload):
    return _varint(number << 3 | 2) + _varint(len(payload)) + payload


def _read_varint(data, pos):
    n = shift = 0
    while True:
        if pos >= len(data):
            raise CrxError("the header ends inside a number")
        byte = data[pos]
        pos += 1
        n |= (byte & 0x7F) << shift
        shift += 7
        if not byte & 0x80:
            return n, pos


def _fields(data):
    """The length-delimited fields of a protobuf message; others are skipped."""
    pos = 0
    while pos < len(data):
        key, pos = _read_varint(data, pos)
        wire = key & 7
        if wire == 2:
            size, pos = _read_varint(data, pos)
            if pos + size > len(data):
                raise CrxError("a header field runs past the header")
            yield key >> 3, data[pos:pos + size]
            pos += size
        elif wire == 0:
            _, pos = _read_varint(data, pos)
        else:
            raise CrxError(f"the header has a field of wire type {wire}")


def _openssl(*args):
    return subprocess.run(["openssl", *args], stdin=subprocess.DEVNULL, capture_output=True)


# An empty passphrase: a key with one fails rather than asking on the terminal.
NO_PASSPHRASE = ("-passin", "pass:")


def _rsa_key(key):
    """The key's public half, refused unless it is RSA: Chrome takes the key the id comes
    from only in the RSA proof."""
    done = _openssl("rsa", "-in", key, "-noout", *NO_PASSPHRASE)
    if done.returncode != 0:
        raise CrxError(f"{key} is not an RSA key openssl can read without a passphrase: "
                       f"{done.stderr.decode().strip()}")
    return public_der(key)


def public_der(key):
    done = _openssl("pkey", "-in", key, "-pubout", "-outform", "DER", *NO_PASSPHRASE)
    if done.returncode != 0:
        raise CrxError(f"openssl cannot read the key {key}: {done.stderr.decode().strip()}")
    return done.stdout


def extension_id(crx_id):
    return "".join("abcdefghijklmnop"[int(c, 16)] for c in crx_id.hex())


def _packed(name):
    """Whether Chrome's packer takes a file or folder of this name (ExtensionCreatorFilter):
    not hidden ones such as .git or .env, nor macOS, Windows and editor leftovers. Unlike
    Chrome's, no .pem either, so a key left in the folder is never published."""
    return not (name.startswith((".", "__MACOSX")) or name.endswith(("~", ".pem"))
                or (name.startswith("#") and name.endswith("#"))
                or name in ("Thumbs.db", "desktop.ini"))


def _archive(src):
    """The directory as a zip that depends only on the files: sorted, with fixed times."""
    buf = io.BytesIO()
    top = os.path.realpath(src)

    def inside(path):
        real = os.path.realpath(path)
        return real == top or real.startswith(top + os.sep)

    with zipfile.ZipFile(buf, "w", zipfile.ZIP_DEFLATED) as zf:
        for root, dirs, files in os.walk(src, followlinks=True):
            dirs[:] = sorted(d for d in dirs if _packed(d))
            # A link is packed when it is part of the extension: one leading out would
            # publish what is not, and one to a folder the walk came through would never
            # end.
            parts = os.path.relpath(root, src).split(os.sep)
            came_through = {top} | {os.path.realpath(os.path.join(src, *parts[:i + 1]))
                                    for i in range(len(parts))}
            for name in dirs:
                path = os.path.join(root, name)
                if not inside(path):
                    raise CrxError(f"{path} links outside {src}")
                if os.path.realpath(path) in came_through:
                    raise CrxError(f"{path} links back to a folder above it")
            for name in sorted(filter(_packed, files)):
                path = os.path.join(root, name)
                if not inside(path):
                    raise CrxError(f"{path} links outside {src}")
                info = zipfile.ZipInfo(os.path.relpath(path, src), (1980, 1, 1, 0, 0, 0))
                info.compress_type = zipfile.ZIP_DEFLATED
                info.external_attr = 0o644 << 16
                with open(path, "rb") as f:
                    zf.writestr(info, f.read())
    return buf.getvalue()


def _signed_message(signed_data, zipped):
    return SIGNED_DATA_PREFIX + struct.pack("<I", len(signed_data)) + signed_data + zipped


def pack(key, src, out):
    if not os.path.isfile(os.path.join(src, "manifest.json")):
        raise CrxError(f"no manifest.json in {src}")
    for path, what in ((key, "the key"), (out, "the package")):
        if os.path.realpath(path).startswith(os.path.realpath(src) + os.sep):
            raise CrxError(f"{what} {path} is inside {src}, which is packed as it is")
    der = _rsa_key(key)
    crx_id = hashlib.sha256(der).digest()[:16]
    signed_data = _field(1, crx_id)
    zipped = _archive(src)
    with tempfile.TemporaryDirectory() as tmp:
        message = os.path.join(tmp, "message")
        with open(message, "wb") as f:
            f.write(_signed_message(signed_data, zipped))
        done = _openssl("dgst", "-sha256", "-sign", key, *NO_PASSPHRASE, message)
    if done.returncode != 0:
        raise CrxError(f"openssl cannot sign with {key}: {done.stderr.decode().strip()}")
    header = _field(RSA_PROOF, _field(1, der) + _field(2, done.stdout)) \
        + _field(SIGNED_HEADER_DATA, signed_data)
    with open(out, "wb") as f:
        f.write(MAGIC + struct.pack("<II", 3, len(header)) + header + zipped)
    return extension_id(crx_id)


def inspect(path):
    with open(path, "rb") as f:
        crx = f.read()
    if len(crx) < 12 or crx[:4] != MAGIC:
        raise CrxError(f"{path} is not a CRX")
    version, size = struct.unpack("<II", crx[4:12])
    if version != 3:
        raise CrxError(f"{path} is a CRX{version}; Chrome takes only CRX3")
    if 12 + size > len(crx):
        raise CrxError(f"{path} ends inside its header: is it cut short?")
    header, zipped = crx[12:12 + size], crx[12 + size:]
    proofs, signed_data = [], None
    for number, value in _fields(header):
        if number in (RSA_PROOF, ECDSA_PROOF):
            proof = dict(_fields(value))
            if 1 not in proof or 2 not in proof:
                raise CrxError("a proof lacks its key or its signature")
            proofs.append((number, proof[1], proof[2]))
        elif number == SIGNED_HEADER_DATA:
            signed_data = value
    if signed_data is None:
        raise CrxError("the header has no signed data")
    crx_id = dict(_fields(signed_data)).get(1)
    if crx_id is None or len(crx_id) != 16:
        raise CrxError("the signed data has no extension id")
    if not proofs:
        raise CrxError("the package is not signed")

    # Chrome refuses a package with one bad proof, and takes it only when one proof is
    # made with the key the id comes from.
    with tempfile.TemporaryDirectory() as tmp:
        message = os.path.join(tmp, "message")
        with open(message, "wb") as f:
            f.write(_signed_message(signed_data, zipped))
        for _, der, signature in proofs:
            key, sig = os.path.join(tmp, "key"), os.path.join(tmp, "sig")
            with open(key, "wb") as f:
                f.write(der)
            with open(sig, "wb") as f:
                f.write(signature)
            done = _openssl("dgst", "-sha256", "-keyform", "DER", "-verify", key,
                            "-signature", sig, message)
            if done.returncode != 0:
                raise CrxError("a signature in the package does not match its contents: "
                               f"{done.stderr.decode().strip()}")
    if not any(kind == RSA_PROOF and hashlib.sha256(der).digest()[:16] == crx_id
               for kind, der, _ in proofs):
        raise CrxError("no RSA signature is made with the key the extension id comes from")

    try:
        with zipfile.ZipFile(io.BytesIO(zipped)) as zf:
            manifest = json.loads(zf.read("manifest.json"))
    except (zipfile.BadZipFile, KeyError, ValueError) as err:
        raise CrxError(f"the package has no readable manifest.json: {err}") from err
    if not isinstance(manifest, dict):
        raise CrxError("the package's manifest.json is not a JSON object")
    facts = {
        "id": extension_id(crx_id),
        "version": manifest.get("version", ""),
        "update_url": manifest.get("update_url", ""),
        "name": manifest.get("name", ""),
    }
    # Chrome refuses a manifest whose version is a JSON number.
    if not all(isinstance(value, str) for value in facts.values()):
        raise CrxError("the manifest's version, update_url and name have to be strings")
    return facts


def main(argv):
    try:
        if argv[:1] == ["pack"] and len(argv) == 4:
            print(pack(*argv[1:]))
        elif argv[:1] == ["id"] and len(argv) == 2:
            print(extension_id(hashlib.sha256(_rsa_key(argv[1])).digest()[:16]))
        elif argv[:1] == ["inspect"] and len(argv) == 2:
            print(json.dumps(inspect(argv[1])))
        else:
            print(__doc__.split("\n\n")[1], file=sys.stderr)
            return 2
    except (CrxError, OSError) as err:
        print(f"error: {err}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
