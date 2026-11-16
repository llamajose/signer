# Signer

On-device iOS app signer. Signs and installs IPAs with your own Apple ID (free or paid),
like iloader/Sideloadly, but running on the iPhone itself through LocalDevVPN + a pairing file.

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

Re-run `build-core.sh` after any change under `core/`, and `xcodegen` after adding or removing Swift files. `PROFILE=dev ./scripts/build-core.sh` builds faster for iteration.

## Testing the sign-in path from the Mac

```sh
cargo run -p signer-core --example signin_smoke -- someone@example.com wrongpassword
```

Runs the same Rust sign-in code the app uses (anisette provisioning + Apple's SRP handshake) with an in-memory store. A fake account should end with `Auth error -20970`.

## Status

- [x] Step 1: project skeleton, Rust core loads in the app, logs flow Rust → Logs tab
- [x] Step 2: Apple ID login (SRP + anisette + 2FA), Keychain-backed storage, auto sign-in on launch
- [ ] Step 3: dev portal (cert, App IDs, profiles)
- [ ] Step 4: signing
- [ ] Step 5: install over LocalDevVPN with a pairing file
- [ ] Step 6: refresh
- [ ] Step 7: full UI

Uses private Apple developer APIs via isideload. Use at your own risk.
