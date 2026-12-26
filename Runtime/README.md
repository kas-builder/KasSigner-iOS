# KasSigner WebAssembly runtime

The app bundles both runtime packages in `KasSigner/Resources/Web/pkg`:

- `kassee_web`: the existing wallet/synchronization bundle, kept as a checked-in asset.
- `kassee_tx`: the transaction runtime built from `Runtime/kassee`, including covenant builders and verification.

Opening/building the Xcode project uses those checked-in assets. Rebuilding `kassee_tx` is a separate developer step; its source, generated JavaScript/WASM, and matching `bridge.html` hash must travel together.

## Pinned prerequisites

`Runtime/kassee/toolchain-versions.json` is authoritative. This candidate uses Rust/Cargo 1.97.1, Node 24.18.0, wasm-pack 0.15.0, wasm-bindgen CLI 0.2.117, Binaryen wasm-opt 130, and Xcode 26.3 (17C529) for iOS validation. The installed Rust toolchain must already have `wasm32-unknown-unknown`.

Install/configure prerequisites yourself before running the gate. The scripts do not install tools, update lockfiles, download dependencies, flash hardware, or broadcast transactions. Both Cargo lockfiles and the firmware host lockfile are used with `--offline --locked`; populate the required Cargo caches manually on a new development machine before validating. A cache miss fails instead of silently skipping tests. The pinned consensus dependencies are from Rusty Kaspa revision `01b532e8b553523216471682649693af92f0fd16`.

If another wasm-bindgen version is on PATH, the helper also checks wasm-pack's existing versioned cache. An explicit compatible executable can be supplied with `KASSIGNER_WASM_BINDGEN=/path/to/wasm-bindgen`. No tool is installed automatically.

```sh
node scripts/toolchain.mjs --ios
bash Runtime/kassee/build.sh release
bash Runtime/kassee/build.sh release --check
```

The release build uses Rust size optimization/LTO followed by the pinned Binaryen optimizer with explicit feature flags and one optimizer worker. Build paths are remapped, the source epoch is fixed, and custom Rust flags are rejected. All staging and Cargo output stays in ignored project `tmp/`; staging output is retained for inspection. `--check` rebuilds but does not install assets: all three installed files must match byte-for-byte. `dev` builds are for local debugging and do not satisfy the release check.

Before installation, the helper initializes the actual generated WASM, checks every transaction-runtime function called by the bridge, and verifies the cache token against SHA256 of the WASM. The token is the first 16 hexadecimal characters of that hash.

## Complete validation

Follow [release validation](../docs/RELEASE_VALIDATION.md). The runner regenerates the discovery and hardware-signature fixtures in a fresh directory, builds the firmware host from source matching its content manifest, enables the otherwise ignored cross-runtime consensus test, and exercises actual bundled WASM. No previous `tmp/` fixtures or prebuilt signer binary are accepted as proof.

Full logs, command arguments, tool versions, source fingerprint, bundle hash, and pass/fail status are saved in each run's `report.json`. The device/chain acceptance matrix is a separate manual gate; automated success alone is not release approval.
