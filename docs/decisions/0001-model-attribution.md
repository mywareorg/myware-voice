# 0001 — Model attribution stays in the docs and the CLI

**Date:** 2026-11-28
**Status:** Decided
**Affects:** `README.md`, `models.lock`, `models-streaming.lock`, `src/main.rs` (`model status`, `doctor`), `settings/`

## Contract — user wording, verbatim

Prompt asked: *"How should the CC BY 4.0 model attribution be satisfied in
Voice?"* Offered option chosen verbatim:

> Keep CLI/docs only

with the option's stated meaning: *Leave as-is: README + `models.lock` +
`model status`/`doctor` carry the attribution; the model is user-downloaded,
not redistributed.*

## Decision

The CC BY 4.0 attribution for the Parakeet speech model (and the notices for
the other models) is satisfied by the README's licences section, the
`attribution` fields in the two lock files, and the `myware-voice model status`
and `doctor` outputs. There is no in-app credits view in the settings window,
and none is to be added for this reason.

The model is fetched by the user directly from its upstream and is never
redistributed inside a Voice artefact, so the attribution requirement is not
triggered by any distribution we make; this record exists so the choice is
deliberate and reviewable rather than an oversight.
