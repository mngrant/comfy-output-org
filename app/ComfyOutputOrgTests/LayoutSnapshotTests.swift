import AppKit
import SwiftUI
import Testing
@testable import ComfyOutputOrg

private struct ArrangedNarrow: View { var body: some View { GridView() } }

/// Draws the main screens to PNG files for a layout check, using made-up color blocks only.
/// Runs only when asked: TEST_RUNNER_IMAGEORG_SNAPSHOT_DIR=/some/folder xcodebuild test …
@MainActor
struct LayoutSnapshotTests {
    private nonisolated static let directory = ProcessInfo.processInfo.environment["IMAGEORG_SNAPSHOT_DIR"]

    /// Thirty graded images with source photos, sorted into groups.
    private func filled() async throws -> (library: TestLibrary, model: AppModel) {
        let library = try TestLibrary()
        try library.create { db in
            let subjects = ["Subject One", "Subject Two", nil], letters = ["A", "B", "C", "D", "F"]
            for id in 1...30 {
                let hue = Double(id) / 30, file = library.folder.appending(path: "ComfyUI_\(String(format: "%05d", id))_.png")
                try Synthetic.write(file, width: id % 3 == 0 ? 640 : 480, height: id % 3 == 0 ? 400 : 640,
                                    left: CGColor(red: hue, green: 0.5, blue: 1 - hue, alpha: 1),
                                    right: CGColor(red: 1 - hue, green: hue, blue: 0.5, alpha: 1))
                try db.addImage(Int64(id), path: file.path, status: id == 7 ? "cloud_only" : "present", created: 1_766_000_000 + Double(id) * 9000,
                                model: id % 2 == 0 ? "Flux 2 dev" : "Qwen Image Edit 2511", subject: subjects[id % 3],
                                prompt: "Studio portrait, soft window light, 85mm lens, neutral background, test \(id)", likenessTransfer: true)
                if id % 6 != 0, id != 7 {
                    let letter = letters[id % 5]
                    try db.addAnalysis(Int64(id), grade: 95 - Double(id % 5) * 14, letter: letter, verdict: id % 5 < 2 ? "pass" : id % 5 == 4 ? "fail" : "review",
                                       likeness: ["pass", "review", "fail", "not_graded"][id % 4], summary: "The left hand has six fingers and the text on the sign can’t be read.")
                    try db.addIssue(Int64(id), severity: 5, category: "hands", text: "The left hand has six fingers.", box: (0.12, 0.5, 0.3, 0.25))
                    try db.addIssue(Int64(id), severity: 2, category: "text", text: "The sign behind the subject can’t be read.", box: (0.55, 0.08, 0.35, 0.15))
                }
            }
            try db.execute("""
                INSERT INTO reviews (image_id, decision, rating, reviewed_at) VALUES (2, 'keep', 4, 0), (4, 'reject', 1, 0), (8, 'keep', 5, 0);
                UPDATE analyses SET analyzed_at = 1766500000 + image_id * 14 - (image_id % 3) * 90000, duration_s = 14;
                INSERT INTO image_models SELECT id, 'lora', 'film_grain_v3', 0.8 FROM images WHERE id % 2 = 0;
                UPDATE images SET seed = 123456789, steps = 28, cfg = 3.5, sampler = 'euler', scheduler = 'simple', width = 480, height = 640;
                """)
        }
        let photo = library.folder.appending(path: "Teal and orange.png"), code = String(repeating: "ab12", count: 16)
        try Synthetic.write(photo, width: 400, height: 500, left: CGColor(red: 0, green: 0.6, blue: 0.6, alpha: 1), right: CGColor(red: 1, green: 0.6, blue: 0.2, alpha: 1))
        do {
            let db = try SQLiteConnection(path: library.database.path, create: true)
            try db.execute("""
                INSERT INTO source_files VALUES ('\(photo.path)', 1, 1, '\(code)');
                INSERT INTO image_sources (image_id, role, filename, resolved_path, sha256, match_status)
                    SELECT id, 'face', '\(code).jpg', '\(photo.path)', '\(code)', 'found' FROM images WHERE id % 2 = 1;
                INSERT INTO image_sources (image_id, role, filename, match_status) SELECT id, 'unknown', '\(String(repeating: "0", count: 64)).jpg', 'missing' FROM images WHERE id = 9;
                UPDATE images SET source_key = 'a', source_label = 'Teal And Orange' WHERE id % 2 = 1;
                """)
        }
        let model = library.model()
        await model.start()
        model.query = ViewQuery(groups: [.subject, .model], sort: .worst)
        await model.settle()
        model.click(first, command: false, shift: false)
        return (library, model)
    }

