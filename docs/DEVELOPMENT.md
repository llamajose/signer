# Developing Signer

## Layout

| Path | What |
|---|---|
| `core/` | Rust core (`signer_core`): wraps [isideload](https://github.com/nab138/isideload) for Apple ID auth, dev portal, signing and install. Exposed to Swift via UniFFI. |
| `tools/uniffi-bindgen/` | Pinned UniFFI bindgen used by the build script. |
| `scripts/build-core.sh` | Builds the core for device + simulator, generates Swift bindings, packages `SignerCore.xcframework`. |
| `app/` | SwiftUI app. Xcode project is generated from `app/project.yml` with XcodeGen. |

## Build

Requires Xcode, Rust (`rustup`), and XcodeGen (`brew install xcodegen`).

```sh
./scripts/build-core.sh        # Rust → app/Frameworks/SignerCore.xcframework + Swift bindings
cd app && xcodegen             # generates Signer.xcodeproj
open Signer.xcodeproj
```

`app/project.yml` sets `DEVELOPMENT_TEAM` to the author's team. Change it to your own team ID
(Xcode → Settings → Accounts) before building.

Re-run `build-core.sh` after any change under `core/`, and `xcodegen` after adding or removing Swift files. `PROFILE=dev ./scripts/build-core.sh` builds faster for iteration.

## Testing the sign-in path from the Mac

```sh
cargo run -p signer-core --example signin_smoke -- someone@example.com wrongpassword
```

```sh
cargo run -p signer-core --example inspect -- ~/Downloads/*.ipa
SIGNER_TEST_IPA=path/to/app.ipa cargo test -p signer-core --lib -- --ignored
```

The first prints what Signer reads from IPAs; the second runs extract → bundle-ID/name edits → repackage on a real IPA (no signing).

The sign-in smoke test runs the same Rust sign-in code the app uses (anisette provisioning + Apple's SRP handshake) with an in-memory store. A fake account should end with `Auth error -20970`.

## Tweak injection

Tweaks are copied into `<App>.app/Frameworks/`, a `LC_LOAD_DYLIB` is added to the main executable
(in the existing header padding, so nothing else moves), and any reference to CydiaSubstrate /
libsubstrate / libsubstitute is redirected to the bundled [ElleKit](https://github.com/evelyneee/ellekit).
Objective-C hooks work without a jailbreak; tweaks that patch C functions usually need JIT.
App Store IPAs must be decrypted first. `tools/test-tweak/build.sh` builds a small test tweak (`.dylib`
and rootless `.deb`) that shows an alert when it loads.

## Benchmarks and device checks

- `cargo run --release --example install_bench -- …`: times packaging and the IPA vs. folder install over USB.
- `cargo run --release --example documents_test -- <UDID> <bundle id>…`: checks writing into other apps' Documents without touching their files.
- `cargo run --release --example list_documents -- <UDID> <bundle id> [path]`: lists or reads an app's Documents.
- `cargo run --release --example send_pairing -- <UDID> <bundle id> <file> <path> [--remove <path>]…`: puts a pairing file into an app the way Send to Apps does.

## Diagnostics

Signer writes its log to `Library/Application Support/logs/signer.log` (about 2 MB) and its last crash report to `logs/last-crash.json`. Over USB:

```sh
xcrun devicectl device copy from --device <UDID> --domain-type appDataContainer \
  --domain-identifier com.llamajose.signer \
  --source "Library/Application Support/logs/signer.log" --destination signer.log
```
