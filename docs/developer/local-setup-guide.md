# Local Development Setup Guide

> **Eclipse Dataspace Connector (EDC) + IdentityHub**
> End-to-end local deployment with DCP (Decentralized Claims Protocol)

This guide walks you through deploying a complete Provider ↔ Consumer data-transfer environment locally using Docker Compose, including the IdentityHub (DCP wallet) and Issuer Service.

---

## Table of Contents

1. [Architecture Overview](#1-architecture-overview)
2. [Prerequisites](#2-prerequisites)
3. [Repository Setup](#3-repository-setup)
4. [Build the Artifacts](#4-build-the-artifacts)
5. [Start the Infrastructure](#5-start-the-infrastructure)
6. [Bootstrap DCP (Identity & Credentials)](#6-bootstrap-dcp-identity--credentials)
7. [Verify the Deployment](#7-verify-the-deployment)
8. [Run End-to-End Tests](#8-run-end-to-end-tests)
9. [Port Reference](#9-port-reference)
10. [Configuration Reference](#10-configuration-reference)
11. [Troubleshooting](#11-troubleshooting)
12. [Tear Down](#12-tear-down)

---

## 1. Architecture Overview

The local setup consists of **two Docker Compose stacks** that share a common Docker network (`edc-shared`):

```
┌─────────────────────────────────────────────────────────────────────────┐
│                        Docker Network: edc-shared                       │
│                                                                         │
│  ┌──────────────────────────────────────────────────────────────────┐   │
│  │  EDC Connector Stack  (docker-compose.edc.yml)                  │   │
│  │                                                                  │   │
│  │  ┌──────────┐  ┌──────────┐  ┌──────────┐  ┌──────────────┐   │   │
│  │  │ vault    │  │provider  │  │consumer  │  │ pg-provider  │   │   │
│  │  │ :8200    │  │  -cp     │  │  -cp     │  │   :5434      │   │   │
│  │  └──────────┘  │  :18181  │  │  :28181  │  └──────────────┘   │   │
│  │                └──────────┘  └──────────┘                      │   │
│  │  ┌──────────┐  ┌──────────┐  ┌──────────┐  ┌──────────────┐   │   │
│  │  │vault-init│  │provider  │  │consumer  │  │ pg-consumer  │   │   │
│  │  │ (exits)  │  │  -dp     │  │  -dp     │  │   :5433      │   │   │
│  │  └──────────┘  │  :18383  │  │  :28383  │  └──────────────┘   │   │
│  │  ┌──────────┐  └──────────┘  └──────────┘                      │   │
│  │  │vault-    │                                                  │   │
│  │  │token-gen │                                                  │   │
│  │  │ (exits)  │                                                  │   │
│  │  └──────────┘                                                  │   │
│  └──────────────────────────────────────────────────────────────────┘   │
│                                                                         │
│  ┌──────────────────────────────────────────────────────────────────┐   │
│  │  IdentityHub Stack  (docker-compose.identityhub.yml)            │   │
│  │                                                                  │   │
│  │  ┌──────────────┐  ┌────────────────┐  ┌──────────────────┐    │   │
│  │  │ identityhub  │  │ issuer-service │  │ pg-identityhub   │    │   │
│  │  │  :10100 DID  │  │  :10101 DID    │  │   :5435          │    │   │
│  │  │  :15151 Admin│  │  :15152 Admin  │  └──────────────────┘    │   │
│  │  │  :13131 Cred │  │  :13132 Issue  │                          │   │
│  │  │  :9292  STS  │  │  :9293  STS    │                          │   │
│  │  └──────────────┘  └────────────────┘                          │   │
│  └──────────────────────────────────────────────────────────────────┘   │
└─────────────────────────────────────────────────────────────────────────┘
```

### Component Roles

| Component           | Role                                                                                               |
| ------------------- | -------------------------------------------------------------------------------------------------- |
| **vault-token-gen** | One-shot init container — generates a random Vault root token, then exits                          |
| **vault**           | HashiCorp Vault (dev mode) — shared secret store for EC P-256 and Ed25519 keys, STS client secrets |
| **vault-init**      | One-shot init container — seeds all cryptographic keys into Vault, then exits                      |
| **provider-cp**     | Provider control-plane — Management API, contract negotiation, DSP protocol                        |
| **provider-dp**     | Provider data-plane — serves data via HTTP-PULL/PUSH transfers                                     |
| **consumer-cp**     | Consumer control-plane — initiates catalog requests, negotiations, transfers                       |
| **consumer-dp**     | Consumer data-plane — receives PUSH transfers                                                      |
| **pg-provider**     | PostgreSQL for provider (both CP + DP share this database)                                         |
| **pg-consumer**     | PostgreSQL for consumer (both CP + DP share this database)                                         |
| **identityhub**     | DCP wallet — DID web endpoint, credential storage, STS, presentation API                           |
| **issuer-service**  | DCP issuer — issues MembershipCredential VCs, status lists                                         |
| **pg-identityhub**  | PostgreSQL for IdentityHub + Issuer Service (two databases in one instance)                        |

### Authentication & Identity

- **Management API auth**: Token-based with `X-Api-Key: ApiKeyDefaultLocal`
- **Provider DID**: `did:web:identityhub%3A10100:provider`
- **Consumer DID**: `did:web:identityhub%3A10100:consumer`
- **Issuer DID**: `did:web:issuer-service%3A10101:issuer`
- **DSP Protocol**: `dataspace-protocol-http:2025-1`
- **Trusted Issuer**: The issuer's DID is configured in each connector as `edc.iam.trusted-issuer.issuer.id`

---

## 2. Prerequisites

| Tool                     | Version                   | Purpose                                   |
| ------------------------ | ------------------------- | ----------------------------------------- |
| **Docker**               | ≥ 24.0                    | Container runtime                         |
| **Docker Compose**       | ≥ 2.20                    | Multi-container orchestration             |
| **Java JDK**             | 17+ (Temurin recommended) | Building Gradle projects                  |
| **Python 3**             | ≥ 3.8                     | Key generation, VC issuance scripts       |
| **jq**                   | ≥ 1.6                     | JSON processing in bootstrap scripts      |
| **curl**                 | any                       | Health checks, API calls                  |
| **Newman**               | ≥ 6.0 (optional)          | Running Postman collection tests          |
| **PyJWT + cryptography** | (pip)                     | VC signing (for `store-membership-vc.py`) |

### Install prerequisites (macOS)

```bash
# Homebrew
brew install jq curl python3

# Newman (for Postman collection tests)
npm install -g newman

# Python dependencies for VC issuance
pip3 install PyJWT cryptography
```

### Install prerequisites (Ubuntu/Debian)

```bash
sudo apt-get update
sudo apt-get install -y jq curl python3 python3-pip docker.io docker-compose-plugin
pip3 install PyJWT cryptography
npm install -g newman
```

---

## 3. Repository Setup

Both repos must be cloned as sibling directories:

```bash
mkdir -p ~/projects && cd ~/projects

# Clone EDC Connector
git clone https://github.com/eclipse-edc/Connector.git public-Eclipse-Connector
cd public-Eclipse-Connector
git checkout dcp

# Clone IdentityHub (sibling directory)
cd ..
git clone https://github.com/eclipse-edc/IdentityHub.git public-Eclipse-IdentityHub
cd public-Eclipse-IdentityHub
git checkout dcp
```

Expected directory layout:

```
projects/
├── public-Eclipse-Connector/         # EDC Connector repo
│   ├── docker-compose.edc.yml
│   ├── config/
│   │   ├── provider.properties
│   │   ├── consumer.properties
│   │   ├── provider-dp.properties
│   │   └── consumer-dp.properties
│   ├── launcher/
│   │   ├── controlplane-dcp/
│   │   └── dataplane/
│   └── scripts/
│       ├── vault-init.sh
│       ├── gen-keys.py
│       ├── e2e-transfer-test.sh
│       └── edc-e2e-transfer.postman_collection.json
│
└── public-Eclipse-IdentityHub/       # IdentityHub repo
    ├── docker-compose.identityhub.yml
    ├── config/
    │   ├── identityhub.properties
    │   ├── issuer-service.properties
    │   ├── credentials.env
    │   └── pg-init/
    ├── launcher/
    │   ├── identityhub/
    │   └── issuer-service/
    └── scripts/
        ├── bootstrap-dcp.sh
        ├── finish-bootstrap.sh
        └── store-membership-vc.py
```

---

## 4. Build the Artifacts

### 4.1 Build EDC Connector JARs and Docker images

```bash
cd ~/projects/public-Eclipse-Connector

# Build the control-plane and data-plane shadow JARs
./gradlew :launcher:controlplane-dcp:shadowJar :launcher:dataplane:shadowJar

# Build Docker images
docker build -t edc-controlplane-dcp:latest launcher/controlplane-dcp
docker build -t edc-dataplane:latest        launcher/dataplane
```

The shadow JARs are built to:

- `launcher/controlplane-dcp/build/libs/connector-cp.jar`
- `launcher/dataplane/build/libs/connector-dp.jar`

### 4.2 Build IdentityHub JARs and Docker images

```bash
cd ~/projects/public-Eclipse-IdentityHub

# Build the IdentityHub (wallet) shadow JAR
./gradlew :launcher:identityhub:shadowJar

# Build the Issuer Service shadow JAR
./gradlew :launcher:issuer-service:shadowJar

# Build Docker images
docker build -t identityhub:local   launcher/identityhub
docker build -t issuer-service:local launcher/issuer-service
```

The shadow JARs are built to:

- `launcher/identityhub/build/libs/identity-hub.jar`
- `launcher/issuer-service/build/libs/issuer-service.jar`

### 4.3 (Optional) Regenerate Cryptographic Keys

Pre-generated keys are embedded in `scripts/vault-init.sh`. To regenerate:

```bash
cd ~/projects/public-Eclipse-Connector
python3 scripts/gen-keys.py
```

This generates new EC P-256 key pairs for provider, consumer, identityhub, and issuer:

- **Prints `vault kv put` commands** for provider and consumer keys — copy these into `scripts/vault-init.sh`, replacing the existing key values.
- **Writes** `../public-Eclipse-IdentityHub/config/vault/secrets.properties` with IdentityHub and Issuer Service private keys.

> **Note:** After regenerating, copy the printed `vault kv put` commands into `scripts/vault-init.sh` to replace the old keys. Then restart the Vault and vault-init services so the new keys are seeded.

---

## 5. Start the Infrastructure

### 5.1 Create the shared Docker network

Both stacks communicate over a shared external network. Create it once:

```bash
docker network create edc-shared
```

### 5.2 Start the EDC Connector stack

```bash
cd ~/projects/public-Eclipse-Connector

docker compose -f docker-compose.edc.yml up -d
```

This starts:

- **vault-token-gen** — Generates a random Vault root token (shared via Docker volume)
- **vault** — HashiCorp Vault in dev mode (token generated fresh each startup)
- **vault-init** — Seeds all cryptographic keys into Vault, then exits
- **provider-cp** + **provider-dp** — Provider connector
- **consumer-cp** + **consumer-dp** — Consumer connector
- **pg-provider** + **pg-consumer** — PostgreSQL databases

Wait for all services to be healthy:

```bash
# Check health endpoints
curl -sf http://localhost:18080/api/check/health | jq .   # provider-cp
curl -sf http://localhost:28080/api/check/health | jq .   # consumer-cp
curl -sf http://localhost:18083/api/check/health | jq .   # provider-dp
curl -sf http://localhost:28083/api/check/health | jq .   # consumer-dp
```

### 5.3 Start the IdentityHub stack

> **Prerequisite:** The EDC Connector stack must be running first — it creates the `edc-vault-token` Docker volume that both stacks share for Vault authentication.

```bash
cd ~/projects/public-Eclipse-IdentityHub

docker compose -f docker-compose.identityhub.yml up -d
```

This starts:

- **identityhub** — DCP wallet (DID web, credential storage, STS)
- **issuer-service** — DCP issuer (VC issuance, status lists)
- **pg-identityhub** — PostgreSQL (databases: `identityhub`, `issuerservice`)

Both services read the Vault root token from the shared `edc-vault-token` volume at startup.

Wait for services to be healthy:

```bash
curl -sf http://localhost:8080/api/check/health | jq .    # identityhub
curl -sf http://localhost:8081/api/check/health | jq .    # issuer-service
```

---

## 6. Bootstrap DCP (Identity & Credentials)

After both stacks are running, you need to bootstrap the DCP identity layer. This creates participant contexts, publishes DIDs, and issues MembershipCredential VCs.

### 6.1 Run the DCP bootstrap script

```bash
cd ~/projects/public-Eclipse-IdentityHub

./scripts/bootstrap-dcp.sh
```

This script performs:

1. Waits for IdentityHub and Issuer Service health endpoints
2. Extracts admin API keys from container logs
3. Creates **provider** and **consumer** participant contexts in IdentityHub
4. Creates an **issuer** participant in the Issuer Service
5. Publishes DIDs for all participants (`did:web:...`)
6. Verifies DID resolution (`did.json` endpoints)
7. Verifies STS token creation
8. Creates holders and attestation definitions in the Issuer Service

### 6.2 Issue and store Membership VCs

The bootstrap script creates participant contexts with **Ed25519** key pairs for DID signing. The `store-membership-vc.py` script then fetches the issuer's Ed25519 key from Vault and uses it to sign MembershipCredential JWTs:

```bash
cd ~/projects/public-Eclipse-IdentityHub

python3 scripts/store-membership-vc.py
```

> The script auto-detects the Vault token by running `docker exec vault cat /vault-token/token`. You can also set `VAULT_TOKEN` explicitly if needed.

This script:

1. Fetches the issuer's Ed25519 private key from Vault (key generated during bootstrap)
2. Signs MembershipCredential JWT VCs for both provider and consumer
3. Stores the VCs in each participant's IdentityHub wallet

> **Important:** Without valid MembershipCredential VCs stored in the wallet, catalog requests and contract negotiations between connectors will fail with DCP authentication errors.

### 6.3 Verify DID resolution

Since the DIDs use Docker-internal hostnames (`identityhub:10100`, `issuer-service:10101`), the DID web endpoint computes the DID from the `Host` header. To resolve them, use `docker exec` so the request hostname matches the stored DID:

```bash
# Provider DID document
docker exec identityhub curl -sf http://identityhub:10100/provider/did.json | jq .

# Consumer DID document
docker exec identityhub curl -sf http://identityhub:10100/consumer/did.json | jq .

# Issuer DID document
docker exec issuer-service curl -sf http://issuer-service:10101/issuer/did.json | jq .
```

> **Note:** Requesting `http://localhost:10100/provider/did.json` from the host returns `204 No Content` because the DID web endpoint resolves it to `did:web:localhost%3A10100:provider`, which doesn't match the stored DID `did:web:identityhub%3A10100:provider`.

Each DID document should contain a `verificationMethod` and a `service` array with a `CredentialService` endpoint.

---

## 7. Verify the Deployment

### 7.1 Quick smoke test — Catalog request

The simplest way to verify the full DCP + DSP stack is working:

```bash
curl -s -X POST http://localhost:28181/management/v3/catalog/request \
  -H "X-Api-Key: ApiKeyDefaultLocal" \
  -H "Content-Type: application/json" \
  -d '{
    "@context": { "@vocab": "https://w3id.org/edc/v0.0.1/ns/" },
    "counterPartyAddress": "http://provider-cp:8282/protocol/2025-1",
    "counterPartyId": "did:web:identityhub%3A10100:provider",
    "protocol": "dataspace-protocol-http:2025-1"
  }' | jq .
```

A successful response returns a DCAT catalog JSON-LD document. If you see an error, check the [Troubleshooting](#11-troubleshooting) section.

### 7.2 Management API — Create a test asset

```bash
curl -s -X POST http://localhost:18181/management/v3/assets \
  -H "X-Api-Key: ApiKeyDefaultLocal" \
  -H "Content-Type: application/json" \
  -d '{
    "@context": { "@vocab": "https://w3id.org/edc/v0.0.1/ns/" },
    "@id": "test-asset-1",
    "properties": { "name": "Test Asset", "contenttype": "application/json" },
    "dataAddress": {
      "type": "HttpData",
      "baseUrl": "https://jsonplaceholder.typicode.com/todos/1"
    }
  }' | jq .
```

---

## 8. Run End-to-End Tests

### 8.1 Shell script (comprehensive)

The shell script runs a full 27-step E2E test (21 main steps with verification sub-steps) covering asset creation, policy definition, contract negotiation, HTTP-PULL transfer, HTTP-PUSH transfer, and cleanup:

```bash
cd ~/projects/public-Eclipse-Connector

# Run all tests
./scripts/e2e-transfer-test.sh

# Run with cleanup (deletes test resources afterward)
./scripts/e2e-transfer-test.sh --cleanup
```

### 8.2 Postman / Newman (API collection)

The Postman collection covers all 40 Management API v3 endpoints with assertions and documentation:

```bash
cd ~/projects/public-Eclipse-Connector/scripts

# Run with Newman
newman run edc-e2e-transfer.postman_collection.json \
  --timeout-request 30000 \
  --delay-request 2000
```

The collection contains 9 folders, 61 requests, and 68 assertions. All configurable values (URLs, API keys, DIDs) are defined as collection variables — edit them in Postman or override with Newman environment files.

#### Key collection variables

| Variable            | Default                                   | Description                                |
| ------------------- | ----------------------------------------- | ------------------------------------------ |
| `provider_mgmt`     | `http://localhost:18181/management`       | Provider Management API                    |
| `consumer_mgmt`     | `http://localhost:28181/management`       | Consumer Management API                    |
| `provider_public`   | `http://localhost:18383/public`           | Provider data-plane public endpoint        |
| `api_key`           | `ApiKeyDefaultLocal`                      | Management API auth token                  |
| `provider_did`      | `did:web:identityhub%3A10100:provider`    | Provider DID                               |
| `provider_protocol` | `http://provider-cp:8282/protocol/2025-1` | DSP protocol endpoint (container-internal) |
| `dsp_protocol`      | `dataspace-protocol-http:2025-1`          | DSP protocol identifier                    |

---

## 9. Port Reference

### EDC Connector Stack

| Host Port | Container   | Internal Port | API                     |
| --------- | ----------- | ------------- | ----------------------- |
| 8200      | vault       | 8200          | Vault API               |
| **18080** | provider-cp | 8080          | Health / readiness      |
| **18181** | provider-cp | 8181          | **Management API**      |
| 18282     | provider-cp | 8282          | DSP protocol            |
| 19191     | provider-cp | 9191          | Control API (internal)  |
| **18083** | provider-dp | 8083          | Data-plane health       |
| 19291     | provider-dp | 9291          | Data-plane control      |
| **18383** | provider-dp | 8383          | Data-plane public (EDR) |
| **28080** | consumer-cp | 8080          | Health / readiness      |
| **28181** | consumer-cp | 8181          | **Management API**      |
| 28282     | consumer-cp | 8282          | DSP protocol            |
| 29191     | consumer-cp | 9191          | Control API (internal)  |
| **28083** | consumer-dp | 8083          | Data-plane health       |
| 29291     | consumer-dp | 9291          | Data-plane control      |
| **28383** | consumer-dp | 8383          | Data-plane public       |
| 5434      | pg-provider | 5432          | PostgreSQL              |
| 5433      | pg-consumer | 5432          | PostgreSQL              |

### IdentityHub Stack

| Host Port | Container      | Internal Port | API                            |
| --------- | -------------- | ------------- | ------------------------------ |
| 8080      | identityhub    | 8080          | Health / readiness             |
| **15151** | identityhub    | 15151         | Identity Admin API             |
| **13131** | identityhub    | 13131         | DCP Credentials / Presentation |
| **10100** | identityhub    | 10100         | DID web endpoint               |
| **9292**  | identityhub    | 9292          | Secure Token Service (STS)     |
| 8081      | issuer-service | 8080          | Health / readiness             |
| **15152** | issuer-service | 15152         | Issuer Admin API               |
| 15153     | issuer-service | 15153         | Identity API                   |
| **13132** | issuer-service | 13132         | DCP Issuance API               |
| **10101** | issuer-service | 10101         | DID web endpoint               |
| 9999      | issuer-service | 9999          | StatusList credentials         |
| **9293**  | issuer-service | 9293          | STS (issuer)                   |
| 5435      | pg-identityhub | 5432          | PostgreSQL                     |

---

## 10. Configuration Reference

### Connector Properties

Each connector has a dedicated properties file in `config/`:

| File                     | Component              | Key Settings                                      |
| ------------------------ | ---------------------- | ------------------------------------------------- |
| `provider.properties`    | Provider control-plane | Participant ID, DCP/STS config, Vault, PostgreSQL |
| `consumer.properties`    | Consumer control-plane | Participant ID, DCP/STS config, Vault, PostgreSQL |
| `provider-dp.properties` | Provider data-plane    | DPF selector URL, EDR token signing keys          |
| `consumer-dp.properties` | Consumer data-plane    | DPF selector URL, EDR token signing keys          |

### Key Configuration Properties

```properties
# Identity — must match the DID created in IdentityHub
edc.participant.id=did:web:identityhub%3A10100:provider

# Management API auth
web.http.management.auth.type=tokenbased
web.http.management.auth.key=ApiKeyDefaultLocal

# DCP / STS — connects to IdentityHub's embedded STS
edc.iam.sts.oauth.token.url=http://identityhub:9292/api/sts/token
edc.iam.sts.oauth.client.id=did:web:identityhub%3A10100:provider
edc.iam.sts.oauth.client.secret.alias=provider-sts-client-secret

# Trusted VC issuer — must match the issuer's DID
edc.iam.trusted-issuer.issuer.id=did:web:issuer-service%3A10101:issuer

# DID web without HTTPS (local dev only)
edc.iam.did.web.use.https=false

# HashiCorp Vault
edc.vault.hashicorp.url=http://vault:8200
edc.vault.hashicorp.token=OVERRIDE_VIA_ENV  # overridden by EDC_VAULT_HASHICORP_TOKEN at runtime

# PostgreSQL — auto-create schemas
edc.sql.schema.autocreate=true
```

### Vault Secrets

The `vault-init` service seeds these secrets on first boot:

| Vault Key                    | Purpose                                                                 |
| ---------------------------- | ----------------------------------------------------------------------- |
| `provider-private-key`       | EC P-256 private key (JWK) — signing tokens                             |
| `provider-public-key`        | EC P-256 public key (JWK) — verifying tokens                            |
| `provider-sts-client-secret` | STS client secret (placeholder; overwritten by IdentityHub bootstrap)   |
| `consumer-private-key`       | EC P-256 private key (JWK)                                              |
| `consumer-public-key`        | EC P-256 public key (JWK)                                               |
| `consumer-sts-client-secret` | STS client secret (placeholder; overwritten by IdentityHub bootstrap)   |
| `identityhub-alias`          | EC P-256 private key — IdentityHub STS token signing (seeded if absent) |
| `issuer-alias`               | EC P-256 placeholder — overwritten to Ed25519 by bootstrap (see below)  |

The **bootstrap script** (`bootstrap-dcp.sh`) creates these additional secrets:

| Vault Key                    | Purpose                                                                          |
| ---------------------------- | -------------------------------------------------------------------------------- |
| `provider-alias`             | Ed25519 private key — provider's DID signing key (generated by IdentityHub)      |
| `consumer-alias`             | Ed25519 private key — consumer's DID signing key (generated by IdentityHub)      |
| `issuer-alias`               | Ed25519 private key — issuer's DID signing key (overwrites EC P-256 placeholder) |
| `provider-sts-client-secret` | Real STS client secret (overwrites placeholder)                                  |
| `consumer-sts-client-secret` | Real STS client secret (overwrites placeholder)                                  |

> **Vault architecture:** Both EDC Connectors and IdentityHub share a single Vault instance. The `vault-token` Docker volume (created by the EDC stack) is mounted read-only by both stacks so they authenticate with the same randomly generated root token. When the IdentityHub bootstrap creates participant contexts, the STS client secrets and Ed25519 DID keys are written directly to the shared Vault — no external synchronization is required.

---

## 11. Troubleshooting

### Services won't start

```bash
# Check Docker network exists
docker network ls | grep edc-shared

# If missing, create it
docker network create edc-shared

# Check container status
docker compose -f docker-compose.edc.yml ps
docker compose -f docker-compose.identityhub.yml ps

# View logs
docker logs provider-cp --tail 100
docker logs identityhub --tail 100
```

### "401 Unauthorized" on Management API

Ensure you're passing the correct API key header:

```bash
curl -H "X-Api-Key: ApiKeyDefaultLocal" http://localhost:18181/management/v3/assets/request -X POST \
  -H "Content-Type: application/json" -d '{}'
```

### Catalog request fails with DCP errors

This usually means the DCP bootstrap has not been completed:

1. Check DID resolution works:
   ```bash
   curl -sf http://localhost:10100/provider/did.json | jq .type
   ```
2. Ensure bootstrap was run:
   ```bash
   cd ~/projects/public-Eclipse-IdentityHub
   ./scripts/bootstrap-dcp.sh
   ```
3. Ensure VCs are stored:
   ```bash
   python3 scripts/store-membership-vc.py
   ```

### Contract negotiation stuck in REQUESTING

Check that:

- Provider protocol endpoint is reachable from consumer (Docker-internal):
  `http://provider-cp:8282/protocol/2025-1`
- DID resolution works between containers (requires the `edc-shared` network)
- MembershipCredential VCs are stored for both provider and consumer

### Database issues

To reset databases and start fresh:

```bash
# Stop everything
docker compose -f docker-compose.edc.yml down -v
cd ~/projects/public-Eclipse-IdentityHub
docker compose -f docker-compose.identityhub.yml down -v

# Restart (databases will be recreated with auto-schema)
cd ~/projects/public-Eclipse-Connector
docker compose -f docker-compose.edc.yml up -d
cd ~/projects/public-Eclipse-IdentityHub
docker compose -f docker-compose.identityhub.yml up -d

# Re-run bootstrap after restart
./scripts/bootstrap-dcp.sh
python3 scripts/store-membership-vc.py
```

### Vault secrets missing or stale

The Vault root token is generated randomly on each `docker compose up`.
To retrieve it for manual `curl` commands:

```bash
# Read the generated Vault root token
VAULT_TOKEN=$(docker exec vault cat /vault-token/token)

# List all secrets in Vault
curl -s -H "X-Vault-Token: $VAULT_TOKEN" http://localhost:8200/v1/secret/metadata?list=true | jq .

# Read a specific secret
curl -s -H "X-Vault-Token: $VAULT_TOKEN" \
  http://localhost:8200/v1/secret/data/provider-private-key | jq .data.data.content
```

### IdentityHub admin API key

The admin API key is generated on first boot and printed in container logs:

```bash
docker logs identityhub 2>&1 | grep "API Key"
docker logs issuer-service 2>&1 | grep "API Key"
```

These keys are also saved in `config/credentials.env` after the first successful bootstrap.

### Port conflicts

If any ports are already in use on your machine, stop the conflicting service or modify the port mappings in the respective `docker-compose.*.yml` file. The left side of the port mapping (host port) can be changed freely.

---

## 12. Tear Down

### Stop services (keep data)

```bash
cd ~/projects/public-Eclipse-Connector
docker compose -f docker-compose.edc.yml down

cd ~/projects/public-Eclipse-IdentityHub
docker compose -f docker-compose.identityhub.yml down
```

### Stop services and delete all data

```bash
cd ~/projects/public-Eclipse-Connector
docker compose -f docker-compose.edc.yml down -v

cd ~/projects/public-Eclipse-IdentityHub
docker compose -f docker-compose.identityhub.yml down -v
```

### Remove the shared network

```bash
docker network rm edc-shared
```

### Full cleanup (remove images too)

```bash
docker rmi edc-controlplane-dcp:latest edc-dataplane:latest \
           identityhub:local issuer-service:local
```

---

## Quick Start (TL;DR)

```bash
# 1. Build everything
cd ~/projects/public-Eclipse-Connector
./gradlew :launcher:controlplane-dcp:shadowJar :launcher:dataplane:shadowJar
docker build -t edc-controlplane-dcp:latest launcher/controlplane-dcp
docker build -t edc-dataplane:latest launcher/dataplane

cd ~/projects/public-Eclipse-IdentityHub
./gradlew :launcher:identityhub:shadowJar :launcher:issuer-service:shadowJar
docker build -t identityhub:local launcher/identityhub
docker build -t issuer-service:local launcher/issuer-service

# 2. Create network + start stacks
docker network create edc-shared

cd ~/projects/public-Eclipse-Connector
docker compose -f docker-compose.edc.yml up -d

cd ~/projects/public-Eclipse-IdentityHub
docker compose -f docker-compose.identityhub.yml up -d

# 3. Wait ~30s, then bootstrap DCP
./scripts/bootstrap-dcp.sh
python3 scripts/store-membership-vc.py

# 4. Run E2E tests
cd ~/projects/public-Eclipse-Connector
./scripts/e2e-transfer-test.sh

# Or via Postman/Newman
newman run scripts/edc-e2e-transfer.postman_collection.json \
  --timeout-request 30000 --delay-request 2000
```
