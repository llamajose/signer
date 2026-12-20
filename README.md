# Signer

On-device iOS app signer. Signs and installs IPAs with your own Apple ID (free or paid),
like iloader/Sideloadly, but running on the iPhone itself with a pairing file and a 10.7.0.1 loopback.

> [!WARNING]
> **This is a vibecoded project.** Most of the code was written with an AI assistant and has
> only been tested by one person on their own devices. Read the disclaimers below before using it.

## Features

- Sign and install IPAs on the iPhone itself, with an Apple ID (free or paid) or your own `.p12` + `.mobileprovision`
- Customize before signing: name, icon, bundle ID, version, 120 Hz, increased memory, Info.plist edits
- Tweak injection (`.dylib`, `.deb`, `.framework`) with bundled ElleKit, plus a Cydia/Sileo repo browser
- AltStore/SideStore sources with one-tap installs and auto-update; import your source list from Feather, KSign, ESign or any list of links
- Share an IPA or source link to Signer from any app
- One-tap SideStore and LiveContainer setup, sending the pairing file to SideStore, StikDebug and other apps, and opening IPAs in LiveContainer
- Refresh apps before they expire, in the foreground or in the background
- Certificate check that warns when your signing certificate is revoked or expired
- Shortcuts actions and Launch with JIT through StikDebug
- Developer portal browser for App IDs, certificates, profiles and devices
- No LocalDevVPN needed: built-in loopback through the free WireGuard app, plus on-device pairing on iOS 27

## Tweak injection

Tweaks are copied into `<App>.app/Frameworks/`, a `LC_LOAD_DYLIB` is added to the main executable
(in the existing header padding, so nothing else moves), and any reference to CydiaSubstrate /
libsubstrate / libsubstitute is redirected to the bundled [ElleKit](https://github.com/evelyneee/ellekit).
Objective-C hooks work without a jailbreak; tweaks that patch C functions usually need JIT.
App Store IPAs must be decrypted first. `tools/test-tweak/build.sh` builds a small test tweak (`.dylib`
and rootless `.deb`) that shows an alert when it loads.

## Third-party code

- [isideload](https://github.com/nab138/isideload) (MIT): Apple ID auth, developer portal, signing, install
- [idevice](https://github.com/jkcoxson/idevice) (MIT): device communication, RemotePairing tunnel
- [ElleKit](https://github.com/evelyneee/ellekit) (BSD-3-Clause): bundled as `core/assets/libellekit.dylib`
  (built by `scripts/build-ellekit.sh`); license in `core/assets/ELLEKIT-LICENSE.txt`
- [apple-codesign-quick](https://github.com/Dadoum/apple-crates) (LGPL-2.1-or-later): bundle code signing
- [iloader](https://github.com/nab138/iloader) (MIT): the list of apps that read a pairing file and where (`app/Signer/Core/PairingApps.swift`)

isideload and apple-codesign-quick are vendored under `vendor/` with small patches; see
[`vendor/README.md`](vendor/README.md) for what changed. Their licenses are in each folder.

## Disclaimers

- **Not affiliated with Apple.** Signer is not made, endorsed or supported by Apple. "Apple",
  "iPhone", "Xcode" and related names are Apple's trademarks.
- **Uses private Apple APIs.** Sign-in and the developer portal go through the same private
  endpoints Xcode uses (via [isideload](https://github.com/nab138/isideload)). Apple can change or
  block them at any time, and using them may go against Apple's terms. You use this at your own risk.
- **Your Apple ID.** Your email and password are stored only in this device's Keychain and are sent
  only to Apple. A secondary Apple ID is still strongly recommended. Apple can lock or flag
  accounts for unusual sign-in activity.
- **Third-party anisette servers.** Sign-in needs anisette data from a remote server
  (default: `ani.iloader.app`). That server sees your device's anisette requests, not your password.
  You can point the app at your own server.
- **Certificates.** Apple limits how many development certificates an account can have. If the
  limit is hit, Signer asks before revoking anything. Revoking a certificate immediately breaks
  every app signed with it, including apps from Xcode or other sideloaders.
- **p12 + mobileprovision export only works with a paid Apple Developer Program account.** Free
  accounts can't create the wildcard App ID it needs, and free certificates expire every 7 days.
  Anyone with the exported zip can sign apps as your team, so keep it private.
- **Only sideload apps you have the right to use.** Don't use this to distribute pirated or
  malicious apps.
- **No warranty.** Provided as-is. The authors aren't responsible for lost data, revoked
  certificates, locked accounts, or anything else that happens from using it.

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

## License

Signer's own code is under the [MIT License](LICENSE). Vendored and bundled third-party code
keeps its own license (see above).

Uses private Apple developer APIs via isideload. Use at your own risk.
