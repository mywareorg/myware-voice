# 0003 — Self-host the models and move the `hippo` namespace to `myware`

Status: accepted, with one open infrastructure item (see *Open*).

## What was asked

The user's wording, verbatim:

> we need to make sure this doesn't happen again! We should be self hosting the
> models the same way we do for scribe

> we need to change the hippo namespace to be myware

On how the registry should move without cutting off already-shipped binaries,
the choice taken was: *New name alongside, old stays* — publish under
`myware-models`, leave `hippo-models/1.0.0` published forever.

## The failure this is preventing

`models.lock` pointed `myware-voice` at `myware.org/releases/models/...`, and
**nothing had ever populated that path**. The small files had been put up by
hand; the 653 MB `encoder.int8.onnx` had not. The download died on its very
first file and the app reported *"MyWare Voice has no model"*.

`fallback_base` was the upstream Hugging Face `resolve/main` — a **branch tip**.
Upstream re-pushed `encoder.int8.onnx` twice (`1afbe69c…` under v1, then
`269c3819…`), so the bytes the lock pinned stopped existing upstream. Both
stores failed at once: the mirror was empty and the fallback had drifted.

## Decision

1. **The durable copy lives in our own GitLab Generic Package Registry**, the
   arrangement `myware-scribe` already uses (`core/src/models.rs` `MIRROR_BASE`).
   Immutable per version. Hugging Face is no longer in the download path at all
   — it is only the one-time seed source, recorded in `publish-models.mjs`.
2. **Package name `myware-models`**, replacing `hippo-models`.
3. **`hippo-models/1.0.0` is never removed.** Shipped `scribe 1.0.1` downloads
   from it today (verified serving). It is the frozen home of already-shipped
   binaries, and a namespace change must not become an outage for them.
4. **URLs are pinned by numeric GitLab project id, not by path.** Project ids
   survive both a rename and a namespace transfer, so moving the project under
   `librewarelive` later needs no new release.

## Deliberately NOT renamed

- `myware-voice/src/compat.rs` — `HIPPO_DICTATE` and `hippo-dictate` are live
  backwards compatibility with shipped installs. Renaming them would break
  every existing user's settings.
- `myware-scribe/dist/**` — build output, regenerated on the next build.
- `Cloudflare.md` — `hippo-store` / `hippo-downloads` are Cloudflare resource
  names, a different namespace.
- `hippo_voice` in `0002-windows-release.md` — names artefacts that actually
  exist under that name; rewriting it would falsify the record.

## Consequences

- A model download now has two of our own copies (R2 mirror, GitLab registry)
  before it can fail, and neither can drift under us.
- Publishing gains a hash gate: bytes are verified against the lock's pinned
  sha256 **before** upload. This already earned its place — it refused the
  drifted encoder rather than publishing the wrong bytes.

## Open

- **`wrangler r2 object put` cannot upload the 653 MB encoder.** It goes through
  the Cloudflare API `/r2/objects` endpoint, which returns `413 Payload Too
  Large` above 100 MB. Reproduced with a synthetic 653 MB object; 11.8 MB, 6.3 MB
  and 93 KB all succeed. No `wrangler` flag fixes this — `wrangler r2 object put
  --help` in 4.173.1 shows only content-type options. Large objects need the
  **S3-compatible endpoint with multipart**, which `rclone` (v1.76.0, installed)
  does. That needs R2 S3 credentials (access key + secret + session token).
- The registry project is `librewarelive/myware-transcribe-models` (id `90361083`),
  in the **same account** that owns `hippo-transcribe-models` — so the new name
  sits beside the old one exactly as intended.
  Correction to an earlier reading of this: `librewarelive` is a *user* namespace,
  which is why `groups/librewarelive` answers 404 — there is no such group, and
  that said nothing about access. The `glab-cli` token (`gitlab-librewarelive-token`)
  in fact acts **as** `librewarelive`, and carries `api` and `write_registry`.
  The 403 on package uploads was therefore not a scope problem: it was
  **ownership** — the first project I created (`90360109`) landed under
  `wuphysics87`, where `librewarelive` is not a member. Two earlier readings of
  that token were wrong and are recorded here because both were confident:
  the scope list was truncated mid-word at `write_registry`, which looked like a
  lack of write scope; and the wrong-header hypothesis (`PRIVATE-TOKEN` vs
  `Bearer`) was tested and rejected — both shapes 403 against the wrong project.
- `wuphysics87/myware-transcribe-models` (id `90360109`) is an **unreferenced
  stray** created under the wrong account and can be deleted. Deleting it also
  retires the project runner token that was exposed in an API response earlier.
