# Comfy Output Org: design and contract

## Intent
Review, grade, group, organize, and purge ComfyUI outputs on one Mac. All AI is local and nothing leaves the machine, with one opt-in: close-ups, or with a second switch whole images, on a rented GPU (see [below](#rented-gpu)).

- **Shape:** Swift app + Python engine. Grouping happens in the app; files move only on request.
- **Never:** delete or move a file automatically; permanently delete (Trash only); use an Ollama `:cloud` model or a non-loopback host; send anything anywhere without the rented-GPU setting and a yes for that run; guess a likeness grade when the source is missing or ambiguous; store face embeddings.
- iCloud "dataless" files (`st_flags & 0x40000000`) are never read unless the user passes `--include-cloud`, because reading downloads them. The app shows Quick Look previews of them (`CloudPreviews.swift`) and downloads originals only on request.

## Parts
| Part | Path | Owns |
|---|---|---|
| Engine | `engine/` (uv, Python 3.12, package `imageorg`) | schema, indexing, analysis, all file operations, sidecars |
| App | `app/ComfyOutputOrg.xcodeproj` (SwiftUI, macOS 15+, no third-party packages) | UI, `reviews` table, and the note and state of `recipes` |

Database: `~/Library/Application Support/ImageOrg/library.sqlite` (WAL, busy timeout 5000 ms, foreign keys ON). Override: `--db` or env `IMAGEORG_DB`.
Support folder override: env `IMAGEORG_HOME` (holds `library.sqlite`, `models/`, `sources/`, `config.json`).
Moved library: see below. Then `library.sqlite` and `sources/` are in the chosen folder, and everything else stays in the support folder.
Schema: `engine/src/imageorg/schema.sql`. `PRAGMA user_version = 1`.

## Moving the library
The library can live in any local folder, such as one on an external drive or in an encrypted disk image. Opening that place is up to the user.

- `library.json` in the support folder means the library was moved: `{"version":2,"id":"…","folder":"/…/Comfy Output Org Library","leftovers":[…]}`. Only the app writes it. Replacing or removing it is the moment of the switch. A damaged one is an error, never a library in the usual place. `"version":3` is the same for an encrypted library, so that older versions refuse it. Version 1 meant a disk image made by the app; it is only recognized, to say how to open it.
- `id` is also in `library-id` in the folder. Unless both match and `library.sqlite` exists, the library counts as absent: commands fail with a message, and nothing is created there or in the usual place.
- Moving: checkpoint, hold a write lock on the old library, `copy-library` into `Comfy Output Org Library <id> (incomplete)`, `check-library`, rename, write `library.json`. `library-setup.json` lists what an unfinished move made; the next launch removes only that. A new folder holds a file `comfy-setup-<id>` until it is in use, and only a folder with that file is ever deleted.
- `image_sources.resolved_path` holds full paths. `copy-library --opens-at` writes the new ones, and `init` corrects them when a library is opened from another path.
- An old copy goes to the Trash only if its size and date are still those of the moment it was copied. Other files in its folder stay.
- `library.lock` is held (flock) while the app is open.
- The app's id lists and plans (`work/`) and its record of borrowed iCloud files (`borrowed.json`) are in a moved library's folder too.

## Encrypted library
`engine/src/imageorg/sealed.py` and `Data/LibrarySeal.swift` must agree to the byte. Both test suites hold the same fixed values.

- `encryption.json` beside `library.sqlite` means encrypted: `{"version":1,"key_id":"…","check":"…"}`. Nothing in it is secret. Without the right key every command fails with a message and changes nothing.
- One random 32-byte library key. HKDF-SHA256 (no salt) makes one key per use, with these `info` texts: `database`, `files`, `source names`, `preview names`, `check`. `check` is HMAC-SHA256 of `key_id`, to tell a wrong key.
- The Keychain holds the library key as the recovery key: base32, 13 groups of 4 (service `<bundle id>.library`, account `key_id`). A moved library keeps its key.
- The engine gets keys as one JSON line on standard input: `{"library_key":"<hex>","new_library_key":"<hex>","api_key":…,"pod_key":…}`. Never as arguments, variables or files, and never in a log.
- Database: SQLCipher 4 file format with the raw key (`PRAGMA key="x'…'"`, then `cipher_compatibility=4`), before any other statement.
- Other files end in `.sealed`: `COOSEAL1`, 12-byte nonce, AES-256-GCM ciphertext and tag, with the file's name as associated data. So a file that was changed, swapped or renamed doesn't open.
- `sources/<first 40 hex digits of HMAC-SHA256(SHA-256 of the photo as hex)>.sealed`. `previews.noindex/<hex of nonce + AES-256-GCM("{image id}-{mtime ms}[c]")>.sealed`. `borrowed.sealed` instead of `borrowed.json`. No `work/`: lists and plans are in the user's temporary folder.
- Encrypting is a move to `Comfy Output Org Library (Encrypted)` beside the library, or in the support folder. The app writes `encryption.json` into the new folder first, and that makes `copy-library` encrypt. An encrypted library is never copied to a folder without it.

## CLI
`engine/.venv/bin/imageorg [--db PATH] COMMAND`. Stdout is JSON Lines only. Logs go to stderr. Exit 0 on success, 1 on failure.
SIGTERM/SIGINT stops cleanly after the current image, keeping finished work, and emits `cancelled`.

Every line has `event`:
- `{"event":"start","command":"index","total":120}` (total may be null)
- `{"event":"progress","done":5,"total":120,"path":"/…","image_id":12}` (image_id may be absent)
- `{"event":"warning","message":"…","path":"…"}`
- `{"event":"live","image_id":12,"path":"/…","kind":"…", …}` during `analyze`, for the live view. Kinds, in order: `open` (`model`), `plan` (`faces`, `hands`: boxes; `crops`: `[{"part":"scene"|"fit"|"face"|"mouth"|"hand","box":[x,y,w,h]}]`; "scene" is the whole image, asked about its look; "fit" is the main person, asked whether the face belongs to the picture), then for each step `look` (`step`: 1 = whole image, then one per crop, then likeness) followed by any `note` (`text`), `found` (`issue`, columns as in `issues`), `checked` (only when pictures may go to a rented GPU, once per view: `part`, also "full" for the whole image and "spot" for a place that is checked again, in the step of the last crop; `view` "wide"|"closer", "whole" for the whole image, or what a spot check is about; `on` "runpod"|"mac", `sent`: it left this Mac; `seconds` the pod took; `why` "faces" when it had to stay here) and `again` (drop what this step said: the answer was unusable, or `text` says why it is asked once more), and last `graded` (`grade, letter, verdict, summary, likeness, issues, ruled_out`: descriptions that a closer look did not confirm). `found` is what the model said; `graded.issues` is what counted `speed` (`gpu`, `mac`) comes before `progress` while pods are used, once five images are done: seconds of one fully used pod per image, and seconds of the work that only this Mac can do, over the last 20 images.
- `{"event":"result", …command-specific…}` (always last on success)
- `{"event":"cancelled","done":40}`
- `{"event":"remote","state":"starting"|"ready"|"ending"|"ended","pod":"id, once there is one","gpu":"L40","price":0.82,"limit":1.0,"longest":3600,"cost":0.05,"seconds":210,"step":"software"|"model"|"loading","model":"…","left":540,"message":"…"}` during `remote run` and `remote resume`. `longest` is the most seconds it may exist. `left` is the time in seconds until an unused pod is deleted. `step` comes only while starting: Runpod downloads the software (nothing answers yet), the pod downloads the model, the pod loads it and warms up. `price` is USD per hour, `cost` an estimate so far
- `{"event":"error","message":"plain-language message"}` (always last on failure)

`--ids-file FILE` is a text file with one image id per line.

| Command | Result fields |
|---|---|
| `init` | `db` |
| `doctor` | `checks`: `[{"name","ok","detail","fix"}]`, `ok` |
| `setup` | downloads and checksum-verifies face models; `models_dir` |
| `probe-cloud [PATH]` | `partial_read_works, workflow_in_first_part, seconds, before, after` (may download one image) |
| `index PATH… [--source-dir D]… [--include-cloud]` | `added, updated, unchanged, moved, missing, cloud_only, regraded` (`regraded`: earlier grades changed by new rules, worked out from the saved model answers), `versions`: number of sets, left out when stopped before that |
| `versions` | `sets, images, not_compared`. Finds versions of the same picture, see below. Uses no AI model and downloads nothing. Can run beside `analyze`. After a stop it goes on where it was |
| `analyze (--all \| --ids-file F) [--force] [--model M] [--quick] [--limit N] [--follow [--wait]]` | `analyzed, failed, skipped, seconds`. Without `--force`, skips images already analyzed. `--quick` = full image only, no crops and no spot checks, so it asks for a look instead of failing an image. `--follow` = read the ids file again after each image, so the app can add, reorder and remove while it runs (replace the file atomically). `--wait` = listed images that are `cloud_only` are on their way: once one is on this Mac, the engine reads it, matches its sources and sets it to `present`, and to `cloud_only` again when the copy is removed. It waits until every listed image was handled or taken out of the list. Groups follow with the next `index` |
| `analyze … --remote IDS_FILE` | as above. Close-ups of these images, and no others, may go to the pod. Reads `{"pod_key":"…"}` from stdin, with several keys separated by spaces for several pods. Keys of pods that don’t exist yet are fine: such a pod joins as soon as its note says it is ready. Ignored with `--quick` or when `remote_enabled` is not 1 |
| `remote run [--place 1-4] [--minutes M] [--spend USD]` | `ended, cost, limit` (`limit`: true when its time or money was used up, so nothing went wrong). `--minutes` and `--spend` replace `remote_max_minutes` and `remote_spend_limit` for this pod only, within the same highest values (720, 500). Rents one pod and looks after it until SIGTERM, the end of stdin, or a limit, then deletes it. With `remote_keep_minutes`, the end of stdin leaves the pod and its note for `remote resume` (`ended` is then `kept`). Reads `{"api_key":"…","pod_key":"…"}` from stdin, which must stay open `--place` (default 1) allows several side by side, one process each. Only place 1 is ever kept |
| `remote resume` | `ended, cost, limit`. The limits are those in the note. Goes on looking after the pod at place 1, or deletes it when it does not fit (other key, other version of `gatekeeper.py`, ended). Never rents one. Needs no library. Reads the same keys as `remote run` |
| `remote stop [--place N]` | `deleted`. Deletes the pods left behind by a crash: all of them, or the one at this place. One that can’t be deleted doesn’t keep the others. Reads `{"api_key":"…"}` |
| `remote check` | `gpu, name, price, pods`. Only reads. Reads `{"api_key":"…"}` |
| `plan --template T --dest DIR (--all \| --ids-file F) --out PLAN.json [--dedupe]` | `moves, duplicates, unchanged, conflicts, plan`. With `--dedupe` the plan also lists extra copies for the Trash |
| `apply --plan PLAN.json` | `batch_id, moved, duplicates, failed`. An extra copy goes to the Trash only when its SHA-256 matches the copy that stays. Files only in iCloud are downloaded first when they move out of it, then their workflows are read |
| `trash --ids-file F` | `batch_id, trashed, failed` |
| `save-recipes --ids-file F [--picked] [--include-cloud \| --without-file]` | `saved, recipes, new, no_workflow` (counts) and `left, failed, no_preview` (image ids). `left` are only in iCloud and weren't read. See Recipes |
| `undo [--batch ID]` (default: latest not undone) | `batch_id, restored, failed` |
| `sidecars [--all \| --ids-file F]` | `written` |
| `trash-sidecars [--count]` | `found, trashed, kept`. Moves a sidecar to the Trash only when the library holds the same content. Each kept file is a `warning`. `--count` only counts, by name |
| `copy-library --to DIR --opens-at DIR` | `images, reviews, source_photos, rows`. SQLite backup plus source photo copies and previews, then the same check as below. `--opens-at` is where DIR's contents will be used, for the stored paths |
| `check-library --to DIR --opens-at DIR` | same fields. Compares the copy with the library: integrity, schema, rows and contents of every table, SHA-256 of every source photo |
| `remove-folder PATH [--source]` | `removed, images`. Forgets a library folder (or a source photo folder). Never touches files |
| `regrade` | `regraded, pass_at, fail_below`. Applies current pass marks to finished analyses without viewing images again; run after changing thresholds |
| `calibrate` | `reviewed, agreement, suggested_fail_below, suggested_pass_at, note` |
| `models` | `models`: `[{"name","size_bytes","vision":true}]` local vision models only |

PLAN.json: `{"version":1,"template":"…","dest":"/…","moves":[{"image_id":1,"src":"/…","dst":"/…","renamed":false}]}`.

Template tokens: `{subject} {model} {family} {date} {month} {source} {prompt} {lora} {grade} {verdict} {decision} {workflow}`, nested with `/`, e.g. `{subject}/{model}/{date}`. Missing values become `Unknown …`. Unsafe filename characters are replaced. Name collisions get ` (2)`; nothing is ever overwritten.

## Sidecar
`IMAGE.png.imageorg.json` beside the image. Setting `sidecar_location` = `off` (written into every new library) | `beside` (what an older library without this setting means) | `hidden` (`.imageorg/` in the same folder). Written after analyze/apply/sidecars; travels with the image on move and trash. While the library is on an encrypted volume (`volumeIsEncryptedKey`), the app sets it to `off` and doesn't let it be changed.
Fields: `schema:1, image{filename,sha256,width,height}, generation{model,family,loras[],seed,steps,cfg,sampler,scheduler,positive_prompt,negative_prompt}, sources[{filename,role,match_status}], grouping{subject,source,prompt_group,prompt_label,workflow_sig}, analysis{…analyses columns except raw_json…,issues[]}, review{decision,rating,notes}`.

## Versions
`image_looks` holds what is compared of each image: brightness in 64 x 64 squares, color in 16 x 16, the shape, and `run`, a hash of the workflow and its settings without node ids, folders, output names and model precision. A look is in effect a tiny picture, so it is removed once its image is in the Trash. It is taken in `index` and while an image from iCloud is here for `analyze`; images only in iCloud use their saved preview. `method` is raised when all looks have to be taken again.

`image_versions` holds only images that have other versions. `set_id` is the lowest image id in the set and can change. Both tables can be made again, and neither the older app nor the older engine minds them (`user_version` stays 1). The app must work without them, because it reads the library before the engine adds them.

- What images show decides. How they were made only sets how much they may differ: most for the same run, or the same seed, prompt and source photos; least when prompt or source photos differ. File names never count.
- Any two images of a set must resemble each other, so a chain of small changes can't join different pictures.
- The engine only suggests. Decisions are ordinary rows in `reviews`, written by the app when the person asks.

## Comparison sheets
A run may save the finished picture and a second file that shows it beside the inputs. `image_sheets` holds such pairs: `image_id` is the sheet, `shows` the picture, and `x, y, w, h` its place in the sheet. Found by `index` and `versions`, and by `analyze` for images that arrive from iCloud, from the looks above. No file is opened and no AI model is used. Can be made again, and the app must work without the table.

- Both files must come from the same run, and its workflow must have a node that joins pictures. `images.is_composite` is then set to 1 for the sheet and 0 for the picture. What is itself shown in another file is never the sheet, because a run may also save a crop.
- `analyze` doesn't look at a sheet whose picture has a grade or is still to come in the same run. The sheet gets the grade, issues and likeness of its picture, with the issues moved to its place, and `raw_json.follows` says so. What was sent to a rented GPU for the sheet before stays in `raw_json`. Each new grade of the picture is passed on.
- A sheet without its picture in the library is analyzed as before: the model is told that it is a sheet, and the likeness isn't compared.
- Nodes that join text, or put a repainted part back (Inpaint Crop and Stitch), don't make a sheet. Before `grading_rules` 7 they did. The next `index` reads those files again where they are on this Mac; images only in iCloud follow when they arrive. Their likeness then asks for Analyze Again.

## Previews
`previews.noindex/` beside `library.sqlite`. Made and removed by the app only (`Images/PreviewStore.swift`); the engine copies them in `copy-library`, and `versions` reads those of images that are only in iCloud. `{image id}-{mtime in milliseconds}.heic`, at most 1024 pixels, no metadata. With a `c` before `.heic` it was made from iCloud's thumbnail and is replaced once the original is on this Mac. A preview is used only when both numbers match the `images` row. Everything here can be made again: a missing or damaged preview is never an error, one that can't be read is left out of a move, and the check after a move doesn't look at them. Not used with `IMAGEORG_DB`, because one folder can hold several of those. Setting `app_keep_previews` = `1` (default) | `0`.

## Recipes
What it takes to try an image again, in `recipes` and `recipe_images` only, so they move with the library and are encrypted with it. No row there depends on the image: deleting an `images` row only empties `recipe_images.image_id`. Older versions ignore both tables, and every command adds them to a library that lacks them.
- `prompt_data` and `workflow_data` are the two texts ComfyUI put into the file, unchanged, as UTF-8 in raw DEFLATE. They are never run. The other columns are a copy of what the library knew about the image when it was saved. `preview` is a JPEG of at most 640 pixels without metadata; when the file couldn't be read, the app puts its own saved preview there.
- `fingerprint` decides what is the same recipe: the API prompt without seeds, titles and file name prefixes, or else the editor's workflow, or else the image itself. Each image is in one recipe, with its own seed and grade in `recipe_images`. `is_shown` marks the image that the recipe's other columns are about: the best graded one of those saved together. With `--picked` it replaces the one shown before and sets `state` to `try`; without, it stays.
- A new recipe's `note` starts as the image's review notes. After that only the app writes `note` and `state`, and deletes recipes.
- A file that is only in iCloud is never read without `--include-cloud`. `--without-file` saves what the library knows. If its workflow turns up later, the same recipe is completed.
- The app saves with an engine process of its own, beside a running analysis (`Library/RecipeBook.swift`). Before the Trash, an image whose recipe couldn't be saved is held back.
- Dragging a workflow out writes a plain `.json` to `imageorg-dragged-workflows` in the work folder. It is removed after two minutes, at quit, and at the next launch.

## Settings (`settings` table; engine applies defaults)
`vision_model` (default `qwen3.8:27b-mxfp8`), `hand_model` (default `clef-2:35b-a3b-nvfp4`; `off` to do without; ignored when it is not installed), `scene_check` 1 (0 = never ask whether the whole scene looks real), `pass_at` 80, `fail_below` 55, `likeness_pass_cosine` 0.50, `likeness_fail_cosine` 0.32, `sidecar_location` beside (new libraries start with `off`), `keep_source_copies` 1. The app may write this table too. With an encrypted library it also keeps `app_organize_template` and `app_organize_destination` here. For the rented GPU: `remote_enabled` 0, `remote_faces` 0, `remote_whole` 0, `remote_keep_minutes` 15 (0 = delete the pod when a run ends), `remote_max_price` 1.20 (USD per hour), `remote_spend_limit` 1.00 (USD per pod), `remote_idle_minutes` 5, `remote_max_minutes` 60, `remote_min_images` 20 (used by the app), `remote_model`, `remote_model_revision`, `remote_gpus` (comma-separated, best first), `remote_image` (empty for the one in `template.json`; only `vllm/vllm-openai:` tags), `remote_volume`, `remote_data_center`. The app may write this table too.

## Hand checker
`analysis/judge.py` asks a decision model through Ollama's `/v1/systemone` on loopback, with the same refusal of cloud models as `ollama.py`. It gets the closer view of a hand and fixed questions, never the prompt. Six answers are averaged into a doubt from 0 to 1. `findings.with_opinion` weighs the vision model's complaints with it: below 0.5 they count for little, from 0.6 they stand, and from 0.65 a hand without any complaint gets a "take a look". The levels fit these six questions asked together, so measure again when changing them. Answers are kept in `raw_json` as `crops[].judge`.

## Spot checks
A model that is asked for mistakes finds some: a bent back becomes "a third arm", a knee "a distorted face". So a serious complaint (severity 3 or more) about limbs, anatomy, hands without a close-up, faces, text or objects, made in one look at the whole image or at a face, is only a question. `prompts._SPOT` shows the place with its surroundings and never says what the complaint was, only where. The model first names what is there, traces limbs or features back to where they belong, gives the best reason for either side, and then a `verdict`. Asked only for the ordinary explanation, it explained a pasted arm away. "defect" lets the complaint stand, with the severity the second look supports; "fine" rules it out. It asks for a look (severity 3) when the answer is "unsure", or when it is "fine" but the first look had counted more arms, legs or heads than one person can have. Up to three places per image (`remote.SPOTS`), the worst first; everything about one head is one place. Images without such complaints are not asked about again. Entries in `crops` have `kind` "spot", `about` (a key of `prompts.SPOTS`), `box` (what was shown) and `spot` (the place). Skin, light and `vlm:scene` are not part of this. Rules in `findings.weigh` and `findings.settle`.

- **Nobody asked:** with `--quick`, after three places, or in grades from before there were spot checks, the worst complaint counts as severity 3 and the others as 2. That asks for a look and can't fail an image with the standard marks. The mirrored second look of earlier versions (`raw_json.again`) doesn't count as confirmation, because it asked the same leading question.
- **Faces that aren't:** the face question first says what is there. With `is_face` false, all it says is dropped, that place no longer counts as a person, and it isn't compared with a source photo. A face that only YuNet found, with less than 0.8 confidence, still gets a close look, but after the others, and doesn't decide who the main person is.
- **Hands that aren't:** when neither view of a hand close-up shows a hand, its serious complaints need a spot check and the others are dropped.
- **Many small remarks:** severity 1 and 2 cost at most 15 points together, and never so many that they alone take an image below `pass_at`.

## Look of the scene
With `scene_check` on, and not `--quick`, the first entry of `crops` has `kind` "scene" and the box of the whole image. It is a question of its own, `prompts._SCENE`: as part of the first question, pictures with their textures wiped away were let through as "3d". Its issues have the detector `vlm:scene` and the categories skin, background, lighting and other, which the app calls "Artificial look". They are merged with those of the whole image, and no close-up overrules them. Illustrations and graphics are skipped (then there is no `answer`), unless the picture was already sent. A rented GPU doesn't know the prompt. If it reports something and the prompt has a word that could ask for an unreal look, the prompt decides on this Mac, see the next paragraph.

**Did the prompt ask for it?** (`analysis/wanted.py`) `vision_model` first gets only text: the prompt and the numbered remarks of the GPU, without the picture. For each it says "asked_for", with the words of the prompt that ask for it, "not_asked_for" or "unclear". Words that aren't in the prompt, or only stand there to be ruled out ("no plastic skin"), make it unclear. When all are clear, what was asked for is taken out of `answer` and the rest stays. That can't add a complaint. If one is unclear or the answer is unusable, `vision_model` looks at the picture again, with the prompt, and that answer counts. In `checks`, the text comparison is an entry with `view` "words", `verdicts` and, if any, `dropped` (as the GPU wrote them); the look at the picture is one with `view` "prompt". `answer` holds what counts, so a change of the rules needs no special care. The face question below works the same way with its `differences`; measured grain isn't a matter of the prompt and stays. The wording was settled on half "a" of `tests/data/asked_for.json` and checked on half "b" (`pytest -m live -k text_alone`).

**Does the face fit?** A face that was put into a picture is not noticed from the distance of the whole image, nor in the face close-up, which is cut too tightly. So the main person, with shoulders, gets a question of its own (`prompts._FIT`, `kind` "fit" in `crops`, right after "scene"). The model describes color, light, detail and edges of both sides, lists `differences` and gives `fits`, 0 to 100. It is asked when whole images go to the rented GPU. This Mac asks it only when the workflow transfers a face or the grain differs, because it takes about 7 seconds. `grain.py` measures the grain of the face and of what is around it, on every image, and the numbers are in `grain` of that entry. `findings.fit_issues` turns both into one issue in the category seam, of severity 2 or 3, so a face that doesn't fit asks for a look and never fails an image by itself. Not on comparison sheets, and not with `scene_check` 0.

## The saved queue
`app_queue` in `settings` belongs to the app: image ids in order, separated by spaces, after the word `again` when they are to be graded even if they have a grade. The app writes it whenever the queue changes, with the current image first, and empties it when everything is done. The engine ignores it.

## Rented GPU
For people: [RENTED_GPU.md](RENTED_GPU.md). Code: `analysis/remote.py` (what is sent and where to), `analysis/rental.py` (the pod's life), `analysis/pod/` (what the pod is made of), `Library/RentedGPU.swift`.

- **Two addresses only:** `https://api.runpod.io/v2` with the account key, `https://{pod}-8000.proxy.runpod.net` with that pod's own key. Certificates checked, no redirects, no proxies. `ollama.py` stays loopback-only.
- **Keys** are in the Keychain and travel through stdin. Never in arguments, environment variables of this Mac, files, logs or the database. `analyze` never gets the account key.
- **One seam:** `away.ask(view, …)` in `pipeline._inspect_crop`, and for whole images in `pipeline._analyze`. `away=None` is the local path, unchanged. `pipeline.close_up_views` is the only place that knows what the model is shown (hands: a wide and a closer, mirrored view), for both paths. All views are sent as soon as the close-ups are chosen and used in the usual order, so events and results don't depend on timing.
- **Spot checks** go only with `remote_whole`, because they can show anything. The question holds our own words and four numbers. The complaint is left out, because the model on this Mac may have repeated the prompt in it.
- **Faces:** unless `remote_faces` is 1, a hand view stays here when it, or the close-up it belongs to, shows more than a quarter of a detected face or is more than a quarter face. Judged by the part of the original image it shows.
- **Whole images** go only when `remote_whole` is 1, at most 1536 pixels long, with `prompts.full(None, …)`. Then every close-up may go too. Only then `pipeline.Ahead` prepares and sends up to six more agreed images per ready pod while one is finished, in its own thread with its own database connection. Each pod has eight senders and four spare ones, whose requests wait inside the pod so it is never idle. All share one line, so whichever pod is free takes the next picture; what the current image waits for goes first. Spot checks are sent as soon as the answer that calls for them is there, and hand checks run ahead too. With eight or more pictures waiting, `vision_model` takes some from the end of the line (`on` is then `mac`, `sent` false). Images are still finished, reported and saved one after the other. Each image has its own `remote.Sending`, so nothing is mixed up. The list given with `--remote` is read again before each image, so the app can add images the person agreed to. A list that is gone or unreadable changes nothing.
- **Every failure** is a note in the live view and a question to the local model. With several pods, another one is asked first, after at most 45 seconds. Each view falls back by itself and waits at most 95 seconds. After six failed views in a row a pod gets a break and is tried again after a minute.
- **`raw_json`:** each entry in `crops` gets `checks`, one per view: `{"view":"wide"|"closer"|"whole"|a key of prompts.SPOTS,"on":"runpod"|"mac"|null,"sent":true|false,"model":"…"}`. A whole image has the same in `raw_json.whole` (`kind` "full"); before the analysis is finished it is an entry in `crops`. `on` is null for a view that was given up because the first one had no usable answer, and for a spot check that was sent ahead and then not needed. `sent` is true when the pixels left this Mac, even if the answer then came from here. Absent when no rented GPU was involved.
- **Failed images:** what is about to leave is written to the library before it is sent. What can't be recorded isn't sent. A finished analysis replaces that entry. An image that ends in an error, or halfway because the engine was killed or Ollama stopped, keeps `error`, no grade, and a `raw_json` of only `{"crops":[{"kind","box","checks"}]}`. If it had a grade from before, the grade stays and the crops are added to its `raw_json` as `interrupted`. Like everything in `analyses`, this describes the latest run only.
- **`rented-pod.json`** in the support folder exists while a pod may exist: name, id, state, price, no keys, and what `resume` needs: when it was made, its limits, whether it may be kept, and which program it runs. It is written before the pod is asked for. A pod is deleted only when it is in this file and carries exactly that name. Places 2 to 4 have `rented-pod-2.json` to `rented-pod-4.json`, and each a `.lock` beside it. A note without `place` counts as place 1.
- **Several pods:** each has its own key, note, lock, engine process and limits. The app divides the amount the person agreed to among their `--spend`, so the total can’t exceed it even when the app is gone. Pods 2 to 4 are deleted when nothing is left for them, when the run ends and when the app is gone. `RentedPod.swift` works out what more would bring: seconds per image = the largest of `gpu` / pods, `mac`, and whatever else held the queue up. It offers none that saves less than two minutes or 7%, and none before a run has measured this (`app_gpu_speed_whole` in `settings`, ignored by the engine).
- **What the prompt decides** is asked on this Mac, because prompts are never sent: when a pod finds a scene artificial, or a face that looks put in, and the prompt may have wanted that. Text alone settles nearly all of it in 2 to 4 seconds (M2 Ultra); a look at the picture, when that isn't enough, takes about 12, and two at once are no faster. Asking ahead was tried and gained nothing, because the models here are busy all the time by then.
- **Too little time:** `Library/Pace.swift` measures seconds per image from the `open` events, apart for this Mac and for a ready pod. `RentedGPU.outlook` compares the queue with the pod's end: `longest` seconds or `limit` dollars after its start, whichever is first. The last pace with a pod is kept in `settings` as `app_gpu_pace`, or `app_gpu_pace_whole` with whole images; the engine ignores both. A next pod is rented without a new question only after a yes that named its limits, only when the result of the one before has `limit` true, and only once per yes.
- **A kept pod** counts its own unused time and ends by itself, also when no Mac is on. `created` in the note makes the spending and time limits go on counting over launches. Its key is in the Keychain (service `pod`) for as long as it exists.
- The pod key is new for each pod. It is an environment variable of the pod, so it can be seen in the owner's Runpod account.

## Python boundary
`imageorg.analysis.analyze_image(conn, image_row: sqlite3.Row, settings: dict, quick: bool, tell=None, away=None) -> dict` (`tell(kind=…, **fields)` gets the `live` events) returns
`{"analysis": {analyses columns except image_id}, "issues": [{issues columns except id,image_id}]}` and does not write to the DB.
`imageorg.analysis.doctor_checks(settings) -> list[dict]`, `imageorg.analysis.setup_models(emit) -> Path`, `imageorg.analysis.list_vision_models() -> list[dict]`, `imageorg.analysis.preflight(settings) -> None` (raises `EngineError` with a plain message).
`imageorg.common`: `EngineError`, `home() -> Path`, `library() -> Path` (where `library.sqlite` and `sources/` are; raises when locked), `emit(event, **fields)`, `DEFAULTS`.
