# Signer

On-device iOS app signer. Signs and installs IPAs with your own Apple ID (free or paid),
like iloader/Sideloadly, but running on the iPhone itself through LocalDevVPN + a pairing file.

> [!WARNING]
> **This is a vibecoded project.** Most of the code was written with an AI assistant and has
> only been tested by one person on their own devices. Read the disclaimers below before using it.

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

## Status

- [x] Step 1: project skeleton, Rust core loads in the app, logs flow Rust → Logs tab
- [x] Step 2: Apple ID login (SRP + anisette + 2FA), Keychain-backed storage, auto sign-in on launch
- [x] Step 3: dev portal: certificate (stored key, reuse, revoke prompt), device registration from a pairing file, App ID usage, p12 + wildcard mobileprovision zip export (paid accounts)
- [x] Step 4: signing on device: IPA inspect (name, icon, extensions), custom bundle ID/name (extension IDs rewritten), remove extensions, increased memory limit, App IDs + app groups + profiles via isideload, signed IPA kept and shareable, "Open in Signer" for .ipa files
- [x] Developer Portal browser: App IDs (copy, capabilities, add, delete), certificates (copy, revoke), provisioning profiles (share .mobileprovision), devices (copy UDID, register), app groups, team quota
- [x] Step 5: install on device over LocalDevVPN: lockdown pairing files (10.7.0.1:62078 loopback) and RemotePairing/JIT files (10.7.0.1:49152 → TLS-PSK tunnel → RSD), iloader combined files try lockdown first; device registered before signing; Sign & Install; VPN status + Test Connection
- [x] Customize before signing: custom icon (all sizes generated), name, bundle ID, version/build, Files access, allow all devices, minimum iOS, 120 Hz, Game Mode, increased memory, extended virtual addressing, raw Info.plist editor
- [x] Tweak injection: .dylib / .deb (rootless or rootful; gz/xz/lzma/zstd) / .framework / .zip, with CydiaSubstrate references redirected to the bundled ElleKit
- [x] Step 6: refresh: Refresh All / per-app refresh (re-sign from the kept original IPA with saved settings, tweaks and icon, then reinstall), "Refresh Apps" Shortcuts action, background refresh, notifications
- [x] Step 7: UI: app icon + violet accent, Liquid Glass cards on iOS 26+ (material fallback), setup checklist, Apps summary card with Refresh All, Import drop zone (drag & drop on iPad), status dots + App ID usage bar, real device name over the tunnel
- [x] Sources: AltStore/SideStore sources (add by URL, altdirect link or `signer://source?url=`), browse/search apps, one-tap Get with capabilities from `appPermissions` turned on automatically (increased memory, EVA), update badges + one-tap update that keeps tweaks/icon/settings, background update notifications
- [x] Signs extensionless Mach-O files (e.g. Reynard's `Frameworks/XUL`) via a patched, vendored `apple-codesign-quick` (LGPL-2.1-or-later)
- [x] Anisette server list: SideStore's public list + custom servers, health check with latency, automatic switch to a working server at sign-in
- [x] Entitlement scan: reads the entitlements embedded in the app and its extensions on import and turns on increased memory / EVA automatically
- [x] Keep exact bundle ID (no `.<team ID>` suffix) to replace an app already installed with that ID
- [x] Edit & Re-sign: change a library app's settings, tweaks or icon and re-sign it in place
- [x] Installing without Wi-Fi: guided cellular workaround (Cellular Data off while installing, back on once uploading)
- [x] Background downloads and Download from Link (`signer://install?url=`)
- [x] Full-speed downloads while Signer is open, handed to a background session (HTTP Range) when you leave and taken back when you return; speed + time left; Live Activity in the Dynamic Island and on the Lock Screen
- [x] Reset anisette device data (per server or all)
- [x] Certificate status: checks Apple's OCSP responder and warns when the signing certificate is revoked or expired
- [x] Launch with JIT through [StikDebug](https://github.com/StephenDev0/StikDebug) (`stikdebug://enable-jit`)
- [x] Shortcuts actions: Install from URL, Get Source App, Refresh App, Check for Updates, Update All Apps, Launch with JIT
- [x] Auto-update apps from sources (per app, optional Wi-Fi only), in the foreground and in background refresh
- [x] Sign with your own `.p12` + `.mobileprovision` (development, ad hoc or enterprise) instead of an Apple ID
- [x] Tweak repos: browse Cydia/Sileo repos (zst/xz/bz2/gz), free rootless packages only, dependencies added automatically, warning when a tweak targets another app, "Works in Any App" filter

## License

Signer's own code is under the [MIT License](LICENSE). Vendored and bundled third-party code
keeps its own license (see above).

Uses private Apple developer APIs via isideload. Use at your own risk.
