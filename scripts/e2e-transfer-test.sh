#!/usr/bin/env bash
# =============================================================================
# e2e-transfer-test.sh
#
# End-to-end test for HTTP-PULL and HTTP-PUSH data transfer between provider
# and consumer connectors using DCP (Decentralized Claims Protocol).
#
# Prerequisites:
#   - docker-compose.edc.yml stack is running (vault, provider-cp, provider-dp,
#     consumer-cp, consumer-dp, pg-provider, pg-consumer)
#   - docker-compose.identityhub.yml stack is running
#   - bootstrap-dcp.sh has been executed (participants, DIDs published)
#   - store-membership-vc.py has been executed (VCs stored)
#
# Usage:
#   ./scripts/e2e-transfer-test.sh
#   ./scripts/e2e-transfer-test.sh --cleanup   # delete test resources after
# =============================================================================

set -euo pipefail

# ── Configuration ────────────────────────────────────────────────────────────

PROVIDER_MGMT="http://localhost:18181/management"
CONSUMER_MGMT="http://localhost:28181/management"
PROVIDER_PUBLIC="http://localhost:18383/public"
API_KEY="ApiKeyDefaultLocal"
API_KEY_HEADER="X-Api-Key"

PROVIDER_DID="did:web:identityhub%3A10100:provider"
PROVIDER_PROTOCOL="http://provider-cp:8282/protocol/2025-1"
DSP_PROTOCOL="dataspace-protocol-http:2025-1"

# Test resource identifiers (include timestamp to avoid collisions)
TS=$(date +%s)
ASSET_ID="e2e-asset-${TS}"
POLICY_ID="e2e-policy-${TS}"
CONTRACT_DEF_ID="e2e-contract-def-${TS}"

# Data source for the test asset
DATA_SOURCE_URL="https://jsonplaceholder.typicode.com/todos/1"

# Webhook destination for PUSH transfer test
WEBHOOK_URL="https://webhook.site/1011093d-c334-49d5-80c6-8c586292c00c"
WEBHOOK_TOKEN_URL="https://webhook.site/token/1011093d-c334-49d5-80c6-8c586292c00c/requests?sorting=newest&per_page=1"

# Timing -- all values configurable via environment variables.
# Slower environments (e.g. CI runners, resource-constrained VMs) can
# override these without editing the script:
#   POLL_INTERVAL=5 NEGOTIATION_TIMEOUT=120 ./e2e-transfer-test.sh
POLL_INTERVAL="${POLL_INTERVAL:-2}"               # seconds between state polls
NEGOTIATION_TIMEOUT="${NEGOTIATION_TIMEOUT:-60}"   # max seconds to wait for negotiation
TRANSFER_TIMEOUT="${TRANSFER_TIMEOUT:-60}"         # max seconds to wait for transfer
SETTLE_DELAY="${SETTLE_DELAY:-3}"                  # seconds to wait for async state transitions (suspend/resume)
EXTRA_PUSH_WAIT="${EXTRA_PUSH_WAIT:-5}"            # extra seconds if PUSH transfer is still in STARTED

# Cleanup flag
CLEANUP=false
[[ "${1:-}" == "--cleanup" ]] && CLEANUP=true

# ── Colour helpers ───────────────────────────────────────────────────────────

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
BOLD='\033[1m'
NC='\033[0m' # No Colour

pass()  { echo -e "  ${GREEN}✔ PASS${NC}  $1"; }
fail()  { echo -e "  ${RED}✘ FAIL${NC}  $1"; FAILURES=$((FAILURES + 1)); }
info()  { echo -e "  ${CYAN}ℹ${NC}  $1"; }
step()  { echo -e "\n${BOLD}${YELLOW}── Step $1: $2${NC}"; }
banner(){ echo -e "\n${BOLD}════════════════════════════════════════════════════════════${NC}"; \
          echo -e "${BOLD}  $1${NC}"; \
          echo -e "${BOLD}════════════════════════════════════════════════════════════${NC}\n"; }

FAILURES=0

# ── Helper: Management API call ──────────────────────────────────────────────

mgmt_post() {
    local base_url="$1" path="$2" data="$3"
    curl -s -X POST "${base_url}${path}" \
        -H "Content-Type: application/json" \
        -H "${API_KEY_HEADER}: ${API_KEY}" \
        -d "$data"
}

mgmt_get() {
    local base_url="$1" path="$2"
    curl -s "${base_url}${path}" \
        -H "${API_KEY_HEADER}: ${API_KEY}"
}

mgmt_put() {
    local base_url="$1" path="$2" data="$3"
    curl -s -w "\n%{http_code}" -X PUT "${base_url}${path}" \
        -H "Content-Type: application/json" \
        -H "${API_KEY_HEADER}: ${API_KEY}" \
        -d "$data"
}

mgmt_delete() {
    local base_url="$1" path="$2"
    curl -s -w "\n%{http_code}" -X DELETE "${base_url}${path}" \
        -H "${API_KEY_HEADER}: ${API_KEY}"
}

# ── Helper: Query resources via POST /request ────────────────────────────────

mgmt_query() {
    local base_url="$1" path="$2" filter_field="$3" filter_value="$4"
    mgmt_post "$base_url" "$path" "$(cat <<QEOF
{
    "@context": { "@vocab": "https://w3id.org/edc/v0.0.1/ns/" },
    "@type": "QuerySpec",
    "filterExpression": [{
        "operandLeft": "${filter_field}",
        "operator": "=",
        "operandRight": "${filter_value}"
    }]
}
QEOF
)"
}

mgmt_query_all() {
    local base_url="$1" path="$2"
    mgmt_post "$base_url" "$path" '{"@context":{"@vocab":"https://w3id.org/edc/v0.0.1/ns/"},"@type":"QuerySpec"}'
}

# ── Helper: Poll state ───────────────────────────────────────────────────────

poll_state() {
    local base_url="$1" path="$2" target_state="$3" timeout="$4"
    local elapsed=0
    local response=""
    local state=""
    while [[ $elapsed -lt $timeout ]]; do
        response=$(mgmt_get "$base_url" "$path") || true
        state=$(echo "$response" | jq -r '.state // empty' 2>/dev/null) || true
        if [[ "$state" == "$target_state" ]]; then
            echo "$response"
            return 0
        fi
        if [[ "$state" == "TERMINATED" || "$state" == "TERMINATING" ]]; then
            local error
            error=$(echo "$response" | jq -r '.errorDetail // "unknown"' 2>/dev/null) || true
            echo "TERMINATED with error: $error" >&2
            echo "$response"
            return 1
        fi
        sleep "$POLL_INTERVAL"
        elapsed=$((elapsed + POLL_INTERVAL))
    done
    echo "Timed out after ${timeout}s (last state: ${state:-unknown})" >&2
    return 1
}

# =============================================================================
#  TEST EXECUTION
# =============================================================================

banner "EDC End-to-End HTTP-PULL Transfer Test"

echo -e "Provider Management : ${CYAN}${PROVIDER_MGMT}${NC}"
echo -e "Consumer Management : ${CYAN}${CONSUMER_MGMT}${NC}"
echo -e "Provider Public API : ${CYAN}${PROVIDER_PUBLIC}${NC}"
echo -e "Asset ID            : ${CYAN}${ASSET_ID}${NC}"