    private let first: Int64 = 9

    // In parts, so scripts/test can run them side by side. Drawing keeps one processor core busy.

    @Test(.enabled(if: directory != nil)) func drawGrid() async throws {
        let (library, model) = try await filled()
        defer { library.remove() }
        try await draw(RootView().environment(model), "grid-light", dark: false)
        try await draw(RootView().environment(model), "grid-dark", dark: true)
        model.query.groups = [.source]
        await model.settle()
        try await draw(RootView().environment(model), "by-source", dark: false)
        model.show(.smart(.recentlyAnalyzed))
        await model.settle()
        try await draw(RootView().environment(model), "recently-analyzed", dark: false)
        try await drawVersions(library, model)
        model.show(.smart(.all))
        model.query.groups = [.subject, .model]
        model.query.scope = .smart(.cloudOnly)
        await model.settle()
        try await draw(RootView().environment(model), "cloud", dark: false)
        model.query.scope = .smart(.all)
        await model.settle()
        model.showSource = false
        model.click(first, command: false, shift: false)
        // Panels with see-through backgrounds don't draw inside the full window, so they are drawn alone too.
        try await draw(InspectorView().environment(model), "inspector", dark: false, size: CGSize(width: 310, height: 1000))
        try await draw(SidebarView().environment(model), "sidebar", dark: false, size: CGSize(width: 230, height: 620))
        try await draw(ArrangedNarrow().environment(model), "narrow", dark: false, size: CGSize(width: 440, height: 400))
        model.query.filter = ImageFilter(letters: ["D", "F"], issues: ["hands"])
        await model.settle()
        try await draw(RootView().environment(model), "filtered", dark: false)
        try await draw(FilterPanel().environment(model), "filter", dark: false, size: CGSize(width: 380, height: 520))
        try await draw(FilterPanel(forRecipes: true).environment(model), "filter-recipes", dark: true, size: CGSize(width: 380, height: 220))
        model.query.filter = ImageFilter(leastRating: 5)
        await model.settle()
        try await draw(RootView().environment(model), "filtered-empty", dark: true)
    }

    @Test(.enabled(if: directory != nil)) func drawRecipes() async throws {
        let (library, model) = try await filled()
        defer { library.remove() }
        do {
            let db = try SQLiteConnection(path: library.database.path, create: true)
            let prompts = ["Studio portrait, soft window light, 85mm lens, neutral background", "A lighthouse at dusk, long exposure, heavy clouds over the sea",
                           "Product shot of a ceramic teapot on linen, top light", "Paper cut-out of a mountain village in winter"]
            for id in 1...7 {
                let hue = Double(id) / 7, picture = library.folder.appending(path: "recipe-\(id).jpg")
                try Synthetic.write(picture, width: id % 3 == 0 ? 640 : 420, height: id % 3 == 0 ? 400 : 600,
                                    left: CGColor(red: hue, green: 0.4, blue: 0.7, alpha: 1), right: CGColor(red: 0.9, green: hue, blue: 0.4, alpha: 1))
                let workflow: SQLValue = id == 5 ? .null : .data(try (Data("{}".utf8) as NSData).compressed(using: .zlib) as Data)
                let details = #"{"models":[{"kind":"lora","name":"film_grain_v3","strength":0.8}],"sources":[{"role":"face","filename":"Teal and orange.png"}],"issues":[{"category":"hands","severity":5,"description":"The left hand has six fingers."},{"category":"text","severity":2,"description":"The sign behind the subject can’t be read."}]}"#
                try db.run("""
                    INSERT INTO recipes (id, fingerprint, created_at, updated_at, state, note, filename, made_at, width, height, positive_prompt, negative_prompt, model_name, model_family,
                                         seed, steps, cfg, sampler, scheduler, grade, letter, details, prompt_data, workflow_data, preview)
                    VALUES (?1, ?1, 1, ?1, ?2, ?3, ?4, 1766000000, 1024, 1536, ?5, 'blurry, low quality', ?6, 'Flux', 123456789, 28, 3.5, 'euler', 'simple', ?7, ?8, ?9, ?10, ?10, ?11)
                    """, [.int(Int64(id)), .text(id == 2 ? "done" : "try"), id % 2 == 1 ? .text("Same prompt with Qwen, and hands out of frame") : .null, .text("ComfyUI_0004\(id)_.png"),
                          .text(prompts[id % 4]), .text(id % 2 == 0 ? "Flux 2 dev" : "Qwen Image Edit 2511"), .double(70 - Double(id) * 4), .text(id < 4 ? "D" : "F"),
                          .text(details), workflow, .data(try Data(contentsOf: picture))])
                try db.run("INSERT INTO recipe_images (recipe_id, image_id, is_shown, filename, seed, grade, letter, added_at) VALUES (?1, ?2, 1, ?3, 123456789, 62, 'D', 1)",
                           [.int(Int64(id)), id < 4 || id == 7 ? .int(id == 7 ? 9 : Int64(id)) : .null, .text("ComfyUI_0004\(id)_.png")])
            }
            try db.execute("INSERT INTO recipe_images (recipe_id, filename, seed, grade, letter, added_at) VALUES (7, 'ComfyUI_00051_.png', 987654321, 55, 'F', 1)")
        }
        await model.reload()
        try await draw(RootView().environment(model), "recipes-marks", dark: false)
        model.show(.recipes)
        await model.settle()
        model.recipes.selection = [7]
        model.recipes.message = Notice(text: "Saved 5 recipes from 12 images. 1 image had no readable workflow, so only what the library knows was saved for it.")
        try await draw(RootView().environment(model), "recipes-light", dark: false)
        model.recipes.message = nil
        model.recipes.state = nil
        try await draw(RootView().environment(model), "recipes-dark", dark: true)
        try await draw(RecipeInspector().environment(model), "recipes-inspector", dark: false, size: CGSize(width: 310, height: 1250))
        try await draw(SidebarView().environment(model), "recipes-sidebar", dark: false, size: CGSize(width: 230, height: 680))
        try await draw(RecipesView().environment(model), "recipes-narrow", dark: false, size: CGSize(width: 440, height: 500))
        model.recipes.selection = []
        await model.recipes.delete(Array(1...7))
        try await draw(RootView().environment(model), "recipes-empty", dark: false)
        model.show(.smart(.all))
        await model.settle()
        model.openViewer(first)
        try await draw(RootView().environment(model), "recipes-viewer", dark: false)
    }

