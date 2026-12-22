# Cliplet's cloud: your own Supabase project

One Supabase project is one **space**, shared by your paired devices. There are no user accounts:
each device has its own token, and content is encrypted on the device with a key the server never
sees. Only iOS syncs so far; the formats below are what the other apps have to follow.

```
migrations/20261222000000_space.sql         the design doc's cloud_postgres.sql, unchanged
migrations/20261222000100_sync_support.sql  "delete everywhere", file cleanup, explicit grants
functions/media/index.ts                    Edge Function: the only way into the file bucket
tests/                                      a local stand-in to run the apps' tests against
```

## Setting it up

1. Create a project at [supabase.com](https://supabase.com/dashboard).
2. Create the tables. Either paste both files of `migrations/` into the dashboard's SQL Editor, in
   order, and run them, or use the CLI from the `development` folder:

   ```sh
   supabase link --project-ref <your project ref>
   supabase db push
   ```

3. Deploy the function that handles files over 64 KB. With the CLI, also from `development`:

   ```sh
   supabase functions deploy media
   ```

   Or in the dashboard: Edge Functions → Deploy a new function, name it `media`, paste
   `functions/media/index.ts`, and turn **off** "Verify JWT" (devices have no user account; the
   function checks the device token itself).
4. In Realtime → Settings, leave public channel access allowed. Without it everything still works,
   but changes from other devices take up to 5 minutes to show.
5. **Right away**, open Cliplet → Cloud → *Set up a new space* and enter the project URL and the
   **publishable** key (dashboard → Connect). Until the first device has joined, anyone with those
   two values could set up the space before you.
6. Save the recovery code somewhere safe, then add your other devices with *Add a device*.

Never put a secret key (`sb_secret_…` or the legacy `service_role`) in the app; it refuses them.

The cloud keeps entries until you delete them. To expire the ones not used for, say, 90 days:

```sql
update space_settings set retention_days = 90;
```

Entries in a board are kept unless `keep_board_entries` is false. Devices that had downloaded an
expired entry keep it as a local one.

## Formats

All keys come from the 32-byte random **space key** with HKDF-SHA256 (empty salt, 32-byte output):

| Key | HKDF info |
| --- | --- |
| content | `cliplet/content/v1` |
| hash | `cliplet/hash/v1` |

| Value | Format |
| --- | --- |
| `*_enc` columns | XChaCha20-Poly1305 (IETF): `nonce (24) ‖ ciphertext ‖ tag (16)` |
| Files in the bucket | libsodium `secretstream_xchacha20poly1305`: `header (24)`, then 64 KB chunks (+17 bytes each); the last one has `TAG_FINAL`; the associated data is given for every chunk |
| Associated data | `entries/<id>/<field>` with field `preview`, `meta`, `thumbnail`, `payload` or `file`; `boards/<id>/name` |
| `meta_enc` | JSON `{"file_name": …, "mime_type": …}`, each optional |
| `thumbnail_enc` | a JPEG or WebP of at most 32 728 bytes |
| `content_hmac` | hex HMAC-SHA256(hash key, *lowercase hex SHA-256 of the content*), i.e. over the local `content_hash` |
| `devices.token_hash` | SHA-256 of the `x-device-token` header's text (base64url of 32 random bytes) |
| Content | up to 64 KB in `payload_enc`, larger in the bucket at `media/<entry id>` |

**Recovery code**: 32 random bytes in Crockford base32, 13 groups of 4. Its *proof* is
HKDF-SHA256(code bytes, info `verify`); the server stores SHA-256(proof). `wrapped_key` is the space
key sealed like the columns, with associated data `cliplet/space-key/v1` and the key
Argon2id(code bytes, `kdf_salt`, `kdf_params`), 32 bytes.

**Pairing QR code**: `cliplet-pair:1:` + base64url of
`{"u": project URL, "k": publishable key, "c": code, "s": base64url space key}`, where the code is
43 characters of base64url.

Test vectors, for a space key (or recovery code) of 32 bytes `07`:

```
content key          14e421b80009f2ede02798d28e1e86889035a2f59335450db977a7fc7b98ef95
content_hmac("abc")  e0cdb501b0332c1f4558ac0ab8be55ccc1d9ef364857f45d2f791f1feef9b722
recovery proof       4476f08708d14f082d3e85ca23073469a2c793d17b45a1da21759ed00ca5a23a
```

## Where this differs from the design doc

- `content_hmac` is keyed over the content's SHA-256 instead of replacing the local `content_hash`,
  so existing databases (and the Linux app) don't have to rehash anything.
- `delete_entries_everywhere` and `entries.purge_copies` are new. A plain tombstone lets devices
  keep what they downloaded; this one makes them delete it.
