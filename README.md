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

   While it works, press **Watch Live** to see each image as the vision model checks it: what it is looking at, what it says, and the grade. The queue there shows what comes next. Click a row to open it, drag to reorder, or add more images from the grid with **Add to Analysis Queue**. Images you have rejected wait at the end. When only those are left, a bar offers **Skip Rejects**; otherwise they are graded too.

   The queue is saved in your library all the time. After a stop, a quit or a crash, the bar at the bottom shows how many images are left. Press **Continue Analyzing** to go on.

   **Queue** in the sidebar shows the same as a full list: what is being analyzed, what comes next and what was just graded, with the pace and the time left. Open, rate, keep or reject images there while the analysis goes on.
4. Mark images Keep (D) or Reject (X). Then open **Accuracy** in the sidebar.

   It shows how often the grades agree with you, which checks are too strict because you keep most of what they object to, and which pass and fail levels fit your taste. Choose a number to see the images behind it. Rejected images still count after they went to the Trash, and rejects don’t count when you kept another version of the same picture. **Copy Summary** copies the numbers alone, without file names or prompts.

**With the left hand alone:** **A** and **F** go to the previous and next image, **D** keeps, **X** rejects, **S** saves the recipe, **R** rejects and saves the recipe, **G** writes a prompt from the image, **Z** clears the decision, and **1** to **5** rate. The arrow keys, **K** and **U** work too.

**Filter:** the button is in every list, in the viewer, in the live view and in Recipes. Choose grades, decisions, ratings, kinds of issues, likeness, model families and more. The filter stays on when you open another list, until you clear it.

Grades are a sorting aid and accuracy varies by style, so look before you delete.

**What counts:** only the people the picture is about. Faces less than half the size of the main one, and the hands beside them, are treated as background. Open mouths get their own close-up to check the teeth. Every main hand gets a second opinion from Clef 2, a small extra model that only judges whether a hand looks right, and a second look from closer when either model has doubts. Without Clef 2, every main hand is looked at twice. A problem seen in one view asks for your review, and it takes both to fail an image. A serious complaint about anything else, such as a third arm or a distorted face, is checked again: the model looks at that place without being told what was wrong, first says what is there, and only a clear mistake counts. Small remarks alone never fail an image. Images graded before this existed keep such complaints as a reason to take a look, not to fail, until you choose **Analyze Selection Again**. Fingers that are truly missing can still go unnoticed.

**Does it look real?** Each image is also checked as a whole for anything that looks like plastic or a computer rendering: skin on the whole body, hair, clothes, objects, background and light. What the prompt asks for, such as a doll or a glossy finish, is fine, and so are drawings. These problems lower the grade less than a broken hand. Images graded before December 23, 2026 don't have this check until you choose **Analyze Selection Again**. To turn it off, use **Settings > Grading**.

Expect 30 to 70 seconds per image on an M2 Ultra, about 10 of them for that check, so run large folders overnight. The quick option skips the close-ups and second looks. You can stop at any time and continue later.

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
- Images never leave the Mac, unless you turn on **Settings > Rented GPU**. Then close-ups of hands and mouths go to a computer you rent. Whole images go only with a switch of their own, prompts and file names never. All of it is off by default and asks before every run. [How it works and what it costs](docs/RENTED_GPU.md).
- **Prompt from Image** describes images on this Mac. A prompt, a workflow or the image goes to a ComfyUI on another computer only when you enter its address and say yes.
- Ollama's cloud models and remote servers are refused.
- Files move only after you preview the layout and press Move. The Trash button moves only images you marked Reject, including ones that are only in iCloud. Both moves and Trash can be undone.
- **Extra copies:** Organize can also move extra copies of the same image to the Trash, across all the folders you added. The preview lists each one. A copy goes only after its full contents match the one that stays, and Undo brings it back. Images that are only in iCloud are recognized as copies when Comfy Cloud named them; others are recognized once they have been downloaded.
- None of your images is overwritten or permanently deleted. Only the app's own small previews are.
- iCloud originals download only when you choose Download, move them out of iCloud with Organize, or run `index --include-cloud`. See below for previews.
- Likeness is graded when the workflow labels a face photo or uses a face swap, or when the prompt asks to keep the face of the source image.
- Likeness is graded only when the source photo is a certain match. Otherwise the app says why it was not graded.
- Face embeddings are used in memory and never saved.

## Recipes: delete the image, keep the way to make it
Some images fail, but the idea is worth another try. A recipe keeps what you need for that: the complete ComfyUI workflow, the prompt and settings, the grade and what was wrong, and a small preview. It stays when you delete the image, empty the Trash or remove its folder.

