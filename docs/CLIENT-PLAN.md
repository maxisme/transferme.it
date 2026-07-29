# CLIENT PLAN — TransferKit + TransferMeIt (macOS)

Self-contained spec for the Swift client in `client/`. Two builders work in
parallel: **kit** owns `Sources/TransferKit` + `Tests/TransferKitTests`;
**app** owns `Sources/TransferMeIt`. Neither touches the other's directory.
`client/Package.swift` already exists — do not change it.

## Ground rules

- Swift 6, strict concurrency (the 6.0 tools default). Everything crossing an
  actor boundary is `Sendable`.
- **Zero third-party dependencies.** CryptoKit, Foundation, Security,
  SwiftUI, Observation only.
- macOS 15 floor. No `#available` for anything newer.
- Swift Testing (`@Test`, `#expect`), not XCTest.
- Simplicity: no protocols with one conformer, no speculative layers.
- v1 conscious cuts: no compression (header carries a flag for later), files
  only (no folders), no background URLSession (needs an app bundle), no
  UNUserNotifications (same reason), no P2P. Do not implement these.

## The server API (already built; mirrors docs/BUILD-PLAN.md)

Base URL default `http://localhost:8080`. JSON. Binary values are base64
strings; auth token is base64url, sent as `Authorization: Bearer <token>`.
Errors: `{"error":"snake_code","message":"..."}` with 4xx/5xx.

- `POST /v1/devices` `{seal_pubkey, platform:"macos", app_version}` →
  `{device_id, auth_token}` (no auth; token shown once)
- `POST /v1/codes` `{kind:"rotating"}` → `{code, kind, expires_at}` —
  codes look like `acid-baker-cabin`
- `POST /v1/transfers` `{recipient_code, ciphertext_size, ciphertext_sha256}`
  → `{transfer_id, recipient_seal_pubkey, sas, expires_at,
     upload:{url, method:"PUT", headers:{...}, expires_at}}`
- `POST /v1/transfers/{id}/complete` `{sealed_header}` → `{status:"ready"}`
- `GET /v1/transfers/inbox` → `{transfers:[{transfer_id, ciphertext_size,
  created_at, expires_at}]}`
- `POST /v1/transfers/{id}/accept` → `{sealed_header, ciphertext_sha256,
  ciphertext_size, sas, download:{url, expires_at}}`
- `POST /v1/transfers/{id}/ack` / `.../decline` → `{status}`
- `GET /v1/ws` — websocket; server sends
  `{"type":"transfer.offered"|"transfer.completed"|"transfer.declined","transfer_id":"..."}`

## Wire format v1 (kit) — must match EXACTLY, tests pin it

Sealing is Mac→Mac; the server never sees plaintext or keys.

**Body** (this is the uploaded object, and what `ciphertext_sha256` covers):
- fileKey = 32 random bytes (`SymmetricKey(size: .bits256)`).
- Plaintext is read in 1 MiB chunks. Per chunk `i` (0-based):
  nonce = 12 bytes, all zero except bytes 4..11 = UInt64 big-endian `i`;
  the FINAL chunk additionally sets byte 0 = 0x80.
  `ChaChaPoly.seal(chunk, using: fileKey, nonce:)`, empty AAD.
- Frame on disk: `UInt32 BE length of (ciphertext+tag)` then ciphertext+tag.
  Nonce is NOT written (reconstructed from the counter).
- Empty input = one final frame of 0 plaintext bytes.
- Opening: reconstruct nonce per counter; any decrypt failure →
  `.tampered`; EOF before a final-flagged chunk decrypted → `.truncated`;
  trailing bytes after the final chunk → `.tampered`.

**Header** (goes to the server as `sealed_header`, b64):
- headerJSON (JSONEncoder, no special config):
  `{"v":1,"key":"<b64 fileKey>","name":"<filename>","size":<plaintext bytes>,
    "mtime":<unix seconds Int>,"z":false}`
- HPKE with preset ciphersuite `Curve25519_SHA256_ChachaPoly`, mode base,
  info = `Data("transfermeit/v1/header".utf8)`.
- `sealed_header = sender.encapsulatedKey (32 bytes) || sender.seal(headerJSON)`.
- Open: split at 32 bytes, `HPKE.Recipient(privateKey:ciphersuite:info:encapsulatedKey:)`,
  `.open`.

**SAS** is computed by the server and only displayed by clients.

## TransferKit — files and public API (kit builder)

