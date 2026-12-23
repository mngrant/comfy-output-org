# Comfy Output Org

A Mac app for reviewing, grading, grouping, and organizing ComfyUI outputs. All analysis runs on this Mac, unless you turn on the [rented GPU](docs/RENTED_GPU.md).

## Set up
You need a Mac with macOS 15 or later, Xcode, [uv](https://docs.astral.sh/uv/) and [Ollama](https://ollama.com).

```sh
ollama pull qwen3.8:27b-mxfp8        # the default vision model; choose another in Settings
ollama pull clef-2:35b-a3b-nvfp4     # optional: a second opinion on hands (35 GB on disk, 30 GB of memory)
cd engine
uv sync --python 3.12
.venv/bin/imageorg setup             # downloads the face models once
```

## Start here
1. Open `app/ComfyOutputOrg.xcodeproj` in Xcode and press Run. If the project is in a protected folder such as your Desktop, macOS asks for access, because the engine lives there. Choose **Allow**. It asks again after every rebuild unless you [sign the app](#stop-repeated-permission-questions).
2. Choose your image folder (ComfyUI's output) and, for face swaps, your source photos (usually ComfyUI's input). Run the **Health Check** on the same screen, then press **Continue**.
3. Press **Analyze All** or **Try 50 First** in the bar above your images. Try a small batch first and compare the grades with your own judgment.

   While it works, press **Watch Live** to see each image as the vision model checks it: what it is looking at, what it says, and the grade. The queue there shows what comes next. Drag to reorder, or add more images from the grid with **Add to Analysis Queue**.
4. Mark images Keep (K) or Reject (X). After 20 or more, use **Calibrate** in Settings to tune the pass marks to your taste.

Grades are a sorting aid and accuracy varies by style, so look before you delete.

**What counts:** only the people the picture is about. Faces less than half the size of the main one, and the hands beside them, are treated as background. Open mouths get their own close-up to check the teeth. Every main hand gets a second opinion from Clef 2, a small extra model that only judges whether a hand looks right, and a second look from closer when either model has doubts. Without Clef 2, every main hand is looked at twice. A problem seen in one view asks for your review, and it takes both to fail an image. A serious complaint about an arm or leg has to come back in a second look, or it counts for little. Fingers that are truly missing can still go unnoticed.

Expect 20 to 60 seconds per image on an M2 Ultra, so run large folders overnight. The quick option skips the close-ups and second looks. You can stop at any time and continue later.

## Stop repeated permission questions
macOS ties folder permissions to an app's signature. By default the app is signed only for this Mac, so each rebuild counts as a new app. A free Apple account fixes that:

1. Add your account in Xcode > Settings > Accounts.
2. Create `app/Config/Local.xcconfig`, which Git ignores, with your own team ID:

   ```
   CODE_SIGN_IDENTITY = Apple Development
   DEVELOPMENT_TEAM = YOURTEAMID
   ```

Don't choose a team in Xcode's Signing settings, because that writes it into the project file.

## What it promises
- Images never leave the Mac, unless you turn on **Settings > Rented GPU**. Then close-ups of hands and mouths go to a computer you rent, never whole images, prompts or file names. It is off by default and asks before every run. [How it works and what it costs](docs/RENTED_GPU.md).
- Ollama's cloud models and remote servers are refused.
- Files move only after you preview the layout and press Move. The Trash button moves only images you marked Reject, including ones that are only in iCloud. Both moves and Trash can be undone.
- **Extra copies:** Organize can also move extra copies of the same image to the Trash, across all the folders you added. The preview lists each one. A copy goes only after its full contents match the one that stays, and Undo brings it back. Images that are only in iCloud are recognized as copies when Comfy Cloud named them; others are recognized once they have been downloaded.
- Nothing is overwritten or permanently deleted.
- iCloud originals download only when you choose Download, move them out of iCloud with Organize, or run `index --include-cloud`. See below for previews.
- Likeness is graded when the workflow labels a face photo or uses a face swap, or when the prompt asks to keep the face of the source image.
- Likeness is graded only when the source photo is a certain match. Otherwise the app says why it was not graded.
- Face embeddings are used in memory and never saved.

## Encrypting the library
The library holds your prompts, descriptions, grades, reviews and copies of your source photos. To protect it with a password, open **Settings > Library** and choose **Turn On Encryption…**. One sheet does the whole job:

1. Choose where the library goes: this Mac or an external drive. iCloud Drive, other synced folders and network drives are refused.
2. Save the recovery password it shows you, for example in a password manager. This Mac's Keychain remembers it, so you normally never type it. **Without the Keychain and the recovery password, nobody can open the library, including you.** If you press Copy, the password stays on this Mac's clipboard for a minute at most.
3. The app copies the library, checks the copy, and only then switches to it. If anything goes wrong before that, your library stays as it was. Then the old library and the existing sidecar files go to the Trash, unless you untick that. Sidecars that say something the library doesn't are kept and listed.
4. Empty the Trash to finish. Backups such as Time Machine may still hold older copies.

Good to know:
- **Your images are not encrypted**, only the library. ComfyUI also saves the prompt inside most images.
- The library is open while the app is open, and locked when you quit. While it is open, programs running under your account can read it.
- Quit the app before you unplug the drive. If the drive is missing at launch, the app says so and waits. It never starts an empty library instead.
- On another Mac, choose **Open an Encrypted Library…** in Settings > Library and enter the recovery password.
- The same tab moves the library elsewhere or turns encryption off again.
- If you build the app without signing it, macOS may ask for Keychain access after each rebuild. See [above](#stop-repeated-permission-questions).

## Improving likeness coverage
ComfyUI saves only the *filename* of each source photo. Add the folders holding your source photos under **Source Photos** in the sidebar; images are matched right away. Images analyzed before that need Analyze > Analyze Selection Again to get a likeness grade. Comfy Cloud renames source photos to a fingerprint of their contents (64 letters and numbers). The app recognizes those photos by their contents, whatever they are called on your Mac, so the first Refresh after adding a folder reads every photo in it once. Photos that are only in iCloud, or that were edited since, can't be matched this way.

To see a source photo, select an image, or group by Source Image. **Show in Finder** opens the original.

Matched photos are copied to the `sources` folder next to the library file, so later cleanups do not break the match.

## Images in iCloud
- **Previews:** iCloud keeps a thumbnail of files over 1 MB, and the app shows that without downloading the original. For smaller files, macOS may download the file itself. If larger files start arriving because of previews, the app pauses previews and says so.
- **Analyzing:** open **In iCloud Only** and press Analyze. The app downloads 10 images at a time, grades them, and removes those local copies. Originals stay in iCloud. Only copies the app downloaded for this are removed, and never one that was edited in the meantime. If the app quits partway, it finishes tidying up at the next launch.
- **Keeping originals on this Mac:** choose Download from iCloud and Keep. The app checks free space first and keeps 5 GB spare.
- **Moving out of iCloud:** use Organize and choose a folder outside iCloud. Each image is downloaded and then moved, and its workflow is read on the way. It leaves iCloud and your other devices. Moves within iCloud Drive download nothing.
- **Reading only the workflow:** Apple documents no way to do this for iCloud Drive. `engine/.venv/bin/imageorg probe-cloud` tests it on one image from your library, and may download that image.
- **Freeing space:** use Remove Download in Finder. Grades and reviews stay in the library.

## How subjects are chosen
The first of these that gives a readable name. No face recognition or image analysis is involved.
1. A name you typed in the Subject field.
2. The filename of the face photo in the workflow, tidied up: `jane_doe_face_02.png` becomes "Jane Doe".
3. The filename of a reference photo, then of any other source image. Names such as `image.png` or `ComfyUI_00012_.png` are skipped.
4. What the prompt says the picture is of: "…photo of a badger" becomes "Badger". Quality words, artist credits, and instructions to a prompt-writing model are skipped.
5. The first descriptive words of the prompt, shared by all images with similar prompts.

## Where things are
| | |
|---|---|
| Library | `~/Library/Application Support/ImageOrg/library.sqlite` |
| Encrypted library | `Comfy Output Org Library.sparsebundle` in the folder you chose. While the app is open, its contents are at `~/Library/Application Support/ImageOrg/Unlocked/Library` |
| Face models | `~/Library/Application Support/ImageOrg/models` |
| Sidecars | Off for new libraries. When on, `IMAGE.png.imageorg.json` beside each image or in a hidden folder. These are plain text, and anyone who can open the folder can read them |
| Design and contract | `docs/CONTRACT.md` |
| Public test images | `samples/` (from ComfyUI's official examples; not checked in) |

## Tests
```sh
cd engine && .venv/bin/python -m pytest -n 6 -m "not live"   # fast
cd engine && .venv/bin/python -m pytest -m live              # uses Ollama and the face models
```
In Xcode, press Command-U for the app tests.

## License
The code is under the [MIT License](LICENSE). The models are separate downloads with their own licenses.

## Model licenses
AuraFace (face matching) is Apache 2.0. YuNet (face detection) is MIT. InsightFace's own models are non-commercial, so they are not used.