- **Save:** select images and press **S**. **R** rejects them and saves their recipes in one go. A bookmark marks images that have a recipe.
- **Clean up:** **Move Rejects to Trash** offers **Save Recipes, Then Move to Trash**. An image goes only once its recipe is saved.
- **Try again:** open **Recipes** in the sidebar. Note what to try next, copy the prompt, or drag the workflow into ComfyUI's window. Mark a recipe as done when you're finished with it.
- **One recipe per workflow:** images that differ only in their seed share a recipe, which lists every seed. It shows the best graded image, or the one you saved last by hand.
- **Images in iCloud:** the workflow is inside the file, so the app downloads the image, saves the recipe and removes the downloaded copy again. The image itself stays in iCloud.

Recipes are in the library, so they move with it and are encrypted with it. A workflow you copy, save or drag out is plain text. Source photos aren't part of a recipe, only their names.

## Prompt from Image: make it again, or change a part of it
Select an image and press **G**, or choose **Prompt from Image** in the viewer, the inspector or the menus. The model that grades your images looks at it and writes a prompt you can edit and copy.

- **New Image:** describes everything, including the character, for a text-to-image workflow.
- **Change This Image:** choose the background, the character, the clothing or something else, and say what should be there instead. The prompt also names what has to stay the same.
- **Written as:** an edit instruction, a description or tags, depending on what your image model understands. The app picks one that fits the workflow.
- **The workflow:** the prompt goes into the workflow that made the image, or into one of your recipes. To change an image, the workflow needs a Load Image node. The app doesn't invent workflows, so an image without one needs a recipe.
- **Run Now** makes the image in ComfyUI right away with a new seed. **Add Without Running** puts the workflow into ComfyUI's Workflows list, where you open it yourself. Run Now runs whatever is in the image's workflow, so for images from other people use Add Without Running and look at it first. **Save Workflow** writes a file you can drag into ComfyUI's window.
- **Another computer:** ComfyUI on this Mac is found by itself. For one elsewhere, enter its address and port. The app asks before anything is sent there, and "don't ask again" counts separately for prompts and for images. Addresses that need a login don't work.

Writing takes longer while ComfyUI or an analysis uses the GPU. An image in iCloud is downloaded for this, and the copy is removed when you close the window.

## Moving the library
The library holds your prompts, descriptions, grades, reviews, copies of your source photos and small previews of your images. To keep it somewhere else, open **Settings > Library**, choose **Move Library…** and pick a folder, a connected drive, or a disk image you have opened. The app copies the library into a folder named `Comfy Output Org Library`, checks the copy, and only then switches to it. If anything goes wrong before that, your library stays as it was. The old copy then goes to the Trash, unless you untick that.

Good to know:
- Open the drive or image before the app, and quit the app before you eject it. If it isn't there, the app says so, waits, and continues when it appears. It never starts an empty library instead.
- Your original images stay where they are and aren't encrypted. ComfyUI also saves the prompt inside most images. Sidecar files are plain text beside your images. They are turned off while the library, its drive or its disk image is encrypted, and the same sheet can move existing ones to the Trash.
- iCloud Drive, other synced folders and network drives are refused, because they can damage the library.
- To use the library on another Mac, or after you renamed its folder, choose **Open…** in Settings > Library.

## Encrypting the library
A new library is made of ordinary files: anyone who can open your files can browse the source photo copies and previews, and read the prompts. An encrypted drive only helps while it is ejected. To close the library itself, open **Settings > Library** and choose **Encrypt Library…**

- **What is encrypted:** the library file with all prompts, notes and grades, the source photo copies, the previews, and their names. In Finder the folder shows only files that nothing can open, also while its drive is connected.
- **What isn't:** your images and source photos in their own folders, and sidecar files you keep. Outside the library folder, the app's settings remember where the library is. While you use Organize, a temporary list of file names is in your user account's private temporary folder.
- **The key** is random and stays in this Mac's Keychain, so there is no password to type. Save the **recovery key** that the sheet shows, for example in a password manager. You need it if the Keychain loses the key, or to open the library on another Mac. If both are lost, nobody can open the library again.
- The app makes an encrypted copy, compares it with your library, and only then switches to it. The old, readable library goes to the Trash. **Empty the Trash to finish.** Backups such as Time Machine may still hold older copies.
- An encrypted library can be moved like any other and stays encrypted. There is no button to turn encryption off.
- Engine commands in Terminal don't work on an encrypted library, because only the app has the key.

