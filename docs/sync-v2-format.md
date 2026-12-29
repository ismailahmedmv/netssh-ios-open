# NET SSH sync v2: storage format and merge rules

This is the contract every NET SSH app (iOS/iPadOS/macOS, Android, and later Windows/Linux) follows.
The iOS code is `NETSSH/SyncV2.swift`; the Android code is `SyncV2.kt`. The shared test files in
`testdata/sync-v2/` (copied byte-for-byte into the Android repo) must pass on every platform.

There is no NET SSH server. The files below live in the user's own storage:
- iCloud: the CloudKit private database, one record per file (Apple devices only).
- Google Drive: the hidden app folder (`drive.appdata` scope), one Drive file per file.

The storage only ever sees encrypted bytes, except `vault.json`, which holds no user data.

## Files

| Name | Written by | Content |
|---|---|---|
| `vault.json` | the first device | Plain JSON header: format, key-derivation settings, salt, password check. |
| `dev-<deviceId>.nsv` | each device, only its own | Sealed JSON: that device's full view of the vault (all records, tombstones included). |

`deviceId` is a lowercase UUID made once per app install and stored only on that device.
A device never writes or deletes another device's file, except during compaction (below).

## Header (`vault.json`)

```json
{"v":2,"kdf":"pbkdf2-sha256","iter":210000,"salt":"<base64, 16 random bytes>","check":"<sealed 'netssh-vault-check', aad 'vault.json'>"}
```

- Key = PBKDF2-HMAC-SHA256(password as UTF-8, salt, iter, 32 bytes).
- A reader refuses a header unless `v` is 2, `kdf` is `pbkdf2-sha256`, `salt` has at least 16 bytes and `iter` is
  between 210000 and 5000000. The file lies in cloud storage, so it must not be able to ask for a weaker key.
  A key derivation that fails is an error, never a key.
- A device that can open `check` has the right password. It then stores the 32-byte key (not the password)
  in its secure storage. On Apple devices the key can go in iCloud Keychain so other Apple devices skip the prompt.
- If `vault.json` doesn't exist, the first device creates it ("Create Sync Password").

## Sealing

`seal(plain, aad) = "v2." + base64(iv) + "." + base64(ciphertext || tag)`

- AES-256-GCM, 12-byte random IV, 16-byte tag, standard base64 with padding.
- The AAD is the file name as UTF-8 (`vault.json`, `dev-<id>.nsv`), so a file can't be passed off under another name.
- The local ledger (below) uses AAD `ledger`.

## Device file (plaintext JSON, before sealing)

```json
{"v":2,"device":"<deviceId>","name":"My iPhone","platform":"ios","writtenAt":1765612800000,
 "records":[{"kind":"host","id":"<lowercase id>","updatedAt":1765612800000,"by":"<deviceId>","deleted":false,"data":{...}}]}
```

- `platform`: `ios`, `ipados`, `macos`, `android`, `windows` or `linux`.
- Times are Unix milliseconds.
- A deleted record (tombstone) has `"deleted":true` and no `data`.
- Readers ignore unknown top-level keys, unknown record kinds and unknown data keys, but keep them (see "Keeping what you don't understand").

## Record kinds and data

IDs are lowercase. Absent values are written as `null`, never left out, so a cleared field overrides an old value.

| kind | id | data keys |
|---|---|---|
| `host` | UUID | `label, hostname, port, username, groupId, tags[], identityId, keyId, startupSnippetId, jumpHostId, backspaceCtrlH, agentForwarding, useMosh, useTelnet, charset, env{}, password` |
| `group` | UUID | `name` |
| `key` | UUID | `label, type, publicKey, privateKey, passphrase` (only keys whose private key is on the device) |
| `identity` | UUID | `label, username, keyId, password` |
| `snippet` | UUID | `name, script, package` |
| `forward` | UUID | `label, kind ("local"/"remote"/"dynamic"), hostId, bindAddress, localPort, destination, destinationPort, enabled` |
| `known` | `host:port`, lowercase | `host, keyType, fingerprint` |
| `settings` | `app` | `theme, fontSize, uiStyle, appearance, scrollback, keepAlive, emulation, boldBright, bell, pinchToZoom` |

Device-only settings never sync: biometric/Face ID lock, PIN, auto-lock, keep-screen-on/prevent-sleep.

