# Vendored crates

Both crates are copied from crates.io and patched. Each folder keeps its original license.

## isideload 0.5.2 (MIT, nab138)

Source: https://github.com/nab138/isideload. Changed files:

- `src/sideload/bundle.rs`: app extensions in `Extensions/` (ExtensionKit) are found and signed.
- `src/sideload/cert_identity.rs`: `CertificateIdentity::existing` finds the certificate that
  matches the stored private key without requesting a new one.
- `src/sideload/sideloader.rs`: options to keep the exact bundle ID (no team suffix) and to keep
  the bundle ID in Info.plist.

## apple-codesign-quick 0.1.0 (LGPL-2.1-or-later, Dadoum)

Source: https://github.com/Dadoum/apple-crates. Changed files:

- `src/bundle.rs`: Mach-O files without a file extension (for example `Frameworks/XUL`) are
  detected and signed.

The full source of this modified copy is in `vendor/apple-codesign-quick/`, so the library can be
changed and rebuilt into Signer under the terms of the LGPL.