The database uses [SQLCipher](https://www.zetetic.net/sqlcipher/) (BSD license, © Zetetic LLC), and the other files AES-256-GCM from Apple's CryptoKit and Python's [cryptography](https://cryptography.io). Xcode downloads SQLCipher the first time you open the project.

## Improving likeness coverage
ComfyUI saves only the *filename* of each source photo. Add the folders holding your source photos under **Source Photos** in the sidebar; images are matched right away. Images analyzed before that need Analyze > Analyze Selection Again to get a likeness grade. Comfy Cloud renames source photos to a fingerprint of their contents (64 letters and numbers). The app recognizes those photos by their contents, whatever they are called on your Mac, so the first Refresh after adding a folder reads every photo in it once. Photos that are only in iCloud, or that were edited since, can't be matched this way.

**Recently Analyzed** in the sidebar shows what was analyzed together, newest first. A new batch starts after a pause of ten minutes. To grade a batch again, choose Select Group, then Analyze > Analyze Selection Again. Any list can also be sorted by when images were analyzed.

To see a source photo, select an image, or group by Source Image. **Show in Finder** opens the original.

Matched photos are copied to the `sources` folder next to the library file, so later cleanups do not break the match. In an encrypted library those copies are encrypted, so **Show in Finder** needs the original.

## Comparison sheets
Some workflows save the finished image and a second one that shows it beside its inputs. The app finds the finished image inside the sheet and links the two. Only the finished image is analyzed, and the sheet gets the same grade, so flaws in an input photo no longer count. **Show Finished Image** and **Show Comparison Sheet** in the inspector lead from one to the other. Keep and Reject stay separate. A sheet whose finished image wasn't saved, or that shows it very small, is analyzed as a whole.

## Versions of the same picture
**Versions** in the sidebar puts images side by side that show the same picture: copies in other sizes, a small result and its upscaled or refined one, and the same workflow run on this Mac and in the cloud. The largest comes first, with its size and grade.

- **Keep Largest, Reject the Others** decides one set. Command-K does the same for the selected images, and the bar above decides many sets at once, after asking. With equal sizes the better grade wins, then the newer image. Images you already marked stay as they are, unless you choose to replace earlier decisions. **Reject All** is in the menu beside it.
- These are suggestions. Nothing is decided, moved or deleted by itself, and one Undo takes a decision back. Sets leave the list once every image in them is marked. **Options > Show Decided Sets** brings them back.
- The first time, press **Find Versions**. After that it stays up to date when folders are read and when you open the list. It can run during an analysis.
- What images show is compared, never their names. Results from one workflow with different seeds stay apart, unless the pictures are nearly the same. A strongly changed second pass can be missed, and two results that differ only in a detail can end up together, so look before you decide.
- Images only in iCloud are compared by their saved previews. The list says how many have none yet, and offers to analyze or download those. Until an image was analyzed or downloaded its size isn't known, and then its set can't be decided by size.
- For this the library keeps a very small, blurred copy of each image, also when saved previews are off. It is encrypted when the library is.

## Saved previews
The app saves a small copy of each image, up to 1024 pixels, as you browse and analyze. The grid then shows it faster, and images that are only in iCloud show without fetching anything. The viewer still opens the original when it is on this Mac.

Previews are in the library's folder. They move with the library and are locked with it on an encrypted drive or image. A preview has no prompt or workflow in it. It is deleted when its image changes, goes to the Trash or leaves the library. To save space, turn them off or press Clear in **Settings > Library**. The app also stops saving them when the library's drive has less than 200 MB free.

## Images in iCloud
- **Previews:** iCloud keeps a thumbnail of files over 1 MB, and the app shows that without downloading the original. For smaller files, macOS may download the file itself. The app saves these previews, so they also show when you're offline. If larger files start arriving because of previews, the app pauses previews and says so.
- **Analyzing:** open **In iCloud Only** and press Analyze. The app keeps the next 16 images downloaded while it grades, and removes each local copy once its image is graded. Originals stay in iCloud. Only copies the app downloaded for this are removed, and never one that was edited in the meantime. If the app quits partway, it finishes tidying up at the next launch.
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
| Moved library | `Comfy Output Org Library` in the folder you chose. `library.json` in the support folder says where |
| Previews | `previews.noindex` next to the library file |
| Recipes | Inside the library file |
| Activity log | `~/Library/Application Support/ImageOrg/activity.jsonl`. See below |
| Face models | `~/Library/Application Support/ImageOrg/models` |
| Sidecars | Off for new libraries. When on, `IMAGE.png.imageorg.json` beside each image or in a hidden folder. These are plain text, and anyone who can open the folder can read them |
| Design and contract | `docs/CONTRACT.md` |
| Public test images | `samples/` (from ComfyUI's official examples; not checked in) |

### When something goes wrong
If the analysis stands still although images are ready, the app starts it again by itself and goes on with the queue. After three times without a result it stops and tells you.

### The activity log
The app notes what happens during use, so that problems and slow spots can be found later: how long runs take compared with the estimate, when and why the queue waits, what happens to rented GPUs, which lists and keys are used, and how often your decisions agree with the grades. It holds only numbers and fixed words, and the reasons of errors with names and paths taken out. It has no file names, folders, prompts or keys, and it is never sent anywhere. Turn it off, open it or delete it under **Settings > General**. It keeps at most about 2 MB.

## Tests
```bash
scripts/test          # everything that doesn't need Ollama, in well under a minute
scripts/test --live   # also the tests that use Ollama and the face models
```
It builds apart from Xcode, so the app can stay open. In Xcode, press Command-U for the app tests.

## License
The code is under the [MIT License](LICENSE). The models are separate downloads with their own licenses.

## Model licenses
AuraFace (face matching) is Apache 2.0. YuNet (face detection) is MIT. InsightFace's own models are non-commercial, so they are not used.