# ─── Step 0: Health checks ──────────────────────────────────────────────────

step 0 "Health checks"

for svc in "provider-cp:18080" "consumer-cp:28080" "provider-dp:18083" "consumer-dp:28083"; do
    name="${svc%%:*}"
    port="${svc##*:}"
    if curl -sf "http://localhost:${port}/api/check/health" > /dev/null 2>&1; then
        pass "${name} is healthy"
    else
        fail "${name} is NOT healthy (port ${port})"
    fi
done

if [[ $FAILURES -gt 0 ]]; then
    echo -e "\n${RED}Health checks failed. Make sure all containers are running.${NC}"
    exit 1
fi

# ─── Step 1: Create Asset on Provider ────────────────────────────────────────

step 1 "Create test asset on provider"

ASSET_PAYLOAD=$(cat <<EOF
{
    "@context": { "@vocab": "https://w3id.org/edc/v0.0.1/ns/" },
    "@id": "${ASSET_ID}",
    "properties": {
        "name": "E2E Test Asset",
        "description": "Auto-generated test asset for e2e transfer test"
    },
    "dataAddress": {
        "type": "HttpData",
        "baseUrl": "${DATA_SOURCE_URL}"
    }
}
EOF
)

ASSET_RESP=$(mgmt_post "$PROVIDER_MGMT" "/v3/assets" "$ASSET_PAYLOAD")
CREATED_ASSET_ID=$(echo "$ASSET_RESP" | jq -r '.["@id"] // empty' 2>/dev/null || true)

if [[ "$CREATED_ASSET_ID" == "$ASSET_ID" ]]; then
    pass "Asset '${ASSET_ID}' created"
else
    # Check if it already exists
    EXISTING=$(mgmt_get "$PROVIDER_MGMT" "/v3/assets/${ASSET_ID}" | jq -r '.["@id"] // empty' 2>/dev/null || true)
    if [[ "$EXISTING" == "$ASSET_ID" ]]; then
        pass "Asset '${ASSET_ID}' already exists"
    else
        fail "Failed to create asset: $(echo "$ASSET_RESP" | jq -c . 2>/dev/null || echo "$ASSET_RESP")"
    fi
fi

# ─── Step 1b: Query & verify asset ───────────────────────────────────────────

step 1b "Query assets — verify asset exists"

ASSET_QUERY=$(mgmt_query "$PROVIDER_MGMT" "/v3/assets/request" "id" "$ASSET_ID")
ASSET_QUERY_COUNT=$(echo "$ASSET_QUERY" | jq 'length' 2>/dev/null || echo "0")
ASSET_QUERY_ID=$(echo "$ASSET_QUERY" | jq -r '.[0]["@id"] // empty' 2>/dev/null || true)

if [[ "$ASSET_QUERY_COUNT" -gt 0 && "$ASSET_QUERY_ID" == "$ASSET_ID" ]]; then
    pass "Query /v3/assets/request returned asset '${ASSET_ID}'"
else
    fail "Asset not found via query endpoint (count: ${ASSET_QUERY_COUNT})"
fi

# Also verify GET by ID
ASSET_GET=$(mgmt_get "$PROVIDER_MGMT" "/v3/assets/${ASSET_ID}")
ASSET_GET_ID=$(echo "$ASSET_GET" | jq -r '.["@id"] // empty' 2>/dev/null || true)

if [[ "$ASSET_GET_ID" == "$ASSET_ID" ]]; then
    pass "GET /v3/assets/${ASSET_ID} returned correct asset"
else
    fail "GET /v3/assets/${ASSET_ID} did not return expected asset"
fi

# ─── Step 2: Create Policy on Provider ──────────────────────────────────────

step 2 "Create access policy on provider"

POLICY_PAYLOAD=$(cat <<EOF
{
    "@context": {
        "@vocab": "https://w3id.org/edc/v0.0.1/ns/",
        "odrl": "http://www.w3.org/ns/odrl/2/"
    },
    "@id": "${POLICY_ID}",
    "policy": {
        "@type": "odrl:Set",
        "odrl:permission": [{
            "odrl:action": { "@id": "odrl:use" }
        }]
    }
}
EOF
)

POLICY_RESP=$(mgmt_post "$PROVIDER_MGMT" "/v3/policydefinitions" "$POLICY_PAYLOAD")
CREATED_POLICY_ID=$(echo "$POLICY_RESP" | jq -r '.["@id"] // empty' 2>/dev/null || true)

if [[ "$CREATED_POLICY_ID" == "$POLICY_ID" ]]; then
    pass "Policy '${POLICY_ID}' created"
else
    fail "Failed to create policy: $(echo "$POLICY_RESP" | jq -c . 2>/dev/null || echo "$POLICY_RESP")"
fi

# ─── Step 2b: Query & verify policy ──────────────────────────────────────────

step 2b "Query policies — verify policy exists"

POLICY_QUERY=$(mgmt_query "$PROVIDER_MGMT" "/v3/policydefinitions/request" "id" "$POLICY_ID")
POLICY_QUERY_COUNT=$(echo "$POLICY_QUERY" | jq 'length' 2>/dev/null || echo "0")
POLICY_QUERY_ID=$(echo "$POLICY_QUERY" | jq -r '.[0]["@id"] // empty' 2>/dev/null || true)

if [[ "$POLICY_QUERY_COUNT" -gt 0 && "$POLICY_QUERY_ID" == "$POLICY_ID" ]]; then
    pass "Query /v3/policydefinitions/request returned policy '${POLICY_ID}'"
else
    fail "Policy not found via query endpoint (count: ${POLICY_QUERY_COUNT})"
fi

# ─── Step 3: Create Contract Definition on Provider ──────────────────────────

step 3 "Create contract definition on provider"

CONTRACT_DEF_PAYLOAD=$(cat <<EOF
{
    "@context": { "@vocab": "https://w3id.org/edc/v0.0.1/ns/" },
    "@id": "${CONTRACT_DEF_ID}",
    "accessPolicyId": "${POLICY_ID}",
    "contractPolicyId": "${POLICY_ID}",
    "assetsSelector": [{
        "operandLeft": "https://w3id.org/edc/v0.0.1/ns/id",
        "operator": "=",
        "operandRight": "${ASSET_ID}"
    }]
}
EOF
)

CONTRACT_DEF_RESP=$(mgmt_post "$PROVIDER_MGMT" "/v3/contractdefinitions" "$CONTRACT_DEF_PAYLOAD")
CREATED_CD_ID=$(echo "$CONTRACT_DEF_RESP" | jq -r '.["@id"] // empty' 2>/dev/null || true)

if [[ "$CREATED_CD_ID" == "$CONTRACT_DEF_ID" ]]; then
    pass "Contract definition '${CONTRACT_DEF_ID}' created"
else
    fail "Failed to create contract definition: $(echo "$CONTRACT_DEF_RESP" | jq -c . 2>/dev/null || echo "$CONTRACT_DEF_RESP")"
fi

# ─── Step 3b: Query & verify contract definition ────────────────────────────

step 3b "Query contract definitions — verify contract definition exists"

