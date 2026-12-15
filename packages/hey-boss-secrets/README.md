# Named secrets for local tools

`hey-boss secrets` stores raw bytes, JSON bundles, and cookie files. It supplies credentials to official libraries and CLIs. It does not proxy requests, refresh OAuth tokens, or sign in to providers.

## Setup

The installer runs `hey-boss secrets install`: a private machine identity goes in macOS Keychain or Linux pass. A Linux machine without a pass store gets its own passphrase-free GPG key. Existing stores and keys are preserved.

macOS SSH logins can have a locked Keychain even when the desktop session is unlocked. Installation retries identity initialization in that user's existing desktop session through a temporary launchd job. Only setup arguments and an exit status cross that boundary; no credential files are created. If that session is also locked or absent, installation fails. Rust decrypts each authorized record from its signed revision. The platform store holds only the machine identity for new data; older per-record cache entries are ignored and left intact. Reads and writes run in the caller's session and still fail closed when its Keychain is unavailable.

Every machine connected to Hey Boss can read and write every secret. Fleet connections exchange signed public machine identities automatically and re-encrypt existing records for newly enrolled machines. `hey-boss secrets enroll HOST` also exchanges identities over an already trusted SSH connection.

Import a field with `hey-boss secrets import NAME --reference op://Agents/ITEM/FIELD`. This uses the existing `~/.hey-proxy/op-agent` identity. An optional `--keychain-service SERVICE --keychain-account ACCOUNT` is tried if 1Password is unavailable. No provider is contacted after import. Nothing is written back to 1Password automatically.

Use `put NAME --file PATH --kind bundle` for first-party credential JSON, or pipe bytes into `put`. `get NAME --file PATH` writes atomically with mode 0600. `get NAME --stdout` requires a pipe. Values are never command-line arguments. Do not pipe values into logs. All default command output is metadata. Secret names and machine labels are public metadata: do not put credentials in names.

Import one item directly from `hey-okta export-pass` without displaying or saving its secrets:

```sh
hey-okta export-pass Okta --print | hey-boss secrets import okta/account
```

The exporter asks you to select one item on the terminal. Only its JSON flows through the pipe; the importer prints metadata. `secrets import NAME --file PATH` accepts the same JSON from an existing file. Empty, truncated, or invalid input is rejected.

The original item is preserved byte-for-byte as an encrypted bundle, including passwords, custom fields, notes, and unknown fields. An ES256 passkey is also converted into a native `passkeys/…` record. Base64url JWK and PKCS#8 private keys are supported; JWK public coordinates must match the private key. Repeating an import updates the same native credential. All conversion checks happen before either write. If storage fails after saving the original, retry the import to finish the native record.

The original bundle and native passkey are separate records: deleting either leaves the other intact. Native sign-in still requires the enabled Hey Boss Passkeys provider. PRF data remains in the original bundle, but the native provider does not implement PRF.

## Replication and conflicts

Each immutable journal entry contains machine identities, timestamps, and age-encrypted content. Ed25519 authenticates revisions. Age X25519 encrypts each payload for the enrolled machines. The existing cr-sqlite journal distributes those entries. Plaintext never enters a replicated database. The local index retains winning encrypted revisions only; history stays in the journal.

Any enrolled machine can read and write locally with every other machine offline. Surviving machines exchange updates over existing direct fleet peer routes. Configure reachable `sync_address` entries for those machines; a star with only a controller cannot replicate while its controller is down. Replication resumes automatically after a partition. Losing all links means local operation continues, but updates cannot travel until a link returns.

The largest `(wall-clock milliseconds, logical counter, writer ID)` wins. Encryption updates preserve this data clock, so enrolling a machine cannot overwrite a concurrent edit or deletion. Equivalent data revisions prefer the larger recipient set, then the revision hash. The logical counter advances when a write observes an equal/later clock, so the next observed write wins even when the local clock is behind. Equal timestamps resolve deterministically, independent of delivery order. Whole bundles/blobs are replaced, never field-merged. Keep clocks reasonably synchronized: disconnected machines cannot know real global write order.

Existing encrypted records migrate automatically when a machine holding a readable copy reconnects or reads them. Any such machine can share them with a new peer while the original creator is offline. Upgrade all peers together because earlier binaries cannot read the new journal format.

Independently created records with the same name and different trusted owners remain distinct. Address them by record ID if a name is ambiguous. `--expected REVISION` (or SDK `expected`) provides optional stale-write detection; normal updates use latest-wins.

Offline machines learn updates and deletions when they reconnect. Deletions are signed tombstones. Deleted records cannot currently be recreated under the same creator/name.

## SDKs

Rust: depend on the `hey-boss-secrets` workspace crate. `client::Client::default().get("google/personal")` returns `(Record, Secret)`. `Secret::expose()` returns bytes. `put(name, bytes, "bundle", Some(&record.revision))` saves changed bytes.

Other languages can call `hey-boss secrets get NAME --stdout` over a private pipe and send bytes to `hey-boss secrets put NAME` on stdin. The Rust SDK uses the same local CLI and redacts secrets when printed. Errors use fixed codes and discard subprocess diagnostics. For tools that require files, create an owner-only temporary directory, export there, let the official tool refresh its file, then write it back and remove the temporary file. Do not keep credentials in skill folders.

## Local security boundary