    @Test(.enabled(if: directory != nil)) func drawAccuracy() async throws {
        let library = try TestLibrary()
        defer { library.remove() }
        try library.create { db in
            try db.execute("BEGIN")
            for id in 1...240 {
                let grade = Double(id * 37 % 100), isKept = id % 9 == 0 ? grade < 60 : grade >= 60
                try db.addImage(Int64(id), status: isKept || id % 3 == 0 ? "present" : "trashed")
                try db.addAnalysis(Int64(id), grade: grade, letter: "C", verdict: grade >= 80 ? "pass" : grade < 55 ? "fail" : "review")
                try db.run("INSERT INTO reviews (image_id, decision, reviewed_at) VALUES (?, ?, 0)", [.int(Int64(id)), .text(isKept ? "keep" : "reject")])
                if id % 4 == 0 || isKept && id % 2 == 0 { try db.addIssue(Int64(id), severity: 4) }
                if !isKept, id % 3 != 0 { try db.addIssue(Int64(id), severity: 5, category: "face", text: "Distorted") }
                if id % 5 == 0 { try db.addIssue(Int64(id), severity: 3, category: "skin", text: "Plastic") }
                if id % 60 == 0 { try db.addIssue(Int64(id), severity: 3, category: "text", text: "Garbled") }
            }
            try db.execute("INSERT INTO image_versions (image_id, set_id) VALUES (3, 3), (240, 3); COMMIT")
        }
        let model = library.model()
        await model.start()
        model.show(.accuracy)
        await model.settle()
        try await draw(RootView().environment(model), "accuracy-light", dark: false)
        try await draw(AccuracyView().environment(model), "accuracy-dark", dark: true, size: CGSize(width: 760, height: 860))
        try await draw(AccuracyView().environment(model), "accuracy-narrow", dark: false, size: CGSize(width: 420, height: 900))
        model.show([9, 18], titled: "Failed, but you kept them")
        await model.settle()
        try await draw(RootView().environment(model), "accuracy-images", dark: false)
        let empty = try TestLibrary()
        defer { empty.remove() }
        try empty.create { try $0.addImage(1) }
        let new = empty.model()
        await new.start()
        new.show(.accuracy)
        await new.settle()
        try await draw(RootView().environment(new), "accuracy-empty", dark: false)
    }

