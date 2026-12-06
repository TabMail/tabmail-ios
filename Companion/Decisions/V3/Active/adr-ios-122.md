## ADR-IOS-122: IMAP Push Credentials Are Sealed to the Push Proxy's Public Key; the App Carries No Key That Opens Them

**Status:** Active (2026-11-27; amended 2026-12-03: the `v4:` envelope with the hybrid post-quantum X-Wing KEM
replaces `v3:` before `v3:` reaches a release). Replaces the legacy `v2:` envelope, sealed with a symmetric key
shared by the app and the proxy, that `IMAPCredCrypto` used since the unified subscribe.

**Context:** For an IMAP account with push on, the app (and the notification service extension's silent
reconnect) sends the account's IMAP credentials, once per subscribe, through the push worker to the IMAP
push proxy, which logs in and watches the inbox. They travelled in the legacy `v2:` envelope, whose key
both ends held. With a key pair, the standard construction for sealing to one recipient, the sender needs
only the public key and only the recipient holds the key that opens.

**Decision:**
1. **HPKE base mode (RFC 9180) to the proxy's public key.** Suite: the X-Wing KEM
   (draft-connolly-cfrg-xwing-kem-06: ML-KEM-768 combined with X25519; HPKE KEM id 0x647a), HKDF-SHA256,
   AES-256-GCM: CryptoKit's `HPKE.Ciphersuite.XWingMLKEM768X25519_SHA256_AES_GCM_256`, one seal per
   envelope. Only the proxy holds the private key; the app holds the public key, which is not a secret,
   so nothing in the app opens an envelope. An envelope recorded today stays closed as long as either
   ML-KEM-768 or X25519 holds, so a later quantum computer alone does not open it.
2. **Envelope `v4:`** = `"v4:" + base64(keyId[8] ‖ enc[1120] ‖ ciphertext ‖ tag[16])`, standard base64
   with padding.
   - `keyId` = the first 8 bytes of SHA-256 over the raw 1216-byte X-Wing public key (the ML-KEM-768
     public key, 1184 bytes, ‖ the X25519 public key, 32; `IMAPCredCrypto.keyId(of:)`), derived, never
     configured. The HPKE info is `"tabmail-imap-subscribe-v4" ‖ 0x00 ‖ keyId` (`envelopeInfo(keyId:)`),
     which binds it; the proxy picks its key by it while it holds two.
   - `enc` = the 1120-byte X-Wing encapsulated key (the ML-KEM-768 ciphertext, 1088 bytes, ‖ an X25519
     ephemeral public key, 32).
   - The authenticated data is the unchanged subscribe context (`IMAPSubscribeContext.credentialContext()`,
     whose leading label stays `tabmail-imap-subscribe-v2`: it names the context format, not the envelope).
     The envelope stays bound to user, device, account, device token, sandbox flag and NSE capability.
   - The plaintext is the credential JSON (`IMAPCredPayload`).
   - `IMAPSubscribeContext.requestBody` refuses any envelope that is not `v4:`.
3. **One key, shipped in the app.** `IMAPCredCrypto.proxyPublicKey` (raw X-Wing, 1216 bytes, base64) in
   `Shared/Crypto/`,
   used by the app and the extension. Every build uses it, Debug included, because the app always talks
   to the prod push worker and proxy. It is not fetched from the push worker, so the recipient is fixed
   when the app is built.
4. **The legacy envelope's symmetric key leaves the app and its build template.** No symmetric path is
   left in the app, and there is no fallback to it.
5. **Rotation = an app release.** A new key pair goes to the proxy first, which then holds the new key
   and the previous one; an app release ships the new public key; the proxy drops the previous key only
   once clients have moved.

**Order:** the proxy that opens `v4:` and a push worker that forwards it are live before an app build
that seals `v4:` reaches anyone (TestFlight included). The server side keeps accepting the old `v2:`
envelope for a period after the release, so builds that are not yet updated keep working.

**Amendment (2026-12-03): `v4:` replaces `v3:`.** The first design sealed `v3:` with DHKEM(X25519) and
ChaCha20-Poly1305 to an X25519 key. Before any release sealed it (only a TestFlight build did),
the envelope moved to the hybrid X-Wing suite, because these are long-lived IMAP passwords that pass
through the push worker, and an envelope recorded now could otherwise be opened later by a quantum
computer. The proxy's key pair is a 32-byte X-Wing seed. One key type at a time:
the app seals only `v4:`, and nothing seals `v3:` any more. The layout above is the one the proxy's
opener reads, byte for byte. `proxyPublicKey` holds the production key (key id `8df8270fdcb94a99`); until that key pair existed it was empty and `shippedProxyKeySeals` failed, so no build could seal before then. The test pins the key's decoded length (1216 bytes) and its key id. A
hand-built ML-KEM-1024 + P-384 construction was rejected for the reason the first design rejected a
hand-built ECDH + AES: HPKE is the standard and the platform ships X-Wing as its post-quantum suite.

**Consequences:** No key in the app can open a credential envelope. A build made before the key pair
existed cannot seal, and an app with an old public key stops working with the proxy once it drops that
key: hence the order above. `IMAPAuthorityCredentialTests` pins the layout against an envelope made the
same way that the proxy's own tests open, checks CryptoKit's X-Wing against the draft's vectors (the
same file the proxy's tests read), checks the shipped key seals, and fences the removed key out of
each target's sources (C included), headers, plists and entitlements and the template. Tests bind the task-local
`IMAPCredCrypto.sealingKey` to a synthetic key, so the app's and the extension's real subscribe paths
are opened end to end with the fields each request carries; `shippedProxyKeySeals` is the one test that
reads the shipped key.
