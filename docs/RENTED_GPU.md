# Checking close-ups on a rented GPU

Off by default. When you turn it on, close-ups are checked on a computer you rent by the second from [Runpod](https://www.runpod.io), several at once, while this Mac looks at the whole images. **A first real run has started a pod and sent it close-ups. The rest has been tested only against a pretend Runpod.** Work through [the first real run](#the-first-real-run) before you rely on it.

## What is sent
| Sent | Never sent |
|---|---|
| Close-ups of hands and mouths, as fresh JPEGs without metadata. Every hand goes twice: once with some space around it, once from closer and mirrored | Your prompts, file names, folders, workflows |
| The app's own fixed question | Your Runpod key (it goes to Runpod's API only, never into the pod) |
| Faces, only if you turn on **Send faces too** | |
| Whole images, only if you turn on **Send whole images too**. At most 1536 pixels long, once to find mistakes and once to check whether everything looks real, and then up to three parts of it that need a second look | |

- That is at most 10 close-ups per image (4 hands twice, 2 mouths), or 13 with faces. Whole images add up to six, one of them of the main person.
- **Whole images show everything**: every face and the whole background. With that switch on, all close-ups may go too, whatever they show.
- Without that switch, a hand close-up stays on this Mac if it shows more than a quarter of a face, or if a face fills more than a quarter of it. That goes for both of its views. This depends on the app finding the face.
- A cropped face still shows who someone is. A mouth is part of a face, and a hand close-up can show clothing, background, or a face the app did not notice.
- The connection is encrypted, but it ends at Runpod's web proxy, which runs on Cloudflare. Both could technically see what passes through ([Runpod's description](https://docs.runpod.io/pods/configuration/expose-ports)). The computer belongs to Runpod's Secure Cloud, in data centers, not to a private person.
- An image's details show what was sent for it in the latest analysis, even if that analysis failed or was cut off.
- The app keeps no log of close-ups in the pod, and the pod's disk is deleted with it.

## Connect your account
1. Create a Runpod account and add credit. Runpod wants at least one hour's worth before it rents out a GPU, so $5 is plenty to start. Leave automatic top-up off.
2. In Runpod, open **Settings > API Keys** and create a **Restricted** key. Allow only: read the GPU catalog, read Pods, write Pods (`catalog:read`, `pods:read`, `pods:write`). Runpod recommends the fewest permissions possible ([docs](https://docs.runpod.io/get-started/credentials)).
3. In Comfy Output Org, open **Settings > Rented GPU**, paste the key and press **Save Key**. It is kept in your Mac's Keychain.
4. Press **Test Connection**. It asks for a price and rents nothing.
5. Turn on **Check close-ups on a rented GPU**.

From then on the app asks before every run of 20 images or more. Smaller runs stay on this Mac; **Only offer it from** in the same settings changes that number. The live view shows which pod is in use, what was sent and answered, or why nothing is.

### An analysis that is already running
**Use a Rented GPU…**, beside **Stop** and in the live view, moves everything that still waits in the queue to a rented GPU, whatever its number. You see the price first. The current image is finished, and this Mac goes on alone until the pod is ready. When you add images while a pod is in use, the app asks whether they may go there too. Without a yes they are checked on this Mac.

### A queue that needs longer than your limits allow
- **Before:** the question offers enough time for this one rental, for example "Rent for up to 1.5 hours (at most $0.90)", beside your own limits. Your settings stay as they are. The time comes from how fast your last run with a rented GPU really was. Before there was one, it is a guess with more room to spare. No rental is longer than 12 hours.
- **During:** the app measures how fast images are finished and shows how long the queue still takes and how long the GPU can stay. If that isn't enough, a bar offers **Rent Another Then**, with the most it can cost. Nothing is rented until the first one has used up its time or money. Then the app rents one more for the images you had already agreed to send, and this Mac goes on meanwhile. One yes is for one more GPU. It doesn't count if you stop the analysis or delete the pod, if the pod fails, or if only a few images are left.
- **After:** if the GPU's time is up and images still wait, the bar says how long this Mac would need and offers **Rent Another GPU…**.

A pod that is already running can't be given more time: it was told its limit when it was made, so that it ends even without this Mac.

### Several GPUs side by side
With **Send whole images too** turned on, the question before a run has a slider for one to four GPUs. It shows when the queue would be done, what that would probably cost, and the most it can cost. You can always choose all four. Where another GPU would hardly help, the question says so and why. Before the first run with whole images nothing was measured, so it can't tell yet. During a run, **Add GPUs…** in the orange bar and in the live view offers the same for the rest of the queue, also while the first GPU is still starting. The bar at the bottom always shows the GPUs together, and the live view each one with a **Delete** button.

- **One amount for all.** The amount on the button is divided among the GPUs. Each has its own limit, so together they can't go over it. GPUs added later come on top of what you agreed to before, and the question says so.
- **Whichever is free takes the next picture.** One that is slow, fails or is still starting holds nobody up. Another one or this Mac takes over. One that failed several times in a row gets a break of a minute.
- **They go when they are done.** Each is deleted as soon as nothing is left for it. Only the first can wait for the next run.

**More GPUs don't always help**, because some work stays on this Mac: the hand checker, and a second look at the scene or the main face when a GPU finds it artificial and your prompt may have asked for that (prompts are never sent). On an M2 Ultra a hand takes about 2 seconds and such a second look about 12, one after the other. Seconds per image in a simulation with these times:

| | 1 GPU | 2 GPUs | 3 GPUs | 4 GPUs |
|---|---|---|---|---|
| No hands, no second looks | 2.4 | 1.3 | 0.8 | 0.6 |
| 1.5 hands per image | 3.8 | 2.5 | no gain expected | no gain expected |
| … and a second look for one image in five | 6.3 | 6.2 | 6.1 | |
| … and a second look for every image | 14.5 | 13.8 | | |

The simulation ran the app's real code on ComfyUI's sample images, but **how fast a pod answers was assumed**, and downloads from iCloud weren't part of it. The first long run took about 14 seconds per image while its GPU was mostly idle, which would fit the last row. We don't know how many of its images needed a second look.

The last two rows are from before the second look was replaced by a **comparison of text**. The model on this Mac now first gets only your prompt and what the GPU wrote, without the picture, and says for each remark whether you asked for that. This takes 2 to 4 seconds. In a test with 41 invented prompts it settled all but one that way, dropped none of the 40 complaints that the prompt didn't explain, and kept 2 of 37 that it did. Only when the text isn't enough does it still look at the picture.

### Whole images
Without whole images, the rented GPU mostly waits: this Mac looks at each whole image itself, and that takes the longest. With **Send whole images too**, the pod does it, and the app prepares up to six images ahead, so there is always something waiting for the pod. This Mac keeps the work it is quick at or that must stay here: finding faces and hands and cutting the close-ups takes it about 0.1 seconds per image, and the hand checker and the likeness comparison run here too. When eight or more pictures are waiting, the vision model on this Mac also takes some from the end of the line.

### Keep this Mac free
For when you need this Mac's graphics power for something else during a run. **Keep This Mac Free** is in the live view and under **Settings > Rented GPU**, and you can turn it on and off at any time. It needs **Send whole images too**. While it is on:

- **No model runs on this Mac.** It still finds faces and hands, cuts the close-ups, compares faces and downloads from iCloud.
- **The queue waits when no GPU is ready**, for example because its time is up. A bar in every view says how many images wait and why, and offers **Rent a GPU…** and **Use This Mac**. Images you haven't agreed to send wait too. An image you stop while it waits is next again.
- **This Mac goes on by itself when nobody uses it.** If the queue waits because there is no GPU, and the keyboard and mouse were still for 15 minutes, this Mac does the work until you are back or a GPU is there. The switch stays on. Turn this off with **Go on with this Mac when nobody uses it** in Settings.
- **A GPU you agreed to in advance** that can't be rented is tried again every two minutes, for as long as the queue waits.
- **Two checks are put off:** the hand checker, which only runs here, and whether your prompt asked for a look, because prompts are never sent. Grades without them are **provisional** and have a small hourglass.
- **A picture that three attempts gave no usable answer for** is noted as not checked, instead of being checked here.

When you turn it off, the running analysis goes on with this Mac's help and also does the checks that were put off. After a run, **Finish Checks** at the bottom of the window does that. Only those checks run, on the answers that were saved, so nothing is sent again. Images that are only in iCloud are downloaded again for this.

The switch is about runs with a rented GPU. Quick analysis, and runs you choose to do on this Mac only, use this Mac as before.

### When a run ends
The pod stays on for 15 minutes, so the next batch starts at once, whatever its size. **When a run ends**, under **Limits**, changes that to 5 to 60 minutes, or to deleting it right away.
- **Stop** asks whether to leave the GPU on for another batch or delete it. Your answer counts for this pod, whatever the setting says.
- **Quitting** warns you when a pod would stay on, and offers to delete it. If you leave it on, the next launch goes on with it.
- **Stop and Delete Pod** in the orange bar is always there. The bar also shows how long the pod still waits.

The pod costs its hourly price while it waits. The limits for money and time apply to its whole life, not to each run, so raise them, or choose the longer time in the question, if you want several batches from one pod. If the app was updated in a way that changes the program in the pod, the pod is deleted and the next run rents a new one.

With several GPUs, all this is about the first one. The others are always deleted at the end of a run, on **Stop**, and when you quit.

## What it costs
Prices from [Runpod's price list](https://www.runpod.io/pricing) on December 15, 2026 (Secure Cloud, per hour). The app shows the current price before each run.

| GPU | Memory | Price |
|---|---|---|
| L40 | 48 GB | $0.82 |
| L40S, RTX 6000 Ada | 48 GB | $1.09 |
| RTX A6000 | 48 GB | $0.69 |
| A40 | 48 GB | $0.59 |
| RTX 4090 / RTX 3090 (smaller model, see below) | 24 GB | $0.89 / $0.50 |

- You pay from the moment the pod starts, including the start itself. Expect 4 to 10 minutes and $0.05 to $0.15 per start. The first real one took 8 minutes on an RTX 6000 Ada: 5:20 until Runpod had downloaded and unpacked the software, half a minute to download the model, and about 2 minutes to start the server, load the model and warm up. Runpod's console already shows a green light after the first part. The app shows which step it is at. Close-ups are checked on this Mac until it is ready.
- The question before each run gives a rough guess for the whole run. It assumes about 15 seconds per image on this Mac, 10 more to check the whole scene (12 in all when whole images go to the pod too, as in the first long run), while the pod waits or works alongside, and up to 1.5 seconds more for each close-up. For 100 images on an L40 that is $0.57 to $0.91. **These are our estimates**, not measurements.
- The standard limits are $1.20 an hour, $1.00 per rental and 60 minutes. The amount shown is an estimate. Disk space adds less than one cent an hour.
- Nothing costs anything once the pod is deleted, unless you add a network volume. A pod that waits 10 minutes on an L40 costs about $0.14.

## How the pod gets deleted
Deleted, not just stopped, so nothing keeps costing money:
- by the app: when it was unused for the time you chose, when a limit is reached, on **Stop and Delete Pod**, and when you choose it on **Stop** or when quitting. If you set **When a run ends** to delete, also at the end of the run and when you quit
- by the engine, if the app crashes and **When a run ends** is set to delete
- at the next launch, if both crashed. The app deletes only pods it noted down, and only if the name matches too. With several, it finds each of them
- by the pod itself: after 3 minutes without hearing from this Mac, after 5 minutes without a close-up (or, for both, the time you chose to leave it on, if that is longer), and at the maximum time. This works even if your Mac is off
- by Runpod, which stops the pod at the maximum time in any case

If the app says that a pod could not be deleted, open [console.runpod.io](https://console.runpod.io), choose **Pods**, and delete the one whose name starts with `comfy-output-org-`.

## Choices
**Starting quickly.** The options we compared:

| Option | Start (estimate) | Fixed cost | Drawback |
|---|---|---|---|
| **Download the model each time (standard)** | 4 to 10 min | none | slowest start |
| [Network volume](https://docs.runpod.io/storage/network-volumes) of 40 GB with the model on it | about half a minute less | about $3.60 a month | tied to one data center, which may have no free GPU |
| **Smaller server software (standard choice)**: 7.9 GB instead of 10 GB, and in a format that [unpacks faster](https://aws.amazon.com/blogs/containers/reducing-aws-fargate-startup-times-with-zstd-compressed-container-images/) | unknown, perhaps 1 to 3 minutes less | none | Not tried on Runpod yet, which does not say whether its computers can unpack it. If nothing runs after 10 minutes, the pod is deleted and the app says so. Then choose **Standard, 10 GB** under Advanced |
| Own image with the model inside (about 41 GB) | similar to downloading, unless the host has it already | none | has to be published and kept up to date |

To use a network volume, create it in Runpod and enter its ID and data center under **Advanced**. The first run fills it. Runpod's pages disagree on the price ($0.07 or $0.09 per GB each month).

**Model.** [`Qwen/Qwen3.8-27B-FP8`](https://huggingface.co/Qwen/Qwen3.8-27B-FP8) is the official 8-bit version of the model used on this Mac. It is 31 GB and needs a 48 GB GPU. For a 24 GB GPU, [`avyukth/Qwen3.8-27B-AWQ-INT4`](https://huggingface.co/avyukth/Qwen3.8-27B-AWQ-INT4) (18.6 GB, version `5a2ee524cbc9f3ac5df12729ecf0c4b57f311192`) should fit. It is made by a community member, not by Qwen, and rougher. Set the GPU types to `NVIDIA GeForce RTX 4090,NVIDIA GeForce RTX 3090`. Change the version whenever you change the model.

**The pod.** Defined in `engine/src/imageorg/analysis/pod/template.json`: the official `vllm/vllm-openai` image and a small program of ours (`gatekeeper.py`) that is sent along when the pod is created. Nothing has to be published. That program is the only thing reachable from outside, wants a key made for that one pod, and ends the pod when it is no longer needed. vLLM has a key check of its own, but it [leaves several addresses open](https://docs.vllm.ai/en/stable/usage/security.html).

## The first real run
These can only be checked with a real pod. Keep the Runpod console open.
1. **Test Connection** shows a GPU and a price.
2. Run 20 images. The orange bar counts through the three steps of starting, then says "being sent". Note how long that takes.
3. The console shows one pod: Secure Cloud, the right GPU, the price from the question.
4. Press **Stop** and choose to delete the GPU. The pod disappears from the console within a minute.
5. Start again and press **Stop and Delete Pod** while it is starting. The pod disappears.
6. Start again, and in the live view compare the pod's ID with the console.
7. Set **When a run ends** to delete the GPU, start again and force-quit the app. The pod disappears.
8. Start again and turn off Wi-Fi once it is ready. After about 3 minutes the pod disappears by itself (check on another device).
9. Leave it on for 10 minutes after a run and run again. Quit the app when the run is over, choose to leave the GPU on, and open the app: the orange bar shows the same pod. Then leave it alone. It disappears from the console after about 10 minutes.
10. Turn on **Send whole images too** and run the same images again. Compare the time and the grades.
11. Compare how long step 1 takes with the standard server software, which took 2 to 5 minutes.
12. The image details say where the close-ups were checked, with two views for each hand, and grades are about the same as before.
13. After a run with whole images, start a large one and choose two GPUs. The console shows two pods. Force-quit the app: the second one disappears. Open the app: the first goes on or is deleted, whatever you chose under **When a run ends**.
14. The next day, compare the charges under Billing with the guess in the question.
