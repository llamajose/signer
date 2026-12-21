# Signer

Sign and install IPAs right on your iPhone or iPad, with your own Apple ID (free or paid) or a `.p12`. No computer after setup.

> [!WARNING]
> **Vibecoded project.** Most of the code was written with an AI assistant and tested by one person on their own devices. Use a secondary Apple ID and read the [disclaimers](#disclaimers).

## Features

- Sign with an Apple ID or your own `.p12` + `.mobileprovision`
- Customize before signing: name, icon, bundle ID, version, 120 Hz, increased memory, Info.plist edits
- Tweaks (`.dylib`, `.deb`, `.framework`) with bundled ElleKit, and a Cydia/Sileo repo browser
- AltStore/SideStore sources with auto-update; import your list from Feather, KSign or ESign
- One-tap SideStore and LiveContainer setup
- Send your pairing file to SideStore, StikDebug and other apps
- Auto-refresh before apps expire, Shortcuts actions, JIT through StikDebug
- Share an IPA or link to Signer from any app
- Light/dark mode and theme colors
- Report a Problem with redacted diagnostics

## Install

1. Download `Signer-x.y.z-unsigned.ipa` from [Releases](https://github.com/llamajose/signer/releases/latest).
2. Sideload it once with SideStore, AltStore, Sideloadly or iloader (iOS 17+).
3. Open Signer › **Settings** and sign in with your Apple ID.
4. Set up a **Connection** (see below).
5. Add a **Pairing File** (see below).
6. Import an IPA on the **Import** tab and tap **Sign & Install**.

## Getting a pairing file

Signer needs your device's pairing file to install apps. Pick one way:

- **On the device (iOS 27+):** Settings › Pairing File › **Create on This iPhone**, then iOS Settings › Privacy & Security › Developer Mode › **Pair with Signer**.
- **From [iloader](https://github.com/nab138/iloader/releases/latest)** on a Mac, Windows or Linux computer:
  1. Plug in your iPhone and open iloader.
  2. Go to **Manage Pairing File** › **Advanced: Export Pairing File** and save it.
  3. AirDrop it to your iPhone or put it in Files.
  4. In Signer: Settings › Pairing File › **Import Pairing File**.
- **From StikDebug or another tool:** export the file there, then import it in Signer.

Keep it private: anyone with it can install apps on your device.

## Connection

iOS only lets Signer talk to the device's install service through a VPN loopback. The free option:

1. Install [WireGuard](https://apps.apple.com/app/id1441195209).
2. In Signer: Settings › Connection › **WireGuard (built-in)** › Set Up WireGuard, and share the tunnel to WireGuard.
3. Turn the tunnel on in WireGuard.

Proxy apps that loop `10.7.0.1` back (see Settings › Connection) and LocalDevVPN (pulled from the App Store in December 2026, still works if you have it) also work. iOS runs one VPN at a time.

## FAQ

- **Free or paid Apple ID?** Both work. Free accounts: apps last 7 days, 3 apps at a time, 10 new App IDs a week. Paid: apps last a year.
- **Apps expire?** Signer refreshes them in the background (or with the Shortcuts action) before they do.
- **More than 3 apps on a free account?** Use LiveContainer: it runs any number of apps in one slot.
- **Something broke?** Settings › Report a Problem, then open a GitHub issue with the diagnostics file.

## Credits

- [isideload](https://github.com/nab138/isideload) (MIT): Apple ID auth, developer portal, signing, install
- [idevice](https://github.com/jkcoxson/idevice) (MIT): device communication, RemotePairing tunnel
- [ElleKit](https://github.com/evelyneee/ellekit) (BSD-3-Clause): bundled as `core/assets/libellekit.dylib`
  (built by `scripts/build-ellekit.sh`); license in `core/assets/ELLEKIT-LICENSE.txt`
- [apple-codesign-quick](https://github.com/Dadoum/apple-crates) (LGPL-2.1-or-later): bundle code signing
- [iloader](https://github.com/nab138/iloader) (MIT): the list of apps that read a pairing file and where (`app/Signer/Core/PairingApps.swift`)

isideload and apple-codesign-quick are vendored under `vendor/` with small patches; see
[`vendor/README.md`](vendor/README.md) for what changed. Their licenses are in each folder.

## Disclaimers

- Not affiliated with Apple. Uses the same private Apple endpoints Xcode does; Apple can change or block them, and using them may go against Apple's terms.
- Your Apple ID password stays in your device's Keychain and is sent only to Apple. Sign-in uses an anisette server (default `ani.iloader.app`), which never sees your password.
- Apple limits development certificates. Signer asks before revoking one; revoking breaks every app signed with it.
- Only sideload apps you have the right to use. No pirated or malicious apps.
- No warranty: provided as-is.

## License

[MIT](LICENSE). Bundled third-party code keeps its own license. Developer notes: [docs/DEVELOPMENT.md](docs/DEVELOPMENT.md).