This unattended model trusts processes running as the machine's OS user. Linux private keys have no passphrase, as explicitly chosen for this version. On macOS, enrollment installs a private Rust reader at `~/.local/share/hey-boss/keychain/reader-v1`. Keychain authorizes that exact executable for new identities, so upgrades preserve it. Back up this directory with the login Keychain; a rebuild may not be authorized to read the same item. The machine reader and the separate external import reader never prompt or change item permissions. A locked or unavailable Keychain fails closed. No plaintext backend fallback exists. Hardware-backed identity keys and user-presence checks are outside this version.

`/secrets` and `/api/secrets` show metadata only. They never read Keychain/pass values, expose ciphertext, or provide a reveal operation. “Available” means an encrypted copy exists for this machine. Reading it also requires the local Keychain or pass store to be available.

## Older Macs

If setup reports `store_unavailable`, unlock the login Keychain in the desktop session and retry. If the identity was created by the original script and the Mac skipped the migration, run the bridge once in a checkout of this repository:

```sh
git worktree add --detach .keychain-migration 1cd49240904955a57e5f04b8d973f588e7e6f39f
(cd .keychain-migration && cargo run --locked --bin hey-boss -- secrets install)
git worktree remove .keychain-migration
```

Use the same state directory as the installed CLI (`HEY_BOSS_STATE_DIR` for a custom location). Retry the upgrade. The bridge verifies both keys against the signed enrollment, creates a native-readable copy, and leaves the original available for rollback. Never delete the identity to resolve a failed upgrade.

An external Keychain item may trust only its previous reader. Use the original 1Password reference, or have the item owner authorize `~/.local/share/hey-boss/keychain/external/reader-v1` for that specific item in Keychain Access after the first import attempt.

## Native macOS passkeys

`macos/` contains the **Hey Boss Passkeys** app and native Credential Provider Extension (macOS 15+). It provides passkeys only; password and verification-code AutoFill are disabled. The system picker can offer its accounts to Safari, supported native apps, and Chrome's macOS passkey flow. No browser extension is installed.

Passkeys are ES256 keys stored as encrypted `passkeys/…` bundles in the existing secrets journal. All enrolled machines retain the existing access model. Signing happens in Rust through a private local XPC/CLI connection; the extension receives the public registration data or signature. Apple LocalAuthentication performs user verification when requested by the website. The provider uses anonymous attestation, a zero signature counter for concurrent use on different machines, and marks keys backup-eligible without claiming replication has completed. Optional WebAuthn extensions such as PRF and enterprise attestation are not advertised.

Create a passkey from a website's account settings and select Hey Boss in the system picker. Open **Hey Boss Passkeys** to enable the provider, inspect accounts, or delete a passkey. The app updates macOS suggestions after local or replicated changes; an unchanged index does not unlock Keychain. CLI management is `hey-boss secrets passkeys list` and `hey-boss secrets passkeys delete ID`. Deleting locally does not remove the website's corresponding public-key entry.

Retrieve a stored passkey directly from the CLI using the ID from `passkeys list`:

```sh
hey-boss secrets passkeys get ID --file ./passkey.json
hey-boss secrets passkeys get ID --stdout | your-command
```

Like `secrets get`, this writes a private file or an explicit pipe; terminal output is refused. The JSON contains the site, username, display name, user handle, credential ID, and ES256 private key. Binary fields use unpadded base64url. It is the complete credential, not a password to paste into a website. Missing or deleted passkeys return `not_found`.

Automatic sign-in approval is off by default and configured only in `~/.hey-boss/config.yaml`:

```yaml
passkeys:
  auto_approve: true
```

Open the signed app after enabling this to allow notifications. After you select a passkey in the system picker, Hey Boss can skip its confirmation and send a “Passkey used” notification. Websites requiring user verification still prompt; creating a passkey always requires confirmation. If notifications are unavailable or cannot be scheduled, sign-in falls back to manual approval. The setting is read on every automatic request.

### Install

Build and install the updated `hey-boss` CLI first. Apple requires an Apple Development or Developer ID signing identity and **two provisioning profiles** with the AutoFill Credential Provider capability:

- `local.hey-boss.passkeys` — containing app.
- `local.hey-boss.passkeys.provider` — extension, with App Sandbox enabled.

Both profiles must belong to the same team and include the signing certificate. The repository's local signing certificate cannot authorize this restricted entitlement; macOS terminates such a build with “No matching profile found.” Do not remove the entitlement or disable system signing checks to work around this.

Run `packages/hey-boss-secrets/macos/install.sh CERTIFICATE_SHA1 APP_PROFILE PROVIDER_PROFILE`. It validates profiles, builds and signs the app and its XPC services, installs into `~/Applications`, and starts a login agent to maintain suggestions. Enable the provider in the app; macOS groups passkey providers under its AutoFill settings. Install it only on Macs that will use the native provider. Linux peers can store and replicate its encrypted records with the existing secrets package.

### Local checks

Run `packages/hey-boss-secrets/macos/checks.sh`. It tests registration, signature verification, website binding, exclusions, replication, deletion, and index changes; independently verifies a Rust-generated assertion with CryptoKit; compiles all native bundles; and checks automatic approval and notification failures with isolated subprocess fixtures. Synthetic fixtures are removed afterward.

Live acceptance requires the signed, enabled provider: create a passkey on a test account in Safari and Chrome, sign in with it, cancel a request, verify a required-verification request, and repeat sign-in on another enrolled Mac after sync. Also check that a deleted passkey disappears from the picker. These system flows cannot be certified by an unsigned build.