    /// Three sets: sizes of one image, one with an unknown size, and one that is half decided.
    private func drawVersions(_ library: TestLibrary, _ model: AppModel) async throws {
        model.show(.smart(.versions))
        await model.settle()
        try await draw(RootView().environment(model), "versions-first", dark: false)
        try SQLiteConnection(path: library.database.path, create: false).execute("""
            INSERT INTO image_versions VALUES (1, 1), (4, 1), (5, 1), (2, 2), (7, 2), (3, 3), (6, 3);
            INSERT INTO image_looks SELECT id, 1, mtime, 'file', NULL, 1, x'' FROM images WHERE id != 14;
            UPDATE images SET width = 480 * (1 + id % 3), height = 640 * (1 + id % 3);
            UPDATE images SET width = NULL WHERE id = 7;
            """)
        await model.reload()
        await model.settle()
        try await draw(RootView().environment(model), "versions", dark: false)
        try await draw(ArrangedNarrow().environment(model), "versions-narrow", dark: true, size: CGSize(width: 560, height: 500))
    }

    @Test(.enabled(if: directory != nil)) func drawViewer() async throws {
        let (library, model) = try await filled()
        defer { library.remove() }
        model.openViewer(first)
        try await draw(RootView().environment(model), "viewer", dark: true)
        model.closeViewer()
        await model.settle()
        model.selection = Set(model.arrangement.order.prefix(3))
        model.openCompare()
        try await draw(RootView().environment(model), "compare", dark: false)
        model.closeViewer()
    }

