#!/usr/bin/env python3
"""Persistent local-only signing, with a separate Keychain and pinned certificate.

No trust-store changes; this identity is not for public distribution.
Secrets stay outside the repository in a mode-0700 directory.
"""
import hashlib
import os
from pathlib import Path
import secrets
import subprocess
import sys
import tempfile

ROOT = Path.home() / "Library/Application Support/GreytextSigning"
KEYCHAIN = ROOT / "signing.keychain-db"


def run(*args):
    result = subprocess.run(args, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    if result.returncode:
        # Do not include command arguments: security receives credentials there.
        raise SystemExit(result.stderr.decode(errors="replace") or "Signing command failed")
    return result.stdout


def main():
    os.umask(0o077)
    ROOT.mkdir(mode=0o700, parents=True, exist_ok=True)
    password_file = ROOT / "password"
    certificate = ROOT / "certificate.der"
    if not KEYCHAIN.exists():
        if password_file.exists() or certificate.exists():
            raise SystemExit("Incomplete signing setup; inspect GreytextSigning before retrying")
        password = secrets.token_urlsafe(48)
        password_file.write_text(password)
        # Keep the user's existing Keychain search list unchanged.
        search_list = run("security", "list-keychains", "-d", "user").decode()
        import shlex
        original = shlex.split(search_list)
        run("security", "create-keychain", "-p", password, str(KEYCHAIN))
        try:
            with tempfile.TemporaryDirectory(dir=ROOT) as tmp:
                key, cert, p12 = (str(Path(tmp) / name) for name in ("key.pem", "cert.pem", "identity.p12"))
                run("openssl", "req", "-x509", "-newkey", "rsa:3072", "-nodes",
                    "-keyout", key, "-out", cert, "-days", "3650",
                    "-subj", "/CN=Greytext Local Development/",
                    "-addext", "basicConstraints=critical,CA:FALSE",
                    "-addext", "keyUsage=critical,digitalSignature",
                    "-addext", "extendedKeyUsage=critical,codeSigning")
                run("openssl", "x509", "-in", cert, "-outform", "DER", "-out", str(certificate))
                run("openssl", "pkcs12", "-export", "-legacy", "-inkey", key,
                    "-in", cert, "-out", p12, "-passout", "file:" + str(password_file))
                run("security", "import", p12, "-k", str(KEYCHAIN), "-P", password,
                    "-T", "/usr/bin/codesign")
                run("security", "set-key-partition-list", "-S", "apple-tool:,codesign:",
                    "-s", "-k", password, str(KEYCHAIN))
        finally:
            run("security", "list-keychains", "-d", "user", "-s", *original)
    if not password_file.exists() or not certificate.exists():
        raise SystemExit("Signing identity is incomplete; refusing to replace it")
    password = password_file.read_text()
    fingerprint = hashlib.sha1(certificate.read_bytes()).hexdigest().upper()
    run("security", "unlock-keychain", "-p", password, str(KEYCHAIN))
    if len(sys.argv) == 2:
        requirement = 'designated => identifier "app.greytext.Greytext" and certificate leaf = H"' + fingerprint + '"'
        run("codesign", "--force", "--timestamp=none", "--keychain", str(KEYCHAIN),
            "--sign", fingerprint, "--requirements", "=" + requirement, sys.argv[1])
        run("codesign", "--verify", "--strict", sys.argv[1])
        print("Signed with persistent Greytext local certificate " + fingerprint)
    else:
        print("Greytext local signing identity ready: " + fingerprint)


if __name__ == "__main__":
    main()