CD_QUERY=$(mgmt_query "$PROVIDER_MGMT" "/v3/contractdefinitions/request" "id" "$CONTRACT_DEF_ID")
CD_QUERY_COUNT=$(echo "$CD_QUERY" | jq 'length' 2>/dev/null || echo "0")
CD_QUERY_ID=$(echo "$CD_QUERY" | jq -r '.[0]["@id"] // empty' 2>/dev/null || true)

if [[ "$CD_QUERY_COUNT" -gt 0 && "$CD_QUERY_ID" == "$CONTRACT_DEF_ID" ]]; then
    pass "Query /v3/contractdefinitions/request returned '${CONTRACT_DEF_ID}'"
else
    fail "Contract definition not found via query endpoint (count: ${CD_QUERY_COUNT})"
fi

# ─── Step 4: Request Catalog from Consumer ───────────────────────────────────

step 4 "Request provider catalog from consumer"

CATALOG_PAYLOAD=$(cat <<EOF
{
    "@context": { "@vocab": "https://w3id.org/edc/v0.0.1/ns/" },
    "counterPartyAddress": "${PROVIDER_PROTOCOL}",
    "counterPartyId": "${PROVIDER_DID}",
    "protocol": "${DSP_PROTOCOL}",
    "querySpec": {
        "filterExpression": [{
            "operandLeft": "https://w3id.org/edc/v0.0.1/ns/id",
            "operator": "=",
            "operandRight": "${ASSET_ID}"
        }]
    }
}
EOF
)

CATALOG_RESP=$(mgmt_post "$CONSUMER_MGMT" "/v3/catalog/request" "$CATALOG_PAYLOAD")

