# Vendored crates

Both crates are copied from crates.io and patched. Each folder keeps its original license.

## isideload 0.5.2 (MIT, nab138)

Source: https://github.com/nab138/isideload. Changed files:

- `src/sideload/bundle.rs`: app extensions in `Extensions/` (ExtensionKit) are found and signed.
- `src/sideload/cert_identity.rs`: `CertificateIdentity::existing` finds the certificate that
  matches the stored private key without requesting a new one.
- `src/sideload/sideloader.rs`: options to keep the exact bundle ID (no team suffix), to keep
  the bundle ID in Info.plist, and to skip the App Group.
- `src/sideload/sign.rs`: optional removal of App Group and iCloud entitlements before signing.
- `src/anisette/mod.rs`, `src/auth/grandslam.rs`: sign-in names its app and sends a serial number, from
  upstream 629759e, 476ca11, d5c6e65 and be83b0a (Apple errors -20970 and -29004 since 2026-12-25).

## apple-codesign-quick 0.1.0 (LGPL-2.1-or-later, Dadoum)

Source: https://github.com/Dadoum/apple-crates. Changed files:

- `src/bundle.rs`: Mach-O files without a file extension (for example `Frameworks/XUL`) are
  detected and signed.
- `src/bundle.rs`: files in plain subfolders of `Frameworks/`, `PlugIns/` and `Extensions/` are
  included in the signature. iOS rejected apps like Reynard without them (0xe8008017).

The full source of this modified copy is in `vendor/apple-codesign-quick/`, so the library can be
changed and rebuilt into Signer under the terms of the LGPL.