    @Test(.enabled(if: directory != nil)) func drawLive() async throws {
        let (library, model) = try await filled()
        defer { library.remove() }
        let watched = try #require(model.item(9))
        func event(_ kind: String, _ rest: String) -> String { #"echo '{"event":"live","image_id":9,"path":"\#(watched.path)","kind":"\#(kind)"\#(rest)}'"# }
        let looking = [
            event("open", #","model":"qwen3.8:27b-mxfp8""#),
            event("plan", #","faces":[[0.3,0.1,0.2,0.25]],"hands":[[0.15,0.55,0.12,0.15],[0.7,0.6,0.12,0.15]],"crops":[{"part":"face","box":[0.2,0.02,0.4,0.5]},{"part":"hand","box":[0.1,0.5,0.25,0.3]},{"part":"hand","box":[0.6,0.5,0.25,0.3]}]"#),
            event("look", #","step":1"#), event("note", #","text":"Main subject: Color blocks""#), event("note", #","text":"Figure on the left: 1 head, 2 arms, 0 legs""#),
            event("found", #","issue":{"category":"text","severity":2,"confidence":0.8,"description":"The sign in the corner can not be read.","x":0.62,"y":0.08,"w":0.3,"h":0.15}"#),
            event("look", #","step":3"#), event("note", #","text":"Hand: 6 fingers visible""#),
            event("found", #","issue":{"category":"hands","severity":5,"confidence":0.9,"description":"The left hand has six fingers.","x":0.14,"y":0.56,"w":0.14,"h":0.15}"#),
        ].joined(separator: "\n")
        let hold = library.folder.appending(path: "hold")
        try Data().write(to: hold)
        try library.writeEngine("echo '{\"event\":\"start\",\"total\":8}'\n\(looking)\nwhile [ -e \"\(hold.path)\" ]; do sleep 0.05; done\necho '{\"event\":\"result\",\"analyzed\":1}'")
        model.analyze([9, 10, 12, 3, 14, 5, 16, 18], again: true)
        while model.live?.issues.count != 2 { try await Task.sleep(for: .milliseconds(10)) }
        try await draw(RootView().environment(model), "live-button", dark: false)
        model.show(.queue)
        await model.settle()
        try await draw(RootView().environment(model), "queue", dark: false)
        model.show(.smart(.all))
        await model.settle()
        model.openLive()
        try await draw(RootView().environment(model), "live", dark: true)
        try FileManager.default.removeItem(at: hold)
        while model.job != nil { try await Task.sleep(for: .milliseconds(50)) }
        try library.writeEngine("\(looking)\n\(event("graded", #","grade":34,"letter":"F","verdict":"fail","summary":"The left hand has six fingers, plus 1 other issue.","issues":[]"#))\necho '{\"event\":\"result\",\"analyzed\":1}'")
        model.analyze([9], again: true)
        while model.live?.graded == nil || model.job != nil { try await Task.sleep(for: .milliseconds(50)) }
        try await draw(RootView().environment(model), "live-graded", dark: false)

        // What was left of an earlier queue, then a running analysis that could move to a rented GPU.
        for (key, value) in ["app_queue": "10 12 3 14", "remote_enabled": "1", "remote_whole": "1"] { model.setSetting(key, value) }
        await model.finishWrites()
        let next = library.model(keys: MemoryKeyStore("k"))
        await next.start()
        await next.settle()
        try await draw(RootView().environment(next), "saved-queue", dark: false)
        try Data().write(to: hold)
        try library.writeEngine("echo '{\"event\":\"start\",\"total\":8}'\n\(looking)\nwhile [ -e \"\(hold.path)\" ]; do sleep 0.05; done\necho '{\"event\":\"result\",\"analyzed\":1}'")
        next.continueQueue()
        while next.live?.issues.count != 2 { try await Task.sleep(for: .milliseconds(10)) }
        next.openLive()
        try await draw(RootView().environment(next), "live-join", dark: false)
        next.review(ReviewChange(decision: .reject), for: next.queue, named: "Reject")
        try await draw(RootView().environment(next), "only-rejects", dark: false)
        try FileManager.default.removeItem(at: hold)
        while next.job != nil { try await Task.sleep(for: .milliseconds(50)) }
    }

    @Test(.enabled(if: directory != nil)) func drawSheets() async throws {
        let (library, model) = try await filled()
        defer { library.remove() }
        try await draw(OrganizeSheet(ids: model.arrangement.order).environment(model), "organize", dark: false, size: CGSize(width: 760, height: 640))
        try library.writeEngine(#"""
        cat > "$OUT" <<END
        {"version":1,"template":"x","dest":"/Pictures/Sorted","moves":[
        {"image_id":1,"src":"/Pictures/output/a/1.png","dst":"/Pictures/Sorted/Subject One/Flux 2/1.png","renamed":false},
        {"image_id":2,"src":"/Pictures/output/b/1.png","dst":"/Pictures/Sorted/Subject One/Flux 2/1 (2).png","renamed":true},
        {"image_id":3,"src":"/Pictures/output/b/3.png","dst":"/Pictures/Sorted/Subject Two/Qwen/3.png","renamed":false}],
        "duplicates":[{"image_id":4,"path":"/Pictures/output/c/1.png","keep_id":1,"keep":"/Pictures/output/a/1.png"}]}
        END
        echo '{"event":"result","moves":3}'
        """#)
        model.organizeChoice.destination = "/Pictures/Sorted"
        try await draw(OrganizeSheet(ids: [1, 2, 3], previewsAtOnce: true).environment(model), "organize-preview", dark: false, size: CGSize(width: 760, height: 640))
        try await draw(LibrarySettings().environment(model), "library-settings", dark: false, size: CGSize(width: 700, height: 900))
        model.isOnEncryptedDrive = true
        try await draw(LibrarySettings().environment(model), "library-settings-drive", dark: false, size: CGSize(width: 700, height: 560))
        model.seal = LibrarySeal(LibraryKey(id: "x", bytes: Data(0..<32)))
        model.setSetting("sidecar_location", "off")
        try await draw(LibrarySettings().environment(model), "library-settings-encrypted", dark: false, size: CGSize(width: 700, height: 560))
        model.seal = nil
        model.isOnEncryptedDrive = false
        try await draw(EncryptLibrarySheet().environment(model), "encrypt-library", dark: false, size: CGSize(width: 560, height: 560))
        try await draw(LibraryAwayView(problem: .locked).environment(model), "library-locked", dark: false)
        try await draw(LibraryMoveSheet(isHome: false).environment(model), "move-library", dark: false, size: CGSize(width: 540, height: 440))
        try await draw(LibraryAwayView(problem: .driveMissing("Private")).environment(model), "library-away", dark: false)
        try await draw(SettingsView().environment(model), "settings", dark: false, size: CGSize(width: 580, height: 480))
        try await draw(GradingSettings().environment(model), "settings-grading", dark: false, size: CGSize(width: 580, height: 900))

        try library.writeEngine(#"""
        case "$CMD" in
        workflow) echo '{"event":"result","slots":[{"node":"4","title":"Body Reference","file":"pose.png"},{"node":"3","title":"Face Reference","file":"face.png"}],"opens":true}';;
        comfy) echo '{"event":"result","found":[{"address":"http://127.0.0.1:8188","version":"0.50.0","here":true}]}';;
        *) echo '{"event":"result"}';;
        esac
        """#)
        model.prompts.open(first)
        try await draw(PromptSheet(id: first).environment(model), "prompt-empty", dark: false, size: CGSize(width: 820, height: 720))
        model.prompts.open(first)
        model.prompts.mode = .edit
        model.prompts.wish = "A snowy mountain village at night"
        model.prompts.prompt = "Replace the plain backdrop with a snowy mountain village at night, with lit wooden cabins under a starry sky. Keep her face, hair, coat and pose, the framing and the camera angle exactly the same. Match the cool light and soft shadows of the night."
        try await draw(PromptSheet(id: first).environment(model), "prompt-edit", dark: true, size: CGSize(width: 820, height: 780))
        model.sheet = nil

        try await draw(RemoteSettings().environment(model), "rented-gpu-settings", dark: false, size: CGSize(width: 580, height: 1520))
    }

    @Test(.enabled(if: directory != nil), .timeLimit(.minutes(2))) func drawOtherLibraries() async throws {
        let renting = try TestLibrary()
        defer { renting.remove() }
        try renting.create { db in
            for id in 1...2 { try db.addImage(Int64(id)) }
            try db.execute("INSERT INTO settings VALUES ('remote_enabled', '1'), ('remote_min_images', '2'), ('remote_keep_minutes', '0')")
        }
        func event(_ rest: String) -> String { #"{"event":"live","image_id":1,"path":"/nowhere/1.png",\#(rest)}"# + "\n" }
        try Data((event(#""kind":"open","model":"qwen3.8:27b-mxfp8""#)
            + event(#""kind":"plan","faces":[[0.3,0.1,0.2,0.25]],"hands":[[0.15,0.55,0.12,0.15]],"crops":[{"part":"face","box":[0.2,0.02,0.4,0.5]},{"part":"mouth","box":[0.3,0.3,0.2,0.1]},{"part":"hand","box":[0.1,0.5,0.25,0.3]}]"#)
            + event(#""kind":"look","step":2"#) + event(#""kind":"checked","part":"face","view":"wide","on":"mac","sent":false,"why":"faces""#)
            + event(#""kind":"look","step":3"#) + event(#""kind":"checked","part":"mouth","view":"wide","on":"runpod","sent":true,"seconds":2.4"#)
            + event(#""kind":"look","step":4"#) + event(#""kind":"checked","part":"hand","view":"wide","on":"runpod","sent":true,"seconds":3.1"#)).utf8)
            .write(to: renting.folder.appending(path: "live.txt"))
        try renting.writeEngine(RentedGPUTests.engine)
        FileManager.default.createFile(atPath: renting.folder.appending(path: "hold").path, contents: nil)
        let renter = renting.model(keys: MemoryKeyStore("key"))
        await renter.start()
        renter.analyze([1, 2])
        while renter.rented.question == nil { try await Task.sleep(for: .milliseconds(20)) }
        let step = renting.folder.appending(path: "step")
        try Data("model".utf8).write(to: step)
        renter.rented.answer(try #require(renter.rented.question), useGPU: true)
        while renter.rented.status?.step != .model || renter.live?.current == nil { try await Task.sleep(for: .milliseconds(20)) }
        renter.openLive()
        try await draw(RootView().environment(renter), "rented-gpu-starting", dark: false)
        try FileManager.default.removeItem(at: step)
        while renter.rented.status?.state != .ready || renter.job == nil { try await Task.sleep(for: .milliseconds(20)) }
        try await draw(RootView().environment(renter), "rented-gpu-badge", dark: false)
        while renter.rented.tally.sentCount != 2 { try await Task.sleep(for: .milliseconds(20)) }
        renter.openLive()
        try await draw(RootView().environment(renter), "rented-gpu-live", dark: false)
        try FileManager.default.removeItem(at: renting.folder.appending(path: "hold"))
        while renter.rented.status != nil || renter.job != nil { try await Task.sleep(for: .milliseconds(20)) }
        FileManager.default.createFile(atPath: renting.folder.appending(path: "hold").path, contents: nil)
        let live = renting.folder.appending(path: "live.txt")
        try Data(String(contentsOf: live, encoding: .utf8).split(separator: "\n").filter { !$0.contains("checked") }.joined(separator: "\n").appending("\n").utf8).write(to: live)
        renter.analyze([1], again: true)
        while renter.live?.current?.id != 4 { try await Task.sleep(for: .milliseconds(20)) }
        renter.openLive()
        try await draw(RootView().environment(renter), "rented-gpu-not-used", dark: false)
        try FileManager.default.removeItem(at: renting.folder.appending(path: "hold"))
        while renter.job != nil { try await Task.sleep(for: .milliseconds(20)) }
        renter.setSetting("remote_keep_minutes", "10")
        renter.setSetting("remote_whole", "1")
        try FileManager.default.removeItem(at: live)
        renter.analyze([1, 2], again: true)
        while renter.rented.question == nil { try await Task.sleep(for: .milliseconds(20)) }
        renter.rented.answer(try #require(renter.rented.question), useGPU: true)
        #expect(renter.alert == nil)
        #expect(NSApp.modalWindow == nil && NSApp.windows.allSatisfy { $0.attachedSheet == nil })
        while !(renter.rented.isWaiting && renter.job == nil && renter.rented.status?.unusedUntil != nil) { try await Task.sleep(for: .milliseconds(20)) }
        try await draw(RootView().environment(renter), "rented-gpu-waiting", dark: false)
        try await draw(RemoteSettings().environment(renter), "rented-gpu-settings-waiting", dark: false, size: CGSize(width: 580, height: 1500))
        await renter.rented.end()

        // A queue that needs longer than its pod may stay.
        let long = try TestLibrary()
        defer { long.remove() }
        try long.create { db in
            for id in 1...60 { try db.addImage(Int64(id)) }
            try db.execute("INSERT INTO settings VALUES ('remote_enabled', '1'), ('remote_min_images', '2'), ('remote_whole', '1'), ('remote_max_minutes', '10'), ('app_gpu_pace_whole', '20')")
        }
        try long.writeEngine(RentedGPUTests.engine)
        try Data((event(#""kind":"open","model":"qwen3.8:27b-mxfp8""#) + event(#""kind":"plan","faces":[],"hands":[],"crops":[]"#) + event(#""kind":"look","step":1"#)).utf8)
            .write(to: long.folder.appending(path: "live.txt"))
        FileManager.default.createFile(atPath: long.folder.appending(path: "hold").path, contents: nil)
        let late = long.model(keys: MemoryKeyStore("key"))
        await late.start()
        late.analyze(Array(1...60))
        while late.rented.question == nil { try await Task.sleep(for: .milliseconds(20)) }
        let question = try #require(late.rented.question)
        try await draw(GPUQuestionSheet(question: question).environment(late), "gpu-question", dark: false, size: CGSize(width: 460, height: 560))
        late.rented.answer(question, useGPU: true)
        while late.rented.status?.state != .ready || late.live?.current == nil { try await Task.sleep(for: .milliseconds(20)) }
        // Bars with see-through backgrounds don't draw inside the full window.
        let bars = VStack(spacing: 0) { RentedGPUPanel().frame(width: 330); Spacer(); WaitingBar(); RentedGPUBadge(); GPUTimeBar(); StatusBar() }
            .background(Color(nsColor: .windowBackgroundColor)).environment(late)
        try await draw(bars, "gpu-too-short", dark: false, size: CGSize(width: 1000, height: 640))
        guard case .short(_, let terms) = late.rented.outlook() else { throw CancellationError() }
        late.rented.rentAnother(terms)
        try await draw(bars, "gpu-another-planned", dark: true, size: CGSize(width: 1000, height: 640))
        late.rented.dontRentAnother()
        FileManager.default.createFile(atPath: long.folder.appending(path: "times-up").path, contents: nil)
        while !late.rented.isTimeUp { try await Task.sleep(for: .milliseconds(20)) }
        try await draw(bars, "gpu-time-up", dark: false, size: CGSize(width: 1000, height: 640))
        late.rented.keepMacFree(true)
        try await draw(bars, "gpu-mac-free", dark: false, size: CGSize(width: 1000, height: 640))
        late.show(.queue)
        await late.settle()
        try await draw(QueueHeader().environment(late), "queue-waiting", dark: true, size: CGSize(width: 900, height: 70))
        late.rented.keepMacFree(false)
        try FileManager.default.removeItem(at: long.folder.appending(path: "hold"))
        while late.job != nil { try await Task.sleep(for: .milliseconds(20)) }

        // Several side by side.
        FileManager.default.createFile(atPath: long.folder.appending(path: "hold").path, contents: nil)
        late.setSetting("app_gpu_speed_whole", "300.00 150.00 0.00")
        late.setSetting("remote_max_minutes", "60")
        late.analyze(Array(1...60), again: true)
        while late.rented.question == nil { try await Task.sleep(for: .milliseconds(20)) }
        let many = try #require(late.rented.question)
        #expect(many.plans.count == 4 && many.choice.helpful == 2 && many.choice.limit != nil)
        try await draw(GPUQuestionSheet(question: many).environment(late), "gpu-question-slider", dark: false, size: CGSize(width: 460, height: 620))
        try await draw(GPUQuestionSheet(question: many, position: 1).environment(late), "gpu-question-two", dark: true, size: CGSize(width: 460, height: 620))
        try await draw(GPUQuestionSheet(question: many, position: 3).environment(late), "gpu-question-four", dark: false, size: CGSize(width: 460, height: 660))
        late.rented.answer(many, useGPU: true, plan: many.plans[1])
        while late.rented.readyCount != 2 || late.live?.current == nil { try await Task.sleep(for: .milliseconds(20)) }
        try await draw(bars, "gpu-two", dark: false, size: CGSize(width: 1000, height: 640))
        try FileManager.default.removeItem(at: long.folder.appending(path: "hold"))
        while late.job != nil { try await Task.sleep(for: .milliseconds(20)) }
        await late.rented.end()

        let empty = try TestLibrary()
        defer { empty.remove() }
        try empty.create { try $0.execute("DELETE FROM roots") }
        let fresh = empty.model()
        await fresh.start()
        try await draw(WelcomeView().environment(fresh), "welcome", dark: false, size: CGSize(width: 900, height: 760))
        let away = try TestLibrary()
        defer { away.remove() }
        try away.create { db in
            for id in 1...30 { try db.addImage(Int64(id), path: "/cloud/\(id).png", status: "cloud_only") }
            try db.addImage(31)
            try db.addAnalysis(31, grade: 95, letter: "A", verdict: "pass")
        }
        let cloudy = away.model()
        await cloudy.start()
        cloudy.query.scope = .smart(.notAnalyzed)
        cloudy.notice = Notice(text: "Analyzed 11 images.")
        await cloudy.settle()
        try await draw(RootView().environment(cloudy), "empty-list", dark: false)
        fresh.setupFolders = ["/Volumes/Example/ComfyUI/output"]
        await fresh.addSourceFolders(["/Volumes/Example/ComfyUI/input"])
        try await draw(WelcomeView().environment(fresh), "welcome-chosen", dark: false, size: CGSize(width: 900, height: 760))
    }

    private static func isSame(_ a: NSBitmapImageRep, _ b: NSBitmapImageRep) -> Bool {
        guard let one = a.bitmapData, let two = b.bitmapData, a.bytesPerPlane == b.bytesPerPlane else { return false }
        return memcmp(one, two, a.bytesPerPlane) == 0
    }

    private func draw(_ view: some View, _ name: String, dark: Bool, size: CGSize = CGSize(width: 1360, height: 860)) async throws {
        let window = OffscreenWindow(size: size)
        let host = NSHostingView(rootView: AnyView(view.frame(width: size.width, height: size.height)))
        defer {
            host.rootView = AnyView(EmptyView())  // otherwise the screen lives on, and shows the model's next question as a real dialog
            host.layoutSubtreeIfNeeded()
            window.close()
        }
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = host
        window.orderFrontRegardless()
        let content = try #require(window.contentView?.superview ?? window.contentView)
        /// `scale` 0.25 is much quicker, and enough to see whether something changed.
        func picture(scale: Double) throws -> NSBitmapImageRep {
            let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(content.bounds.width * scale), pixelsHigh: Int(content.bounds.height * scale),
                                                       bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
            bitmap.size = content.bounds.size
            content.cacheDisplay(in: content.bounds, to: bitmap)
            return bitmap
        }
        // Done when nothing has changed for a while. Screens with a spinner never stand still, so there is a limit.
        try await Task.sleep(for: .milliseconds(150))
        var last = try picture(scale: 0.25), still = 0
        let limit = ContinuousClock.now + .seconds(1.5)
        while still < 3, ContinuousClock.now < limit {
            try await Task.sleep(for: .milliseconds(50))
            let next = try picture(scale: 0.25)
            still = Self.isSame(next, last) ? still + 1 : 0
            last = next
        }
        let bitmap = try picture(scale: 2)
        let folder = URL(fileURLWithPath: try #require(Self.directory))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try #require(bitmap.representation(using: .png, properties: [:])).write(to: folder.appending(path: "\(name).png"))
    }
}