```
Sources/TransferKit/
  Errors.swift        public enum TransferKitError: Error, Equatable
                        { truncated, tampered, badHeader, badResponse,
                          server(code: String, status: Int), keychain(OSStatus) }
  SealedStream.swift  public enum SealedStream {
                        public struct BodyResult: Sendable { fileKey: Data,
                          ciphertextSHA256: Data, ciphertextSize: Int64,
                          plaintextSize: Int64 }
                        static func sealBody(input: URL, output: URL) throws -> BodyResult
                        static func sealHeader(fileKey: Data, name: String,
                          plaintextSize: Int64, mtime: Date,
                          recipientPublicKey: Data) throws -> Data
                        public struct Header: Sendable { fileKey: Data,
                          name: String, size: Int64, mtime: Date }
                        static func openHeader(_ sealed: Data,
                          privateKey: Curve25519.KeyAgreement.PrivateKey) throws -> Header
                        static func openBody(input: URL, fileKey: Data,
                          output: URL) throws
                      }
                      Streaming FileHandle loops; ≤ a few MiB resident
                      regardless of file size; SHA-256 computed incrementally
                      while writing frames.
  KeyStore.swift      public struct KeyStore: Sendable — Keychain generic
                      passwords, service "org.transfermeit.client":
                      authToken: Data?, sealPrivateKey:
                      Curve25519.KeyAgreement.PrivateKey? (raw repr),
                      deviceID: String?; save/load/delete; throws
                      .keychain(status). Simple synchronous Security calls.
  Models.swift        Codable DTOs for every endpoint above, all Sendable,
                      explicit CodingKeys for snake_case fields.
  APIClient.swift     public actor APIClient { init(baseURL: URL, token: Data?) }
                      one async func per endpoint; upload(file:to:headers:)
                      does PUT via URLSession.shared.upload(for:fromFile:);
                      download(from:) → temp URL. Non-2xx → decode error
                      body → .server(code:status:). No retries in v1.
  RealtimeClient.swift public actor RealtimeClient — URLSessionWebSocketTask,
                      Bearer header; `public func events() -> AsyncStream<Event>`
                      where Event is `.message(type: String, transferID: String)`
                      or `.reconnected`; reconnect forever with 1→30 s
                      backoff + jitter, emitting .reconnected after each
                      successful re-dial.
  Sender.swift        public actor Sender — send(file: URL, toCode: String,
                      api: APIClient) async throws -> (transferID: String, sas: String):
                      sealBody to temp → createTransfer(size, sha b64) →
                      sealHeader(with returned recipient_seal_pubkey) →
                      upload PUT with returned headers → complete →
                      delete temp. Temp files under
                      FileManager.temporaryDirectory.
  Receiver.swift      public actor Receiver — receive(transferID: String,
                      api: APIClient, privateKey:, saveInto dir: URL)
                      async throws -> (savedTo: URL, sas: String):
                      accept → download → verify SHA-256 of downloaded file
                      equals ciphertext_sha256 (else .tampered) →
                      openHeader → openBody to temp → atomic move to
                      dir/name (append " 2", " 3"… on collision) → ack.
```

## TransferKitTests (kit builder) — the ONLY tests in the monorepo

These exist because they pin the wire format that two codebases must agree
on — nothing else gets a test. One file, through the public API only:
round-trip (empty file, exactly 1 MiB, 2.5 MiB); flipped bit in body →
tampered; dropped last frame → truncated; wrong recipient key → header
fails to open. `swift test` in `client/` must pass — that is your
acceptance gate. No network, no Keychain, no other test files, no app
tests. Comments only where a constraint is genuinely non-obvious (e.g. the
final-chunk nonce flag).

## TransferMeIt app (app builder) — files

```
Sources/TransferMeIt/
  TransferMeItApp.swift  @main App: MenuBarExtra("Transfer Me It",
                         systemImage: "paperplane.circle.fill"),
                         .menuBarExtraStyle(.window); Settings scene with
                         SettingsView.
  AppModel.swift         @MainActor @Observable final class AppModel.
                         State: deviceReady, code: String?, codeExpiresAt: Date?,
                         inbox: [InboxItem], sendProgress: Double?,
                         lastSAS: String?, banner: String? (one-line status/
                         error), serverURL (UserDefaults-backed).
                         On start: KeyStore has token? else register (new
                         Curve25519 key + POST /v1/devices, persist);
                         connect RealtimeClient; task consuming events:
                         .offered/.reconnected → refresh inbox; issueCode();
                         send(url:to:); accept(item:) — saves into
                         ~/Downloads; decline(item:).
                         All TransferKit calls wrapped: set banner on error.
  ContentView.swift      The panel: your code as Text(.title,
                         .monospaced) + textSelection, countdown
                         Text(codeExpiresAt!, style: .timer), "New code"
                         Button; Divider; send section: TextField
                         ("their-code-here", .roundedBorder, .monospaced),
                         file pick via .fileImporter + .dropDestination(for:
                         URL.self), ProgressView(value:) while sending, SAS
                         shown after send; Divider; IncomingList; banner at
                         bottom (.secondary). Native controls only, SF
                         Symbols only, semantic colors only, no custom
                         styling beyond spacing. ~360 pt wide.
  IncomingList.swift     ForEach inbox: size (ByteCountFormatStyle), age,
                         Accept (.borderedProminent) / Decline (.bordered);
                         ContentUnavailableView("No incoming transfers",
                         systemImage:"tray") when empty.
  SettingsView.swift     Form, .formStyle(.grouped): server URL TextField,
                         device ID (copyable Text, .monospaced), "Reset
                         device" Button (destructive: wipe KeyStore =
                         re-register on next launch).
```

Acceptance for app builder: `swift build` compiles the whole package. If
TransferKit sources aren't there yet, write your files to spec and verify
syntax mentally — the orchestrator integrates and compile-fixes.

## Run instructions (for README later)

`cd client && swift run TransferMeIt` with the server from `make run` at
localhost:8080. The menu bar icon appears; two instances on one Mac = a full
local send/receive loop (register twice by using a second
`--server-url`-less profile is NOT supported in v1 — test send/receive with
one device sending to its own code is blocked (cannot_send_to_self), so use
two macOS user sessions or accept API-level smoke as the loop test).
