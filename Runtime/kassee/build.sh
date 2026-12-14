#!/bin/bash
# Build and install the Rust transaction runtime bundled by the iOS app.

set -euo pipefail

MODE=${1:-release}
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPOSITORY_ROOT=$(cd "$SCRIPT_DIR/../.." && pwd)
APP_PACKAGE_DIR="$REPOSITORY_ROOT/KasSigner/Resources/Web/pkg"
BRIDGE_FILE="$REPOSITORY_ROOT/KasSigner/Resources/Web/bridge.html"
CHECK_ONLY=${2:-}
if [ -n "$CHECK_ONLY" ] && [ "$CHECK_ONLY" != "--check" ]; then
    echo "Usage: $0 [release|dev] [--check]" >&2
    exit 2
fi
# Keep generated artifacts inside the project and preserve them for inspection.
mkdir -p "$REPOSITORY_ROOT/tmp/runtime-builds"
STAGING_DIR=$(mktemp -d "$REPOSITORY_ROOT/tmp/runtime-builds/run.XXXXXX")
node "$REPOSITORY_ROOT/scripts/toolchain.mjs"
BINDGEN_BIN=$(node "$REPOSITORY_ROOT/scripts/toolchain.mjs" --bindgen)
case "$BINDGEN_BIN" in
    */*) export PATH="$(dirname "$BINDGEN_BIN"):$PATH" ;;
esac
if [ -n "${RUSTFLAGS:-}" ] || [ -n "${CARGO_ENCODED_RUSTFLAGS:-}" ]; then
    echo "Unset custom Rust flags for the pinned runtime build." >&2
    exit 1
fi
export WASM_PACK_NO_CHECK_FOR_UPDATES=1
export CARGO_NET_OFFLINE=true
export CARGO_INCREMENTAL=0
export CARGO_TARGET_DIR="${CARGO_TARGET_DIR:-$REPOSITORY_ROOT/tmp/runtime-target}"
export SOURCE_DATE_EPOCH=$(node -p 'require(process.argv[1]).sourceDateEpoch' "$SCRIPT_DIR/toolchain-versions.json")
export RUSTFLAGS="--remap-path-prefix=$REPOSITORY_ROOT=. --remap-path-prefix=${CARGO_HOME:-$HOME/.cargo}=/cargo --remap-path-prefix=$CARGO_TARGET_DIR=/target"
unset RUSTC_WRAPPER RUSTC_WORKSPACE_WRAPPER

case "$MODE" in
    release)
        PROFILE_FLAG=--release
        ;;
    dev)
        PROFILE_FLAG=--dev
        ;;
    *)
        echo "Usage: $0 [release|dev]" >&2
        exit 2
        ;;
esac

echo "Building KasSigner transaction runtime ($MODE)..."

cd "$SCRIPT_DIR"
wasm-pack build \
    --target web \
    --mode no-install \
    --no-opt \
    "$PROFILE_FLAG" \
    --out-dir "$STAGING_DIR/generated" \
    --out-name kassee_web \
    -- \
    --locked --offline

# The Rust crate's historical package name is kassee_web. The iOS bridge loads
# this newer transaction build separately as kassee_tx, so adjust only the
# generated default WASM filename while staging the output.
sed "s/new URL('kassee_web_bg.wasm'/new URL('kassee_tx_bg.wasm'/" \
    "$STAGING_DIR/generated/kassee_web.js" \
    > "$STAGING_DIR/kassee_tx.js"
if [ "$MODE" = "release" ]; then
    BINARYEN_CORES=1 wasm-opt -Oz --mvp-features \
        --enable-mutable-globals --enable-reference-types --enable-multivalue \
        --enable-bulk-memory --enable-sign-ext --enable-nontrapping-float-to-int \
        "$STAGING_DIR/generated/kassee_web_bg.wasm" -o "$STAGING_DIR/kassee_tx_bg.wasm"
else
    cp "$STAGING_DIR/generated/kassee_web_bg.wasm" "$STAGING_DIR/kassee_tx_bg.wasm"
fi

node --check "$STAGING_DIR/kassee_tx.js"

for REQUIRED_EXPORT in \
    inspect_external_vault_pending \
    inspect_external_root_terminal \
    external_transaction_is_accepted \
    verify_external_time_locked_terminal_on_node \
    verify_external_pending_terminal_on_node \
    verify_external_root_terminal_on_node \
    vault_transaction_policy \
    pskt_prepare_vault_signing \
    derive_vault_signing_public_key \
    create_send_pskb_with_utxos \
    create_protected_vault_funding_pskb_with_utxos \
    create_versioned_vault_funding_pskb_with_utxos \
    derive_protected_vault_versioned \
    derive_protected_vault_pending_versioned \
    derive_time_locked_destination_versioned \
    create_time_locked_claim_pskb_versioned \
    create_protected_vault_versioned_spend_pskb \
    create_protected_vault_versioned_pending_spend_pskb \
    create_time_locked_claim_pskb \
    create_protected_vault_approved_spend_pskb \
    create_protected_vault_v2_spend_pskb \
    create_protected_vault_v2_pending_spend_pskb \
    derive_protected_vault_pending_with_recovery \
    sign_testnet10_vault_v2_pskb \
    sign_testnet10_time_locked_claim_pskb \
    pskt_summary \
    pskt_relay_to_kspt_v2 \
    pskt_merge_signed_kspt_v2 \
    pskt_verify_standard_signatures \
    pskt_verify_protected_vault_approved_signature \
    pskt_finalize_to_kspt \
    pskt_finalize_and_broadcast \
    broadcast_signed
do
    if ! grep -Fq "export function $REQUIRED_EXPORT" \
        "$STAGING_DIR/kassee_tx.js"
    then
        echo "Missing required transaction export: $REQUIRED_EXPORT" >&2
        exit 1
    fi
done

TRANSACTION_VERSION=$(shasum -a 256 "$STAGING_DIR/kassee_tx_bg.wasm" | awk '{print substr($1, 1, 16)}')
VERSION_LINE_COUNT=$(grep -Ec 'const transactionRuntimeVersion = "[0-9a-f]+";' "$BRIDGE_FILE")

if [ "$VERSION_LINE_COUNT" -ne 1 ]; then
    echo "Expected exactly one transactionRuntimeVersion in $BRIDGE_FILE" >&2
    exit 1
fi

sed -E \
    "s/const transactionRuntimeVersion = \"[0-9a-f]+\";/const transactionRuntimeVersion = \"$TRANSACTION_VERSION\";/" \
    "$BRIDGE_FILE" \
    > "$STAGING_DIR/bridge.html"

node "$REPOSITORY_ROOT/scripts/verify-runtime.mjs" "$STAGING_DIR/kassee_tx.js" "$STAGING_DIR/bridge.html"
if [ "$CHECK_ONLY" = "--check" ]; then
    cmp "$STAGING_DIR/kassee_tx.js" "$APP_PACKAGE_DIR/kassee_tx.js"
    cmp "$STAGING_DIR/kassee_tx_bg.wasm" "$APP_PACKAGE_DIR/kassee_tx_bg.wasm"
    cmp "$STAGING_DIR/bridge.html" "$BRIDGE_FILE"
    echo "PASS: bundled runtime exactly matches the pinned source rebuild. Artifacts: $STAGING_DIR"
    exit 0
fi

install -m 0644 "$STAGING_DIR/kassee_tx.js" \
    "$APP_PACKAGE_DIR/kassee_tx.js"
install -m 0644 "$STAGING_DIR/kassee_tx_bg.wasm" \
    "$APP_PACKAGE_DIR/kassee_tx_bg.wasm"
install -m 0644 "$STAGING_DIR/bridge.html" "$BRIDGE_FILE"

echo "Installed kassee_tx runtime version $TRANSACTION_VERSION into the iOS app."
