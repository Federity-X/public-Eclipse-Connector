#!/usr/bin/env python3
"""
Generate EC P-256 key pairs in JWK format for the EDC local DCP setup.

Usage:
    python3 gen-keys.py [--identityhub-dir <path>]

Options:
    --identityhub-dir   Path to the IdentityHub repository root.
                        Can also be set via the IDENTITYHUB_DIR environment
                        variable.  Defaults to ../public-Eclipse-IdentityHub
                        (sibling directory).
"""

import json
import base64
import argparse
import os
import re
import subprocess
import sys
from pathlib import Path


def b64url(b: bytes) -> str:
    return base64.urlsafe_b64encode(b).rstrip(b"=").decode()


def gen_ec_jwk(kid: str):
    """Generate an EC P-256 key pair, return (private_jwk_str, public_jwk_str)."""
    # Generate private key PEM
    proc = subprocess.run(
        ["openssl", "ecparam", "-name", "prime256v1", "-genkey", "-noout"],
        capture_output=True,
    )
    if proc.returncode != 0:
        print(f"openssl ecparam failed: {proc.stderr.decode()}", file=sys.stderr)
        sys.exit(1)
    privpem = proc.stdout

    # Get public key DER to extract x, y
    proc2 = subprocess.run(
        ["openssl", "ec", "-pubout", "-outform", "DER"],
        input=privpem,
        capture_output=True,
    )
    pubder = proc2.stdout

    # The last 65 bytes of the public key DER are 0x04 || x(32) || y(32)
    idx = len(pubder) - 65
    if pubder[idx] != 0x04:
        # fallback: search for 0x04 marker
        idx = pubder.rfind(b"\x04")
    x = pubder[idx + 1 : idx + 33]
    y = pubder[idx + 33 : idx + 65]

    # Extract private scalar d from text output
    proc3 = subprocess.run(
        ["openssl", "ec", "-text", "-noout"],
        input=privpem,
        capture_output=True,
    )
    text = (proc3.stdout + proc3.stderr).decode("utf-8", errors="replace")
    # Match the priv: hex block
    m = re.search(r"priv:\s*([\s0-9a-f:]+?)\s*pub:", text, re.DOTALL)
    if not m:
        print(f"Could not parse private key from openssl output:\n{text}", file=sys.stderr)
        sys.exit(1)
    priv_hex = m.group(1).replace(":", "").replace(" ", "").replace("\n", "")
    d_bytes = bytes.fromhex(priv_hex)
    # Ensure exactly 32 bytes (strip leading zero or pad)
    if len(d_bytes) > 32:
        d_bytes = d_bytes[-32:]
    else:
        d_bytes = d_bytes.rjust(32, b"\x00")

    jwk = {
        "kty": "EC",
        "crv": "P-256",
        "kid": kid,
        "x": b64url(x),
        "y": b64url(y),
        "d": b64url(d_bytes),
    }
    pub_jwk = {k: v for k, v in jwk.items() if k != "d"}
    return (
        json.dumps(jwk, separators=(",", ":")),
        json.dumps(pub_jwk, separators=(",", ":")),
    )


def resolve_identityhub_dir(cli_value: str | None) -> Path:
    """Resolve the IdentityHub repo directory from CLI arg, env var, or default."""
    if cli_value:
        p = Path(cli_value)
    elif os.environ.get("IDENTITYHUB_DIR"):
        p = Path(os.environ["IDENTITYHUB_DIR"])
    else:
        # Default: sibling directory relative to this script's repo root
        script_dir = Path(__file__).resolve().parent          # scripts/
        repo_root = script_dir.parent                         # public-Eclipse-Connector/
        p = repo_root.parent / "public-Eclipse-IdentityHub"   # ../public-Eclipse-IdentityHub/

    p = p.resolve()
    if not p.is_dir():
        print(f"ERROR: IdentityHub directory not found: {p}", file=sys.stderr)
        print("", file=sys.stderr)
        print("  To fix this, either:", file=sys.stderr)
        print("", file=sys.stderr)
        print("  1. Clone the IdentityHub repo as a sibling directory:", file=sys.stderr)
        print(f"       cd {Path(__file__).resolve().parent.parent.parent}", file=sys.stderr)
        print("       git clone https://github.com/eclipse-edc/IdentityHub.git public-Eclipse-IdentityHub", file=sys.stderr)
        print("       cd public-Eclipse-IdentityHub && git checkout dcp", file=sys.stderr)
        print("", file=sys.stderr)
        print("  2. Or point to an existing checkout:", file=sys.stderr)
        print("       python3 gen-keys.py --identityhub-dir /path/to/IdentityHub", file=sys.stderr)
        print("       # or: export IDENTITYHUB_DIR=/path/to/IdentityHub", file=sys.stderr)
        print("", file=sys.stderr)
        print("  Expected layout:", file=sys.stderr)
        print("       projects/", file=sys.stderr)
        print("       ├── public-Eclipse-Connector/    # this repo", file=sys.stderr)
        print("       └── public-Eclipse-IdentityHub/  # IdentityHub repo", file=sys.stderr)
        sys.exit(1)
    return p


def main():
    parser = argparse.ArgumentParser(
        description="Generate EC P-256 key pairs in JWK format for the EDC local DCP setup."
    )
    parser.add_argument(
        "--identityhub-dir",
        default=None,
        help="Path to the IdentityHub repository root. "
             "Defaults to IDENTITYHUB_DIR env var, or ../public-Eclipse-IdentityHub.",
    )
    args = parser.parse_args()
    ih_dir = resolve_identityhub_dir(args.identityhub_dir)

    identities = ["provider", "consumer", "identityhub", "issuer"]
    results = {}
    for name in identities:
        kid = f"{name}-key-1"
        priv, pub = gen_ec_jwk(kid)
        results[name] = {"private": priv, "public": pub}
        print(f"=== {name} ===")
        print(f"Private JWK: {priv}")
        print(f"Public  JWK: {pub}")
        print()

    # -------------------------------------------------------------------------
    # Print vault kv put commands for seeding secrets into HashiCorp Vault.
    # These can be piped to a shell or copied into vault-init.sh.
    # -------------------------------------------------------------------------
    print("=== Vault seed commands (EDC Connectors) ===")
    prov = results["provider"]
    cons = results["consumer"]
    print(f"vault kv put secret/provider-private-key content='{prov['private']}'")
    print(f"vault kv put secret/provider-public-key  content='{prov['public']}'")
    print(f"vault kv put secret/consumer-private-key content='{cons['private']}'")
    print(f"vault kv put secret/consumer-public-key  content='{cons['public']}'")
    print()

    # IdentityHub vault (in IH repo)
    ih = results["identityhub"]
    iss = results["issuer"]
    ih_vault_path = ih_dir / "config" / "vault" / "secrets.properties"
    ih_vault_path.parent.mkdir(parents=True, exist_ok=True)
    with open(ih_vault_path, "w") as f:
        f.write("# IdentityHub + Issuer vault secrets -- generated by gen-keys.py\n")
        f.write(f"identityhub-alias={ih['private']}\n")
        f.write(f"issuer-alias={iss['private']}\n")
    print(f"Wrote {ih_vault_path}")


if __name__ == "__main__":
    main()
