#!/bin/sh
# =============================================================================
# vault-init.sh  --  Seed HashiCorp Vault with all secrets
#
# ╔═══════════════════════════════════════════════════════════════════════════╗
# ║  WARNING: LOCAL DEVELOPMENT ONLY                                        ║
# ║                                                                         ║
# ║  This script contains HARDCODED private cryptographic keys that are     ║
# ║  committed to version control. They are fine for local Docker-based     ║
# ║  development and testing but MUST NEVER be used in staging, production, ║
# ║  or any internet-facing environment.                                    ║
# ║                                                                         ║
# ║  For non-local deployments, generate fresh key pairs (e.g. using        ║
# ║  scripts/gen-keys.py) and inject them through a secure secrets pipeline ║
# ║  (CI vault, sealed Vault, cloud KMS, etc.) instead of this script.     ║
# ╚═══════════════════════════════════════════════════════════════════════════╝
#
# Seeds secrets for:
#   • EDC Connectors (provider + consumer signing keys, STS client secrets)
#   • IdentityHub (STS signing key)
#   • Issuer Service (STS signing key)
#
# Expects:
#   VAULT_ADDR   = http://vault:8200
#   VAULT_TOKEN  = (set from /vault-token/token by docker-compose entrypoint)
#
# The EDC HashiCorp Vault extension reads secrets from KV v2 at:
#   GET /v1/secret/data/{key}  →  response.data.data.content
#
# So we store each secret as:  vault kv put secret/{key} content='...'
#
# See: https://github.com/eclipse-edc/Connector/discussions/4200
# =============================================================================
set -e

echo "=== Vault Init: waiting for Vault to be ready ==="
until vault status > /dev/null 2>&1; do
  echo "  Waiting for Vault..."
  sleep 1
done

echo "=== Vault Init: enabling KV v2 (idempotent) ==="
# In dev mode, 'secret/' is already enabled as KV v2, but we make it idempotent.
# The "path is already in use" error is expected and safe to ignore; any other
# failure is a genuine misconfiguration and should be surfaced.
enable_output=$(vault secrets enable -path=secret -version=2 kv 2>&1) || {
    if echo "$enable_output" | grep -q "path is already in use"; then
        echo "  KV v2 engine already enabled at secret/ -- skipping"
    else
        echo "ERROR: Failed to enable KV v2 secrets engine: $enable_output" >&2
        exit 1
    fi
}

# -----------------------------------------------------------------------------
# EDC Connector secrets
# -----------------------------------------------------------------------------
echo "=== Vault Init: seeding provider secrets ==="

vault kv put secret/provider-private-key \
  content='{"kty":"EC","crv":"P-256","kid":"provider-key-1","x":"hvmOm5lOR9R8AeFGjbJFF2n_tdeTjcKE_aIXsJ7AO5E","y":"gPyzUtLIG9MybQ1E2n4K2e1aFW5Iqzgqv4MOvi95nes","d":"hfwQfArxR43SOWSCuvQg6vbPoOwx8nX_WaXHOJhWEWI"}'

vault kv put secret/provider-public-key \
  content='{"kty":"EC","crv":"P-256","kid":"provider-key-1","x":"hvmOm5lOR9R8AeFGjbJFF2n_tdeTjcKE_aIXsJ7AO5E","y":"gPyzUtLIG9MybQ1E2n4K2e1aFW5Iqzgqv4MOvi95nes"}'

# STS client secrets are written by the IdentityHub bootstrap
# (bootstrap-dcp.sh / finish-bootstrap.sh). Only seed placeholders if the keys
# don't already exist, to prevent overwriting the real secrets.
#
# NOTE: Until the IdentityHub bootstrap runs successfully and replaces these
# placeholders with real client secrets, connectors will fail to authenticate
# (STS token requests will be rejected). If you see 401/403 errors on DSP
# negotiation or transfer calls, verify that the bootstrap has completed and
# that the secrets below are no longer set to 'PLACEHOLDER'.
if ! vault kv get secret/provider-sts-client-secret > /dev/null 2>&1; then
  echo "  Seeding placeholder provider-sts-client-secret"
  vault kv put secret/provider-sts-client-secret content='PLACEHOLDER'
fi

echo "=== Vault Init: seeding consumer secrets ==="

vault kv put secret/consumer-private-key \
  content='{"kty":"EC","crv":"P-256","kid":"consumer-key-1","x":"dyc4PLZQ2xhpsr3zIkGGl1dgnGGXKhy9C7Ik9L5onC4","y":"xrEhDCH6UcgGLTE-uP4Kbn11N24Navi8lYw0x75Nnjs","d":"Hj2hTM_hi39-6mQy04Sxp7UyBDeknmEV9wxTigpnn5A"}'

vault kv put secret/consumer-public-key \
  content='{"kty":"EC","crv":"P-256","kid":"consumer-key-1","x":"dyc4PLZQ2xhpsr3zIkGGl1dgnGGXKhy9C7Ik9L5onC4","y":"xrEhDCH6UcgGLTE-uP4Kbn11N24Navi8lYw0x75Nnjs"}'

if ! vault kv get secret/consumer-sts-client-secret > /dev/null 2>&1; then
  echo "  Seeding placeholder consumer-sts-client-secret"
  vault kv put secret/consumer-sts-client-secret content='PLACEHOLDER'
fi

# -----------------------------------------------------------------------------
# IdentityHub + Issuer Service secrets
# These are the STS signing keys referenced by:
#   edc.iam.sts.privatekey.alias=identityhub-alias  (IdentityHub)
#   edc.iam.sts.privatekey.alias=issuer-alias        (Issuer Service)
# -----------------------------------------------------------------------------
echo "=== Vault Init: seeding IdentityHub STS signing key ==="

if ! vault kv get secret/identityhub-alias > /dev/null 2>&1; then
  echo "  Seeding placeholder identityhub-alias"
  vault kv put secret/identityhub-alias \
    content='{"kty":"EC","crv":"P-256","kid":"identityhub-key-1","x":"9AdGaYfQfw01CUy9aFku2r52ZJ2cfeUCBbCxbX3A1F0","y":"Vog_Mg8_0-MeGUgVzWgUlbxQalVUqkihLHEVB7NSeuw","d":"zBcaKeQS9dn4jBhhC8dSN7hOVx8bW19JXuKxyf0Cvxc"}'
fi

echo "=== Vault Init: seeding Issuer Service STS signing key ==="

if ! vault kv get secret/issuer-alias > /dev/null 2>&1; then
  echo "  Seeding placeholder issuer-alias"
  vault kv put secret/issuer-alias \
    content='{"kty":"EC","crv":"P-256","kid":"issuer-key-1","x":"DOh5pq2XPst_ZUnx2utKek0-DYIgTWEoodWJI2azSyU","y":"avHeb1sDu4paKqAyy-1nr4wfmjiAfygwuoeeojw_bNs","d":"Aylh_BNuCLj9x7BlXZkUzgKKahdqrI1VGUYQZehYqJk"}'
fi

echo "=== Vault Init: done — all secrets seeded ==="
vault kv list secret/
