# Comfy Output Org: design and contract

## Intent
Review, grade, group, organize, and purge ComfyUI outputs on one Mac. All AI is local. Nothing leaves the machine.

- **Shape:** Swift app + Python engine. Grouping happens in the app; files move only on request.
- **Never:** delete or move a file automatically; permanently delete (Trash only); use an Ollama `:cloud` model or a non-loopback host; guess a likeness grade when the source is missing or ambiguous; store face embeddings.
- iCloud "dataless" files (`st_flags & 0x40000000`) are never read unless the user passes `--include-cloud`, because reading downloads them. The app shows Quick Look previews of them (`CloudPreviews.swift`) and downloads originals only on request.

## Parts
| Part | Path | Owns |
|---|---|---|
| Engine | `engine/` (uv, Python 3.12, package `imageorg`) | schema, indexing, analysis, all file operations, sidecars |
| App | `app/ComfyOutputOrg.xcodeproj` (SwiftUI, macOS 15+, no third-party packages) | UI, `reviews` table |

Database: `~/Library/Application Support/ImageOrg/library.sqlite` (WAL, busy timeout 5000 ms, foreign keys ON). Override: `--db` or env `IMAGEORG_DB`.
Support folder override: env `IMAGEORG_HOME` (holds `library.sqlite`, `models/`, `sources/`, `config.json`).
Schema: `engine/src/imageorg/schema.sql`. `PRAGMA user_version = 1`.

## CLI
`engine/.venv/bin/imageorg [--db PATH] COMMAND`. Stdout is JSON Lines only. Logs go to stderr. Exit 0 on success, 1 on failure.
SIGTERM/SIGINT stops cleanly after the current image, keeping finished work, and emits `cancelled`.

Every line has `event`:
- `{"event":"start","command":"index","total":120}` (total may be null)
- `{"event":"progress","done":5,"total":120,"path":"/…","image_id":12}` (image_id may be absent)
- `{"event":"warning","message":"…","path":"…"}`
- `{"event":"live","image_id":12,"path":"/…","kind":"…", …}` during `analyze`, for the live view. Kinds, in order: `open` (`model`), `plan` (`faces`, `hands`: boxes; `crops`: `[{"part":"face"|"hand","box":[x,y,w,h]}]`), then for each step `look` (`step`: 1 = whole image, then one per crop, then likeness) followed by any `note` (`text`), `found` (`issue`, columns as in `issues`) and `again` (the answer was unusable; drop what this step said), and last `graded` (`grade, letter, verdict, summary, likeness, issues, ruled_out`: descriptions from the whole-image look that a close-up of the hand did not confirm). `found` is what the model said; `graded.issues` is what counted
- `{"event":"result", …command-specific…}` (always last on success)
- `{"event":"cancelled","done":40}`
- `{"event":"error","message":"plain-language message"}` (always last on failure)

`--ids-file FILE` is a text file with one image id per line.

| Command | Result fields |
|---|---|
| `init` | `db` |
| `doctor` | `checks`: `[{"name","ok","detail","fix"}]`, `ok` |
| `setup` | downloads and checksum-verifies face models; `models_dir` |
| `probe-cloud [PATH]` | `partial_read_works, workflow_in_first_part, seconds, before, after` (may download one image) |
| `index PATH… [--source-dir D]… [--include-cloud]` | `added, updated, unchanged, moved, missing, cloud_only, regraded` (`regraded`: earlier grades changed by new rules, worked out from the saved model answers) |
| `analyze (--all \| --ids-file F) [--force] [--model M] [--quick] [--limit N] [--follow]` | `analyzed, failed, skipped, seconds`. Without `--force`, skips images already analyzed. `--quick` = full image only, no crops. `--follow` = read the ids file again after each image, so the app can add, reorder and remove while it runs (replace the file atomically) |
| `plan --template T --dest DIR (--all \| --ids-file F) --out PLAN.json [--dedupe]` | `moves, duplicates, unchanged, conflicts, plan`. With `--dedupe` the plan also lists extra copies for the Trash |
| `apply --plan PLAN.json` | `batch_id, moved, duplicates, failed`. An extra copy goes to the Trash only when its SHA-256 matches the copy that stays. Files only in iCloud are downloaded first when they move out of it, then their workflows are read |
| `trash --ids-file F` | `batch_id, trashed, failed` |
| `undo [--batch ID]` (default: latest not undone) | `batch_id, restored, failed` |
| `sidecars [--all \| --ids-file F]` | `written` |
| `remove-folder PATH [--source]` | `removed, images`. Forgets a library folder (or a source photo folder). Never touches files |
| `regrade` | `regraded, pass_at, fail_below`. Applies current pass marks to finished analyses without viewing images again; run after changing thresholds |
| `calibrate` | `reviewed, agreement, suggested_fail_below, suggested_pass_at, note` |
| `models` | `models`: `[{"name","size_bytes","vision":true}]` local vision models only |

PLAN.json: `{"version":1,"template":"…","dest":"/…","moves":[{"image_id":1,"src":"/…","dst":"/…","renamed":false}]}`.

Template tokens: `{subject} {model} {family} {date} {month} {source} {prompt} {lora} {grade} {verdict} {decision} {workflow}`, nested with `/`, e.g. `{subject}/{model}/{date}`. Missing values become `Unknown …`. Unsafe filename characters are replaced. Name collisions get ` (2)`; nothing is ever overwritten.

## Sidecar
`IMAGE.png.imageorg.json` beside the image. Setting `sidecar_location` = `beside` (default) | `hidden` (`.imageorg/` in the same folder) | `off`. Written after analyze/apply/sidecars; travels with the image on move and trash.
Fields: `schema:1, image{filename,sha256,width,height}, generation{model,family,loras[],seed,steps,cfg,sampler,scheduler,positive_prompt,negative_prompt}, sources[{filename,role,match_status}], grouping{subject,source,prompt_group,prompt_label,workflow_sig}, analysis{…analyses columns except raw_json…,issues[]}, review{decision,rating,notes}`.

## Settings (`settings` table; engine applies defaults)
`vision_model` (default `qwen3.8:27b-mxfp8`), `pass_at` 80, `fail_below` 55, `likeness_pass_cosine` 0.50, `likeness_fail_cosine` 0.32, `sidecar_location` beside, `keep_source_copies` 1. The app may write this table too.

## Python boundary
`imageorg.analysis.analyze_image(conn, image_row: sqlite3.Row, settings: dict, quick: bool, tell=None) -> dict` (`tell(kind=…, **fields)` gets the `live` events) returns
`{"analysis": {analyses columns except image_id}, "issues": [{issues columns except id,image_id}]}` and does not write to the DB.
`imageorg.analysis.doctor_checks(settings) -> list[dict]`, `imageorg.analysis.setup_models(emit) -> Path`, `imageorg.analysis.list_vision_models() -> list[dict]`, `imageorg.analysis.preflight(settings) -> None` (raises `EngineError` with a plain message).
`imageorg.common`: `EngineError`, `home() -> Path`, `emit(event, **fields)`, `DEFAULTS`.