Platform notes:
- Android stores a host's group as a name. It maps names to `group` records by name; a new name gets id
  `nameUUIDFromBytes("group:" + name)` (UUID v3, lowercase). iOS uses `UUID(md5("group:"+name))` the same way.
- Android and Windows have no screen for identities. They use the ones they receive, and write back unchanged what they don't show.

## Merge

Each sync:

1. Read `vault.json`, unseal `check` with the stored key (or ask for the password).
2. List and unseal every other `dev-*.nsv`. A file that fails to open, or has any record this version can't parse,
   is skipped as a whole (and reported), never deleted. A ledger that can't be opened counts as empty.
3. Build the local records from the app's data, using the ledger:
   - The **ledger** is this device's copy of the records it last synced, sealed with the vault key and stored on the device only.
   - For each local item, `data` = the ledger's data for that id with the app's known keys written over it.
   - If that equals the ledger's data (same JSON, keys sorted), keep the ledger's `updatedAt` and `by`.
   - If it differs, or the id isn't in the ledger: `updatedAt = now`, `by = deviceId`.
     Exception: the id isn't in the ledger but another device has it. Then the local copy gets `updatedAt = 0`
     so the other device's copy wins. This covers a reinstall or a new device that already has the same items.
   - An id in the ledger (not deleted) that the app no longer has becomes a tombstone with `updatedAt = now`.
     Items the app has but can't sync (a key without its private key) are not tombstoned.
   - Ledger records the app can't show (an unknown kind, or a remote/dynamic forward in the Windows app)
     are kept unchanged, never tombstoned. When such a record wins, the app removes any local copy it had and keeps the record.
4. For each (kind, id), the **winner** across local and all device files is the record with the highest `updatedAt`.
   Ties: a tombstone beats a live record; then the larger `by` string wins. Every device picks the same winner.
5. Apply every winner that isn't already the local copy: create or update the item, or delete it.
   **Mass-delete check, before applying or writing anything:** count the winners that are tombstones made by this device
   in this sync (`by` = this device, `updatedAt` = now) for items live in the ledger. If that is at least 5 and more than
   half of the ledger's live items, stop and ask the user. Go ahead only after they agree (`allowMassDelete`).
6. Drop tombstones older than 180 days. Write `dev-<deviceId>.nsv` with all winners and save them as the new ledger.
7. Compaction: another device's file not rewritten for 90 days (`writtenAt`) is deleted after its records have been merged,
   since every winner from it is now in this device's file.

## Lost vault on this device

Step 3 takes every ledger item the app no longer has for a deletion. So if the app's own data is lost while the ledger
survives (vault file missing or unreadable, the app loaded nothing, or the secrets store was lost or reset), one sync would
delete everything on every device. Each app guards against that:

- At start, and before each sync, if a ledger exists: the vault is empty and its file is missing, can't be read, or lists
  items the app didn't load, then set **recover vault**. If the secrets were lost (Android: the secrets file is missing;
  Apple: a this-device-only Keychain marker is missing; Windows: `secrets.json` is missing), set **recover secrets**.
  Both flags are stored on the device and survive restarts.
- Before step 3 (with the key): if recover vault is set, apply the live ledger records the app can show but doesn't have,
  plus `settings` (`lost()` in both codebases). With recover secrets, put back each password, private key and passphrase
  that is missing for an item the app has. Secrets that are stored but can't be decrypted are always put back (Android, Windows).
- Clear both flags only after a sync succeeds.
- Apple: don't sync while protected data is unavailable (device locked), since the vault and Keychain can't be read then.

## Keeping what you don't understand

A record kind the app doesn't know, or data keys it doesn't use, stay in the ledger and are written back unchanged,
so an older app never strips data a newer app added.

## Changing the sync password

The device that changes it writes a new `vault.json` (new salt and check), rewrites its own file with all winners,
and deletes the other device files (their records are already merged in). Other devices then fail the check and ask
for the new password; their ledger can't be opened with the old key, so they sync as a fresh device (rule 3's exception).

## Test files (`testdata/sync-v2/`)

- `fixture.json`: the password, the expected key (hex), and file names.
- `vault.json`, `dev-*.nsv`: sealed with that password. Both apps must unseal them and get `expected-*.json`.
- `merge-cases.json`: merge inputs and expected winners, checked without crypto.