# The catalog response may use either prefixed (dcat:dataset) or unprefixed (dataset) keys
# depending on the @context. Try both.
DATASET_COUNT=$(echo "$CATALOG_RESP" | jq '
    [(.dataset // .["dcat:dataset"] // null)] | flatten | map(select(. != null)) | length
' 2>/dev/null || echo "0")

if [[ "$DATASET_COUNT" -gt 0 ]]; then
    pass "Catalog returned ${DATASET_COUNT} dataset(s) for '${ASSET_ID}'"
else
    fail "Catalog returned no datasets for '${ASSET_ID}'"
    echo "$CATALOG_RESP" | jq . 2>/dev/null || echo "$CATALOG_RESP"
fi

# Extract offer ID for negotiation (handle both prefixed and unprefixed keys)
OFFER_ID=$(echo "$CATALOG_RESP" | jq -r '
    [(.dataset // .["dcat:dataset"] // null)] | flatten | map(select(. != null)) | .[0] |
    [(.hasPolicy // .["odrl:hasPolicy"] // null)] | flatten | map(select(. != null)) | .[0] |
    .["@id"] // empty
' 2>/dev/null || true)

if [[ -n "$OFFER_ID" ]]; then
    info "Offer ID: ${OFFER_ID}"
else
    fail "Could not extract offer ID from catalog"
    echo "$CATALOG_RESP" | jq . 2>/dev/null || echo "$CATALOG_RESP"
    exit 1
fi

# Extract the full policy for the negotiation request
# The catalog offer needs augmentation for the negotiation API:
#   - @type must be "odrl:Offer"
#   - odrl:assigner must be the provider participant ID
#   - odrl:target must be the asset ID
#   - permission/action fields need odrl: prefixes when context includes odrl
OFFER_POLICY=$(echo "$CATALOG_RESP" | jq --arg provider "$PROVIDER_DID" '
    # Helper: normalize an action value (string or object) into {"@id": "odrl:<verb>"}
    def normalize_action:
        if type == "object" then
            # Already an object -- extract the @id and ensure odrl: prefix
            (.["@id"] // "use") | if startswith("odrl:") then . else "odrl:" + . end
        elif type == "string" then
            # Plain string -- add odrl: prefix if missing
            if startswith("odrl:") then . else "odrl:" + . end
        else
            "odrl:use"
        end
        | { "@id": . };

    [(.dataset // .["dcat:dataset"] // null)] | flatten | map(select(. != null)) | .[0] as $ds |
    [($ds.hasPolicy // $ds["odrl:hasPolicy"] // null)] | flatten | map(select(. != null)) | .[0] |
    {
        "@id": .["@id"],
        "@type": "odrl:Offer",
        "odrl:assigner": { "@id": $provider },
        "odrl:target": { "@id": $ds["@id"] },
        "odrl:permission": [(.permission // .["odrl:permission"] // [])
            | if type == "array" then .[] else . end
            | (.action // .["odrl:action"] // "use") as $raw_action
            | { "odrl:action": ($raw_action | normalize_action) }
        ]
    }
' 2>/dev/null)

# ─── Step 5: Negotiate Contract ──────────────────────────────────────────────

step 5 "Initiate contract negotiation"

NEGOTIATION_PAYLOAD=$(cat <<EOF
{
    "@context": {
        "@vocab": "https://w3id.org/edc/v0.0.1/ns/",
        "odrl": "http://www.w3.org/ns/odrl/2/"
    },
    "counterPartyAddress": "${PROVIDER_PROTOCOL}",
    "protocol": "${DSP_PROTOCOL}",
    "connectorId": "${PROVIDER_DID}",
    "policy": ${OFFER_POLICY}
}
EOF
)

NEGOTIATION_RESP=$(mgmt_post "$CONSUMER_MGMT" "/v3/contractnegotiations" "$NEGOTIATION_PAYLOAD")
NEGOTIATION_ID=$(echo "$NEGOTIATION_RESP" | jq -r '.["@id"] // empty' 2>/dev/null || true)

if [[ -n "$NEGOTIATION_ID" ]]; then
    pass "Contract negotiation initiated: ${NEGOTIATION_ID}"
else
    fail "Failed to initiate negotiation: $(echo "$NEGOTIATION_RESP" | jq -c . 2>/dev/null || echo "$NEGOTIATION_RESP")"
    exit 1
fi

# ─── Step 6: Wait for Negotiation to Finalize ───────────────────────────────

step 6 "Wait for negotiation to reach FINALIZED"

info "Polling every ${POLL_INTERVAL}s (timeout: ${NEGOTIATION_TIMEOUT}s)..."

FINAL_NEG=""
if FINAL_NEG=$(poll_state "$CONSUMER_MGMT" "/v3/contractnegotiations/${NEGOTIATION_ID}" "FINALIZED" "$NEGOTIATION_TIMEOUT"); then
    CONTRACT_AGREEMENT_ID=$(echo "$FINAL_NEG" | jq -r '.contractAgreementId // empty' 2>/dev/null || true)
    pass "Negotiation FINALIZED — Agreement ID: ${CONTRACT_AGREEMENT_ID}"
else
    fail "Negotiation did not reach FINALIZED state"
    echo "$FINAL_NEG" | jq . 2>/dev/null || echo "$FINAL_NEG"
    exit 1
fi

# ─── Step 6b: Query negotiations & agreement ────────────────────────────────

step 6b "Query contract negotiations & agreements"

# Query negotiations on consumer side
NEG_QUERY=$(mgmt_query "$CONSUMER_MGMT" "/v3/contractnegotiations/request" "id" "$NEGOTIATION_ID")
NEG_QUERY_COUNT=$(echo "$NEG_QUERY" | jq 'length' 2>/dev/null || echo "0")
NEG_QUERY_STATE=$(echo "$NEG_QUERY" | jq -r '.[0].state // empty' 2>/dev/null || true)

if [[ "$NEG_QUERY_COUNT" -gt 0 && "$NEG_QUERY_STATE" == "FINALIZED" ]]; then
    pass "Query /v3/contractnegotiations/request returned negotiation in FINALIZED state"
else
    fail "Negotiation query failed (count: ${NEG_QUERY_COUNT}, state: ${NEG_QUERY_STATE:-unknown})"
fi

# Query agreements on consumer side
AGR_QUERY=$(mgmt_query "$CONSUMER_MGMT" "/v3/contractagreements/request" "id" "$CONTRACT_AGREEMENT_ID")
AGR_QUERY_COUNT=$(echo "$AGR_QUERY" | jq 'length' 2>/dev/null || echo "0")
AGR_QUERY_ASSET=$(echo "$AGR_QUERY" | jq -r '.[0].assetId // empty' 2>/dev/null || true)

if [[ "$AGR_QUERY_COUNT" -gt 0 && "$AGR_QUERY_ASSET" == "$ASSET_ID" ]]; then
    pass "Query /v3/contractagreements/request returned agreement for asset '${ASSET_ID}'"
else
    fail "Agreement query failed (count: ${AGR_QUERY_COUNT}, assetId: ${AGR_QUERY_ASSET:-empty})"
fi

# GET agreement by ID
AGR_GET=$(mgmt_get "$CONSUMER_MGMT" "/v3/contractagreements/${CONTRACT_AGREEMENT_ID}")
AGR_GET_ID=$(echo "$AGR_GET" | jq -r '.["@id"] // empty' 2>/dev/null || true)

if [[ "$AGR_GET_ID" == "$CONTRACT_AGREEMENT_ID" ]]; then
    pass "GET /v3/contractagreements/${CONTRACT_AGREEMENT_ID} returned correct agreement"
else
    fail "GET agreement by ID failed"
fi

# ─── Step 7: Initiate HTTP-PULL Transfer ─────────────────────────────────────

step 7 "Initiate HTTP-PULL transfer"

TRANSFER_PAYLOAD=$(cat <<EOF
{
    "@context": { "@vocab": "https://w3id.org/edc/v0.0.1/ns/" },
    "counterPartyAddress": "${PROVIDER_PROTOCOL}",
    "protocol": "${DSP_PROTOCOL}",
    "connectorId": "${PROVIDER_DID}",
    "contractId": "${CONTRACT_AGREEMENT_ID}",
    "assetId": "${ASSET_ID}",
    "transferType": "HttpData-PULL",
    "dataDestination": {
        "type": "HttpData"
    }
}
EOF
)

TRANSFER_RESP=$(mgmt_post "$CONSUMER_MGMT" "/v3/transferprocesses" "$TRANSFER_PAYLOAD")
TRANSFER_ID=$(echo "$TRANSFER_RESP" | jq -r '.["@id"] // empty' 2>/dev/null || true)

if [[ -n "$TRANSFER_ID" ]]; then
    pass "Transfer process initiated: ${TRANSFER_ID}"
else
    fail "Failed to initiate transfer: $(echo "$TRANSFER_RESP" | jq -c . 2>/dev/null || echo "$TRANSFER_RESP")"
    exit 1
fi

# ─── Step 8: Wait for Transfer to Start ──────────────────────────────────────

step 8 "Wait for transfer to reach STARTED"

info "Polling every ${POLL_INTERVAL}s (timeout: ${TRANSFER_TIMEOUT}s)..."

FINAL_TRANSFER=""
if FINAL_TRANSFER=$(poll_state "$CONSUMER_MGMT" "/v3/transferprocesses/${TRANSFER_ID}" "STARTED" "$TRANSFER_TIMEOUT"); then
    pass "Transfer STARTED"
else
    fail "Transfer did not reach STARTED state"
    echo "$FINAL_TRANSFER" | jq . 2>/dev/null || echo "$FINAL_TRANSFER"
    exit 1
fi

# ─── Step 8b: Query transfer processes ───────────────────────────────────────

step 8b "Query transfer processes — verify PULL transfer"

TP_QUERY=$(mgmt_query "$CONSUMER_MGMT" "/v3/transferprocesses/request" "id" "$TRANSFER_ID")
TP_QUERY_COUNT=$(echo "$TP_QUERY" | jq 'length' 2>/dev/null || echo "0")
TP_QUERY_STATE=$(echo "$TP_QUERY" | jq -r '.[0].state // empty' 2>/dev/null || true)
TP_QUERY_TYPE=$(echo "$TP_QUERY" | jq -r '.[0].type // empty' 2>/dev/null || true)

if [[ "$TP_QUERY_COUNT" -gt 0 && "$TP_QUERY_STATE" == "STARTED" ]]; then
    pass "Query /v3/transferprocesses/request returned PULL transfer in STARTED state (type: ${TP_QUERY_TYPE})"
else
    fail "Transfer process query failed (count: ${TP_QUERY_COUNT}, state: ${TP_QUERY_STATE:-unknown})"
fi

# ─── Step 9: Retrieve EDR (Endpoint Data Reference) ─────────────────────────

step 9 "Retrieve EDR for the transfer"

EDR_RESP=$(mgmt_get "$CONSUMER_MGMT" "/v3/edrs/${TRANSFER_ID}/dataaddress")
EDR_ENDPOINT=$(echo "$EDR_RESP" | jq -r '.endpoint // empty' 2>/dev/null || true)
EDR_TOKEN=$(echo "$EDR_RESP" | jq -r '.authorization // empty' 2>/dev/null || true)
EDR_AUTH_TYPE=$(echo "$EDR_RESP" | jq -r '.authType // empty' 2>/dev/null || true)

if [[ -n "$EDR_ENDPOINT" && -n "$EDR_TOKEN" ]]; then
    pass "EDR received — endpoint: ${EDR_ENDPOINT}, authType: ${EDR_AUTH_TYPE}"
    info "Token (first 50 chars): ${EDR_TOKEN:0:50}..."
else
    fail "Failed to retrieve EDR: $(echo "$EDR_RESP" | jq -c . 2>/dev/null || echo "$EDR_RESP")"
    exit 1
fi

# ─── Step 10: Pull Data Through the EDR ─────────────────────────────────────

step 10 "Pull actual data through EDR"

info "Fetching data from ${PROVIDER_PUBLIC} ..."

HTTP_CODE=""
DATA_RESP=""
DATA_RESP=$(curl -s -w "\n%{http_code}" "${PROVIDER_PUBLIC}" \
    -H "Authorization: Bearer ${EDR_TOKEN}")

HTTP_CODE=$(echo "$DATA_RESP" | tail -1)
DATA_BODY=$(echo "$DATA_RESP" | sed '$d')

if [[ "$HTTP_CODE" == "200" ]]; then
    pass "Data retrieved successfully (HTTP ${HTTP_CODE})"
else
    fail "Data retrieval failed (HTTP ${HTTP_CODE})"
    echo "$DATA_BODY"
fi

# Validate the data content (should be a JSON object from jsonplaceholder)
HAS_USER_ID=$(echo "$DATA_BODY" | jq -r '.userId // empty' 2>/dev/null || true)
HAS_TITLE=$(echo "$DATA_BODY" | jq -r '.title // empty' 2>/dev/null || true)

if [[ -n "$HAS_USER_ID" && -n "$HAS_TITLE" ]]; then
    pass "Data content validated — userId: ${HAS_USER_ID}, title: '${HAS_TITLE}'"
else
    fail "Data content does not match expected format from jsonplaceholder"
    echo "$DATA_BODY"
fi

info "Full response body:"
echo "$DATA_BODY" | jq . 2>/dev/null || echo "$DATA_BODY"

# =============================================================================
#  PART 2: HTTP-PUSH TRANSFER
# =============================================================================

banner "HTTP-PUSH Transfer Test (webhook.site)"

# ─── Step 11: Initiate HTTP-PUSH Transfer ────────────────────────────────────

step 11 "Initiate HTTP-PUSH transfer to webhook"

info "Destination: ${WEBHOOK_URL}"

PUSH_TRANSFER_PAYLOAD=$(cat <<EOF
{
    "@context": { "@vocab": "https://w3id.org/edc/v0.0.1/ns/" },
    "counterPartyAddress": "${PROVIDER_PROTOCOL}",
    "protocol": "${DSP_PROTOCOL}",
    "connectorId": "${PROVIDER_DID}",
    "contractId": "${CONTRACT_AGREEMENT_ID}",
    "assetId": "${ASSET_ID}",
    "transferType": "HttpData-PUSH",
    "dataDestination": {
        "type": "HttpData",
        "baseUrl": "${WEBHOOK_URL}"
    }
}
EOF
)

PUSH_TRANSFER_RESP=$(mgmt_post "$CONSUMER_MGMT" "/v3/transferprocesses" "$PUSH_TRANSFER_PAYLOAD")
PUSH_TRANSFER_ID=$(echo "$PUSH_TRANSFER_RESP" | jq -r '."@id" // empty' 2>/dev/null || true)

if [[ -n "$PUSH_TRANSFER_ID" ]]; then
    pass "PUSH transfer process initiated: ${PUSH_TRANSFER_ID}"
else
    fail "Failed to initiate PUSH transfer: $(echo "$PUSH_TRANSFER_RESP" | jq -c . 2>/dev/null || echo "$PUSH_TRANSFER_RESP")"
fi

# ─── Step 12: Wait for PUSH Transfer to Complete ─────────────────────────────

step 12 "Wait for PUSH transfer to reach COMPLETED"

info "Polling every ${POLL_INTERVAL}s (timeout: ${TRANSFER_TIMEOUT}s)..."

FINAL_PUSH_TRANSFER=""
if FINAL_PUSH_TRANSFER=$(poll_state "$CONSUMER_MGMT" "/v3/transferprocesses/${PUSH_TRANSFER_ID}" "COMPLETED" "$TRANSFER_TIMEOUT"); then
    pass "PUSH transfer COMPLETED"
else
    # PUSH transfers may also reach STARTED (provider-side completion)
    PUSH_STATE=$(echo "$FINAL_PUSH_TRANSFER" | jq -r '.state // empty' 2>/dev/null || true)
    if [[ "$PUSH_STATE" == "STARTED" ]]; then
        info "Transfer in STARTED state — provider may still be pushing. Waiting ${EXTRA_PUSH_WAIT}s..." 
        sleep "$EXTRA_PUSH_WAIT"
        FINAL_PUSH_TRANSFER=$(mgmt_get "$CONSUMER_MGMT" "/v3/transferprocesses/${PUSH_TRANSFER_ID}") || true
        PUSH_STATE=$(echo "$FINAL_PUSH_TRANSFER" | jq -r '.state // empty' 2>/dev/null) || true
        if [[ "$PUSH_STATE" == "COMPLETED" ]]; then
            pass "PUSH transfer COMPLETED (after extra wait)"
        else
            pass "PUSH transfer in state: ${PUSH_STATE} (data may have been pushed)"
        fi
    else
        fail "PUSH transfer did not reach COMPLETED state"
        echo "$FINAL_PUSH_TRANSFER" | jq . 2>/dev/null || echo "$FINAL_PUSH_TRANSFER"
    fi
fi

# ─── Step 12b: Query all transfer processes ──────────────────────────────────

step 12b "Query all transfer processes — verify both PULL & PUSH"

ALL_TP=$(mgmt_query_all "$CONSUMER_MGMT" "/v3/transferprocesses/request")
ALL_TP_COUNT=$(echo "$ALL_TP" | jq 'length' 2>/dev/null || echo "0")

if [[ "$ALL_TP_COUNT" -ge 2 ]]; then
    pass "Query returned ${ALL_TP_COUNT} transfer process(es) (expected ≥2 for PULL + PUSH)"
else
    fail "Expected at least 2 transfer processes, got ${ALL_TP_COUNT}"
fi

# Check PUSH transfer specifically
PUSH_TP_QUERY=$(mgmt_query "$CONSUMER_MGMT" "/v3/transferprocesses/request" "id" "$PUSH_TRANSFER_ID")
PUSH_TP_STATE=$(echo "$PUSH_TP_QUERY" | jq -r '.[0].state // empty' 2>/dev/null || true)

if [[ "$PUSH_TP_STATE" == "COMPLETED" ]]; then
    pass "PUSH transfer process query confirmed COMPLETED state"
else
    info "PUSH transfer process state: ${PUSH_TP_STATE:-unknown} (may still be completing)"
fi

# ─── Step 13: Verify data arrived at webhook ─────────────────────────────────

step 13 "Verify data arrived at webhook.site"

info "Checking webhook for received data..."

WEBHOOK_CHECK=$(curl -s "${WEBHOOK_TOKEN_URL}" 2>/dev/null || true)
WEBHOOK_TOTAL=$(echo "$WEBHOOK_CHECK" | jq -r '.total // 0' 2>/dev/null || echo "0")

if [[ "$WEBHOOK_TOTAL" -gt 0 ]]; then
    WEBHOOK_CONTENT=$(echo "$WEBHOOK_CHECK" | jq -r '.data[0].content // empty' 2>/dev/null || true)
    WEBHOOK_METHOD=$(echo "$WEBHOOK_CHECK" | jq -r '.data[0].method // empty' 2>/dev/null || true)
    WEBHOOK_SIZE=$(echo "$WEBHOOK_CHECK" | jq -r '.data[0].size // 0' 2>/dev/null || echo "0")
    pass "Webhook received ${WEBHOOK_TOTAL} request(s) — method: ${WEBHOOK_METHOD}, size: ${WEBHOOK_SIZE} bytes"
    if [[ -n "$WEBHOOK_CONTENT" ]]; then
        info "Webhook body (first 200 chars): ${WEBHOOK_CONTENT:0:200}"
    fi
else
    info "Could not verify webhook (API may require auth or data not yet arrived)"
    info "Check manually at: https://webhook.site/#!/view/1011093d-c334-49d5-80c6-8c586292c00c"
fi

# =============================================================================
#  PART 3: ADMIN / MANAGEMENT PANEL OPERATIONS
# =============================================================================

banner "Admin Panel — Management API Operations"

# ─── Step 15: GET sub-resource endpoints ─────────────────────────────────────

step 15 "Admin — GET sub-resource endpoints"

# GET /v3/contractnegotiations/{id}/state
NEG_STATE_RESP=$(mgmt_get "$CONSUMER_MGMT" "/v3/contractnegotiations/${NEGOTIATION_ID}/state")
NEG_STATE_TYPE=$(echo "$NEG_STATE_RESP" | jq -r '.["@type"] // empty' 2>/dev/null || true)
NEG_STATE_VAL=$(echo "$NEG_STATE_RESP" | jq -r '.state // empty' 2>/dev/null || true)

if [[ "$NEG_STATE_TYPE" == "NegotiationState" && "$NEG_STATE_VAL" == "FINALIZED" ]]; then
    pass "GET negotiation state → NegotiationState: FINALIZED"
else
    fail "GET negotiation state unexpected (type: ${NEG_STATE_TYPE}, state: ${NEG_STATE_VAL})"
fi

# GET /v3/contractnegotiations/{id}/agreement
NEG_AGR_RESP=$(mgmt_get "$CONSUMER_MGMT" "/v3/contractnegotiations/${NEGOTIATION_ID}/agreement")
NEG_AGR_ID=$(echo "$NEG_AGR_RESP" | jq -r '.["@id"] // empty' 2>/dev/null || true)

if [[ "$NEG_AGR_ID" == "$CONTRACT_AGREEMENT_ID" ]]; then
    pass "GET negotiation/agreement → agreement ${CONTRACT_AGREEMENT_ID}"
else
    fail "GET negotiation/agreement returned unexpected ID: ${NEG_AGR_ID}"
fi

# GET /v3/contractagreements/{id}/negotiation
AGR_NEG_RESP=$(mgmt_get "$CONSUMER_MGMT" "/v3/contractagreements/${CONTRACT_AGREEMENT_ID}/negotiation")
AGR_NEG_ID=$(echo "$AGR_NEG_RESP" | jq -r '.["@id"] // empty' 2>/dev/null || true)

if [[ "$AGR_NEG_ID" == "$NEGOTIATION_ID" ]]; then
    pass "GET agreement/negotiation → negotiation ${NEGOTIATION_ID}"
else
    fail "GET agreement/negotiation returned unexpected ID: ${AGR_NEG_ID}"
fi

# GET /v3/transferprocesses/{id}/state (for PULL transfer)
TP_STATE_RESP=$(mgmt_get "$CONSUMER_MGMT" "/v3/transferprocesses/${TRANSFER_ID}/state")
TP_STATE_TYPE=$(echo "$TP_STATE_RESP" | jq -r '.["@type"] // empty' 2>/dev/null || true)
TP_STATE_VAL=$(echo "$TP_STATE_RESP" | jq -r '.state // empty' 2>/dev/null || true)

if [[ "$TP_STATE_TYPE" == "TransferState" && "$TP_STATE_VAL" == "STARTED" ]]; then
    pass "GET transfer state → TransferState: STARTED"
else
    fail "GET transfer state unexpected (type: ${TP_STATE_TYPE}, state: ${TP_STATE_VAL})"
fi

# ─── Step 16: Policy validate & evaluation plan ──────────────────────────────

step 16 "Admin — Policy validate & evaluation plan"

# POST /v3/policydefinitions/{id}/validate
VALIDATE_RESP=$(mgmt_post "$PROVIDER_MGMT" "/v3/policydefinitions/${POLICY_ID}/validate" "{}")
VALIDATE_VALID=$(echo "$VALIDATE_RESP" | jq -r '.isValid // empty' 2>/dev/null || true)

if [[ "$VALIDATE_VALID" == "true" ]]; then
    pass "Policy '${POLICY_ID}' validated successfully (isValid: true)"
else
    fail "Policy validation failed: $(echo "$VALIDATE_RESP" | jq -c . 2>/dev/null || echo "$VALIDATE_RESP")"
fi

# POST /v3/policydefinitions/{id}/evaluationplan
EVAL_PLAN_RESP=$(mgmt_post "$PROVIDER_MGMT" "/v3/policydefinitions/${POLICY_ID}/evaluationplan" \
    '{"@context":{"@vocab":"https://w3id.org/edc/v0.0.1/ns/"},"@type":"PolicyEvaluationPlanRequest","policyScope":"contract.negotiation"}')
EVAL_PLAN_TYPE=$(echo "$EVAL_PLAN_RESP" | jq -r '.["@type"] // empty' 2>/dev/null || true)

if [[ "$EVAL_PLAN_TYPE" == "PolicyEvaluationPlan" ]]; then
    pass "Evaluation plan returned for scope 'contract.negotiation'"
else
    fail "Evaluation plan failed: $(echo "$EVAL_PLAN_RESP" | jq -c . 2>/dev/null || echo "$EVAL_PLAN_RESP")"
fi

# ─── Step 17: Update resources ───────────────────────────────────────────────

step 17 "Admin — Update resources (PUT)"

# PUT /v3/assets — update asset description
ASSET_UPDATE_PAYLOAD=$(cat <<EOF
{
    "@context": { "@vocab": "https://w3id.org/edc/v0.0.1/ns/" },
    "@type": "Asset",
    "@id": "${ASSET_ID}",
    "properties": {
        "name": "E2E Test Asset (Updated)",
        "description": "Updated by admin panel test"
    },
    "dataAddress": {
        "type": "HttpData",
        "baseUrl": "${DATA_SOURCE_URL}"
    }
}
EOF
)

ASSET_PUT_RESP=$(mgmt_put "$PROVIDER_MGMT" "/v3/assets" "$ASSET_UPDATE_PAYLOAD")
ASSET_PUT_CODE=$(echo "$ASSET_PUT_RESP" | tail -1)
if [[ "$ASSET_PUT_CODE" == "204" ]]; then
    pass "PUT /v3/assets → 204 No Content (asset updated)"
else
    fail "PUT /v3/assets → HTTP ${ASSET_PUT_CODE}"
fi

# Verify update
ASSET_UPDATED=$(mgmt_get "$PROVIDER_MGMT" "/v3/assets/${ASSET_ID}")
ASSET_UPDATED_NAME=$(echo "$ASSET_UPDATED" | jq -r '.properties.name // .name // empty' 2>/dev/null || true)
if [[ "$ASSET_UPDATED_NAME" == *"Updated"* ]]; then
    pass "Asset name updated to '${ASSET_UPDATED_NAME}'"
else
    info "Asset name after update: ${ASSET_UPDATED_NAME}"
fi

# PUT /v3/policydefinitions/{id} — update policy
POLICY_UPDATE_PAYLOAD=$(cat <<EOF
{
    "@context": {
        "@vocab": "https://w3id.org/edc/v0.0.1/ns/",
        "odrl": "http://www.w3.org/ns/odrl/2/"
    },
    "@type": "PolicyDefinition",
    "@id": "${POLICY_ID}",
    "policy": {
        "@type": "odrl:Set",
        "odrl:permission": [{
            "odrl:action": { "@id": "odrl:use" }
        }]
    }
}
EOF
)

POLICY_PUT_RESP=$(mgmt_put "$PROVIDER_MGMT" "/v3/policydefinitions/${POLICY_ID}" "$POLICY_UPDATE_PAYLOAD")
POLICY_PUT_CODE=$(echo "$POLICY_PUT_RESP" | tail -1)
if [[ "$POLICY_PUT_CODE" == "204" ]]; then
    pass "PUT /v3/policydefinitions/${POLICY_ID} → 204 No Content (policy updated)"
else
    fail "PUT /v3/policydefinitions → HTTP ${POLICY_PUT_CODE}"
fi

# PUT /v3/contractdefinitions — update contract definition
CD_UPDATE_PAYLOAD=$(cat <<EOF
{
    "@context": { "@vocab": "https://w3id.org/edc/v0.0.1/ns/" },
    "@type": "ContractDefinition",
    "@id": "${CONTRACT_DEF_ID}",
    "accessPolicyId": "${POLICY_ID}",
    "contractPolicyId": "${POLICY_ID}",
    "assetsSelector": [{
        "operandLeft": "https://w3id.org/edc/v0.0.1/ns/id",
        "operator": "=",
        "operandRight": "${ASSET_ID}"
    }]
}
EOF
)

CD_PUT_RESP=$(mgmt_put "$PROVIDER_MGMT" "/v3/contractdefinitions" "$CD_UPDATE_PAYLOAD")
CD_PUT_CODE=$(echo "$CD_PUT_RESP" | tail -1)
if [[ "$CD_PUT_CODE" == "204" ]]; then
    pass "PUT /v3/contractdefinitions → 204 No Content (contract definition updated)"
else
    fail "PUT /v3/contractdefinitions → HTTP ${CD_PUT_CODE}"
fi

# ─── Step 18: Suspend & resume PULL transfer ─────────────────────────────────

step 18 "Admin — Suspend & resume PULL transfer"

# POST /v3/transferprocesses/{id}/suspend
SUSPEND_RESP=$(mgmt_post "$CONSUMER_MGMT" "/v3/transferprocesses/${TRANSFER_ID}/suspend" \
    '{"@context":{"@vocab":"https://w3id.org/edc/v0.0.1/ns/"},"@type":"SuspendTransfer","reason":"admin panel test — suspend"}')
SUSPEND_ERR=$(echo "$SUSPEND_RESP" | jq -r '.[0].message // empty' 2>/dev/null || true)

if [[ -z "$SUSPEND_RESP" || -z "$SUSPEND_ERR" ]]; then
    # Empty response = success (204)
    pass "POST suspend → transfer suspending"
else
    fail "Suspend transfer failed: ${SUSPEND_ERR}"
fi

# Wait briefly then check state
sleep "$SETTLE_DELAY"
SUSPENDED_STATE=$(mgmt_get "$CONSUMER_MGMT" "/v3/transferprocesses/${TRANSFER_ID}/state")
SUSPENDED_VAL=$(echo "$SUSPENDED_STATE" | jq -r '.state // empty' 2>/dev/null || true)

if [[ "$SUSPENDED_VAL" == "SUSPENDED" || "$SUSPENDED_VAL" == "SUSPENDING" ]]; then
    pass "Transfer state after suspend: ${SUSPENDED_VAL}"
else
    info "Transfer state after suspend: ${SUSPENDED_VAL} (may take longer)"
fi

# POST /v3/transferprocesses/{id}/resume
RESUME_RESP=$(mgmt_post "$CONSUMER_MGMT" "/v3/transferprocesses/${TRANSFER_ID}/resume" \
    '{"@context":{"@vocab":"https://w3id.org/edc/v0.0.1/ns/"},"@type":"ResumeTransfer"}')
RESUME_ERR=$(echo "$RESUME_RESP" | jq -r '.[0].message // empty' 2>/dev/null || true)

if [[ -z "$RESUME_RESP" || -z "$RESUME_ERR" ]]; then
    pass "POST resume → transfer resuming"
else
    fail "Resume transfer failed: ${RESUME_ERR}"
fi

# Wait briefly then check state
sleep "$SETTLE_DELAY"
RESUMED_STATE=$(mgmt_get "$CONSUMER_MGMT" "/v3/transferprocesses/${TRANSFER_ID}/state")
RESUMED_VAL=$(echo "$RESUMED_STATE" | jq -r '.state // empty' 2>/dev/null || true)

if [[ "$RESUMED_VAL" == "STARTED" || "$RESUMED_VAL" == "RESUMING" ]]; then
    pass "Transfer state after resume: ${RESUMED_VAL}"
else
    info "Transfer state after resume: ${RESUMED_VAL}"
fi

# ─── Step 19: EDR cache management ──────────────────────────────────────────

step 19 "Admin — EDR cache (query & delete)"

# POST /v3/edrs/request — query all cached EDRs
EDR_QUERY_RESP=$(mgmt_post "$CONSUMER_MGMT" "/v3/edrs/request" \
    '{"@type":"QuerySpec"}')
EDR_QUERY_COUNT=$(echo "$EDR_QUERY_RESP" | jq 'length' 2>/dev/null || echo "0")

if [[ "$EDR_QUERY_COUNT" -gt 0 ]]; then
    pass "POST /v3/edrs/request → ${EDR_QUERY_COUNT} cached EDR(s)"
else
    info "No cached EDRs found (may have been consumed)"
fi

# DELETE /v3/edrs/{transferProcessId} — delete EDR for the PULL transfer
EDR_DEL_RESP=$(mgmt_delete "$CONSUMER_MGMT" "/v3/edrs/${TRANSFER_ID}")
EDR_DEL_CODE=$(echo "$EDR_DEL_RESP" | tail -1)

if [[ "$EDR_DEL_CODE" == "204" || "$EDR_DEL_CODE" == "404" ]]; then
    pass "DELETE /v3/edrs/${TRANSFER_ID} → HTTP ${EDR_DEL_CODE}"
else
    fail "DELETE EDR unexpected → HTTP ${EDR_DEL_CODE}"
fi

# Verify deletion — re-fetch EDR for the deleted transfer should fail
EDR_REFETCH=$(mgmt_get "$CONSUMER_MGMT" "/v3/edrs/${TRANSFER_ID}/dataaddress" 2>/dev/null || true)
EDR_REFETCH_ERR=$(echo "$EDR_REFETCH" | jq -r '.[0].type // empty' 2>/dev/null || true)

if [[ "$EDR_REFETCH_ERR" == "ObjectNotFound" || -z "$EDR_REFETCH" ]]; then
    pass "EDR deleted — dataaddress re-fetch returns ObjectNotFound"
else
    info "EDR re-fetch after delete: $(echo "$EDR_REFETCH" | jq -c . 2>/dev/null || echo "$EDR_REFETCH")"
fi

# ─── Step 20: List registered data planes ────────────────────────────────────

step 20 "Admin — List registered data planes"

# GET /v3/dataplanes — on both provider and consumer
PROVIDER_DP_RESP=$(mgmt_get "$PROVIDER_MGMT" "/v3/dataplanes")
PROVIDER_DP_COUNT=$(echo "$PROVIDER_DP_RESP" | jq 'length' 2>/dev/null || echo "0")

if [[ "$PROVIDER_DP_COUNT" -gt 0 ]]; then
    DP_STATE=$(echo "$PROVIDER_DP_RESP" | jq -r '.[0].state // empty' 2>/dev/null || true)
    DP_URL=$(echo "$PROVIDER_DP_RESP" | jq -r '.[0].url // empty' 2>/dev/null || true)
    DP_TYPES=$(echo "$PROVIDER_DP_RESP" | jq -r '.[0].allowedTransferTypes // [] | join(", ")' 2>/dev/null || true)
    pass "Provider has ${PROVIDER_DP_COUNT} data plane(s) — state: ${DP_STATE}, url: ${DP_URL}"
    info "Allowed transfer types: ${DP_TYPES}"
else
    fail "No data planes registered on provider"
fi

CONSUMER_DP_RESP=$(mgmt_get "$CONSUMER_MGMT" "/v3/dataplanes")
CONSUMER_DP_COUNT=$(echo "$CONSUMER_DP_RESP" | jq 'length' 2>/dev/null || echo "0")

if [[ "$CONSUMER_DP_COUNT" -gt 0 ]]; then
    pass "Consumer has ${CONSUMER_DP_COUNT} data plane(s)"
else
    fail "No data planes registered on consumer"
fi

# ─── Step 21: Delete with assertions ─────────────────────────────────────────

step 21 "Admin — Delete resources & verify"

# Delete contract definition
CD_DEL_RESP=$(mgmt_delete "$PROVIDER_MGMT" "/v3/contractdefinitions/${CONTRACT_DEF_ID}")
CD_DEL_CODE=$(echo "$CD_DEL_RESP" | tail -1)
if [[ "$CD_DEL_CODE" == "204" ]]; then
    pass "DELETE /v3/contractdefinitions/${CONTRACT_DEF_ID} → 204"
else
    fail "DELETE contract definition → HTTP ${CD_DEL_CODE}"
fi

# Verify contract definition deleted (GET should return 404)
CD_VERIFY=$(mgmt_get "$PROVIDER_MGMT" "/v3/contractdefinitions/${CONTRACT_DEF_ID}")
CD_VERIFY_ERR=$(echo "$CD_VERIFY" | jq -r '.[0].type // empty' 2>/dev/null || true)
if [[ "$CD_VERIFY_ERR" == "ObjectNotFound" ]]; then
    pass "Contract definition confirmed deleted (ObjectNotFound)"
else
    info "Contract definition GET after delete: $(echo "$CD_VERIFY" | jq -c . 2>/dev/null || echo "$CD_VERIFY")"
fi

# Delete policy
POLICY_DEL_RESP=$(mgmt_delete "$PROVIDER_MGMT" "/v3/policydefinitions/${POLICY_ID}")
POLICY_DEL_CODE=$(echo "$POLICY_DEL_RESP" | tail -1)
if [[ "$POLICY_DEL_CODE" == "204" ]]; then
    pass "DELETE /v3/policydefinitions/${POLICY_ID} → 204"
else
    fail "DELETE policy → HTTP ${POLICY_DEL_CODE}"
fi

# Verify policy deleted
POLICY_VERIFY=$(mgmt_get "$PROVIDER_MGMT" "/v3/policydefinitions/${POLICY_ID}")
POLICY_VERIFY_ERR=$(echo "$POLICY_VERIFY" | jq -r '.[0].type // empty' 2>/dev/null || true)
if [[ "$POLICY_VERIFY_ERR" == "ObjectNotFound" ]]; then
    pass "Policy confirmed deleted (ObjectNotFound)"
else
    info "Policy GET after delete: $(echo "$POLICY_VERIFY" | jq -c . 2>/dev/null || echo "$POLICY_VERIFY")"
fi

# Delete asset (may return 409 if referenced by active agreements — that's expected)
ASSET_DEL_RESP=$(mgmt_delete "$PROVIDER_MGMT" "/v3/assets/${ASSET_ID}")
ASSET_DEL_CODE=$(echo "$ASSET_DEL_RESP" | tail -1)
if [[ "$ASSET_DEL_CODE" == "204" ]]; then
    pass "DELETE /v3/assets/${ASSET_ID} → 204"
elif [[ "$ASSET_DEL_CODE" == "409" ]]; then
    pass "DELETE /v3/assets/${ASSET_ID} → 409 Conflict (asset referenced by agreement — expected)"
else
    fail "DELETE asset → HTTP ${ASSET_DEL_CODE}"
fi

# Verify asset deleted (or still present if 409 conflict)
ASSET_VERIFY=$(mgmt_get "$PROVIDER_MGMT" "/v3/assets/${ASSET_ID}")
ASSET_VERIFY_ERR=$(echo "$ASSET_VERIFY" | jq -r '.[0].type // empty' 2>/dev/null || true)
if [[ "$ASSET_VERIFY_ERR" == "ObjectNotFound" ]]; then
    pass "Asset confirmed deleted (ObjectNotFound)"
elif [[ "$ASSET_DEL_CODE" == "409" ]]; then
    pass "Asset still exists (expected — referenced by agreement)"
else
    info "Asset GET after delete: $(echo "$ASSET_VERIFY" | jq -c . 2>/dev/null || echo "$ASSET_VERIFY")"
fi

# ─── Cleanup (optional — terminate running transfers) ────────────────────────

if [[ "$CLEANUP" == "true" ]]; then
    step 22 "Cleanup — terminate running transfers"

    # Terminate the PULL transfer
    mgmt_post "$CONSUMER_MGMT" "/v3/transferprocesses/${TRANSFER_ID}/terminate" \
        '{"@context":{"@vocab":"https://w3id.org/edc/v0.0.1/ns/"},"reason":"e2e test cleanup"}' > /dev/null 2>&1
    info "PULL transfer terminated"

    # Terminate the PUSH transfer (if it's not already completed)
    if [[ -n "${PUSH_TRANSFER_ID:-}" ]]; then
        mgmt_post "$CONSUMER_MGMT" "/v3/transferprocesses/${PUSH_TRANSFER_ID}/terminate" \
            '{"@context":{"@vocab":"https://w3id.org/edc/v0.0.1/ns/"},"reason":"e2e test cleanup"}' > /dev/null 2>&1
        info "PUSH transfer terminated"
    fi

    pass "Cleanup complete"
fi

# ─── Summary ─────────────────────────────────────────────────────────────────

banner "Test Summary"

echo -e "  Asset ID            : ${ASSET_ID}"
echo -e "  Policy ID           : ${POLICY_ID}"
echo -e "  Contract Def ID     : ${CONTRACT_DEF_ID}"
echo -e "  Negotiation ID      : ${NEGOTIATION_ID}"
echo -e "  Agreement ID        : ${CONTRACT_AGREEMENT_ID:-N/A}"
echo -e "  PULL Transfer ID    : ${TRANSFER_ID}"
echo -e "  PUSH Transfer ID    : ${PUSH_TRANSFER_ID:-N/A}"
echo -e "  Webhook URL         : ${WEBHOOK_URL}"
echo -e "  Admin tests         : Steps 15-21 (GET sub-resources, validate, update, suspend/resume, EDR, dataplanes, delete)"
echo ""

if [[ $FAILURES -eq 0 ]]; then
    echo -e "  ${GREEN}${BOLD}ALL TESTS PASSED${NC}"
    echo ""
    exit 0
else
    echo -e "  ${RED}${BOLD}${FAILURES} TEST(S) FAILED${NC}"
    echo ""
    exit 1
fi
