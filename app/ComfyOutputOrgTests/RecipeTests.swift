import AppKit
import Foundation
import Testing
@testable import ComfyOutputOrg

/// Recipes in the app: reading, saving beside other work, and never losing an image whose recipe isn't saved.
@MainActor
struct RecipeTests {
    /// Three images, and two recipes: one of the images 1 and 2, one whose image is gone.
    static func fill(_ db: SQLiteConnection, workflow: String = #"{"nodes":[1, 2.50]}"#) throws {
        for id in 1...3 as ClosedRange<Int64> { try db.addImage(id, model: "Model A") }
        func pack(_ text: String) throws -> SQLValue { .data(try (Data(text.utf8) as NSData).compressed(using: .zlib) as Data) }
        let details = #"{"models":[{"kind":"lora","name":"film_grain","strength":0.8},{"kind":"unet","name":"model_a","strength":null}],"sources":[{"role":"face","filename":"Teal.png"}],"issues":[{"category":"hands","severity":4,"description":"Six fingers"}]}"#
        try db.run("""
            INSERT INTO recipes (id, fingerprint, created_at, updated_at, note, filename, positive_prompt, model_name, seed, grade, letter, details, prompt_data, workflow_data)
            VALUES (1, 'a', 1, 1, 'Softer light', '2.png', 'A lighthouse at dusk', 'Model A', 7, 61, 'D', ?, ?, ?)
            """, [.text(details), try pack(#"{"3":{}}"#), try pack(workflow)])
        try db.run("INSERT INTO recipes (id, fingerprint, created_at, updated_at, state, filename, positive_prompt, model_name, details) VALUES (2, 'b', 1, 2, 'done', 'gone.png', 'A red kite', 'Model B', '{}')")
        try db.execute("""
            INSERT INTO recipe_images (recipe_id, image_id, is_shown, filename, seed, grade, letter, added_at) VALUES
              (1, 1, 0, '1.png', 6, 40, 'F', 1), (1, 2, 1, '2.png', 7, 61, 'D', 1), (2, NULL, 1, 'gone.png', 1, NULL, NULL, 1)
            """)
    }

    private func scene(_ body: (TestLibrary, AppModel) async throws -> Void) async throws {
        let library = try TestLibrary()
        defer { library.remove() }
        try library.create { try Self.fill($0) }
        let model = library.model()
        await model.start()
        await model.settle()
        try await body(library, model)
    }

    private static let saved = #"'{"event":"result","saved":1,"recipes":1,"new":1,"no_workflow":0,"left":[],"failed":[],"no_preview":[]}'"#

    @Test func theyAreReadWithTheirWorkflowAsItWas() async throws {
        try await scene { _, model in
            let book = model.recipes, one = try #require(book.recipe(1))
            #expect(book.all.map(\.id) == [2, 1] && book.ofImage == [1: 1, 2: 1])
            #expect(one.runs.map(\.seed) == [7, 6] && one.loras == [Recipe.Model(kind: "lora", name: "film_grain", strength: 0.8)])
            #expect(one.sources.map(\.filename) == ["Teal.png"] && one.problems.map(\.text) == ["Six fingers"] && one.hasWorkflow && !one.hasPreview)
            let workflow = try #require(await book.workflow(1))
            #expect(workflow.best == Data(#"{"nodes":[1, 2.50]}"#.utf8) && workflow.api == Data(#"{"3":{}}"#.utf8))
            #expect(await book.workflow(2) == RecipeWorkflow())
            #expect(book.originals(one) == [2, 1])
        }
    }

    @Test func aLibraryFromBeforeRecipesOpens() async throws {
        let library = try TestLibrary()
        defer { library.remove() }
        try library.create { db in
            try db.addImage(1)
            try db.execute("DROP TABLE recipe_images; DROP TABLE recipes")
        }
        let model = library.model()
        await model.start()
        #expect(model.phase == .ready && model.items.count == 1 && model.recipes.all.isEmpty && model.alert == nil)
    }

    @Test func theListIsFilteredAndSearched() async throws {
        try await scene { _, model in
            let book = model.recipes
            #expect(book.shown(search: "").map(\.id) == [1])  // done ones are out of the way
            book.state = nil
            #expect(book.shown(search: "").map(\.id) == [2, 1] && book.models == ["Model A", "Model B"])
            #expect(book.shown(search: "FILM light").map(\.id) == [1] && book.shown(search: "kite").map(\.id) == [2])
            book.model = "Model B"
            #expect(book.shown(search: "").map(\.id) == [2])
            book.model = nil
            book.click(2, among: [2, 1], command: false, shift: false)
            book.click(1, among: [2, 1], command: false, shift: true)
            #expect(book.selection == [1, 2])
            book.click(1, among: [2, 1], command: true, shift: false)
            #expect(book.selection == [2])

            model.show(.recipes)
            await model.settle()
            #expect(model.arrangement.count == 0 && model.selection.isEmpty && !model.handle(.saveRecipe(rejects: false)))
            await book.showInLibrary(1)
            #expect(model.query.scope == .smart(.all) && model.cursor == 1 && model.viewer == .single)
            book.show(image: 2)
            #expect(model.query.scope == .recipes && book.selection == [1] && model.viewer == .closed)
        }
    }

    @Test func notesStatesAndDeletingAreKept() async throws {
        try await scene { library, model in
            let book = model.recipes
            await book.setNote(1, "  Try Flux ")
            await book.set(.done, for: [1])
            #expect(book.recipe(1)?.note == "Try Flux" && book.recipe(1)?.state == .done)
            await book.setNote(1, " ")
            #expect(book.recipe(1)?.note == nil)
            await book.delete([1])
            #expect(book.all.map(\.id) == [2] && book.ofImage.isEmpty && model.items.count == 3)
            let again = library.model()
            await again.start()
            #expect(again.recipes.all.map(\.id) == [2])
        }
    }

    @Test(.timeLimit(.minutes(1))) func savingWorksDuringAnAnalysis() async throws {
        try await scene { library, model in
            let hold = library.folder.appending(path: "hold")
            try Data().write(to: hold)
            try library.writeEngine("""
                if [ "$CMD" = save-recipes ]; then echo \(Self.saved); exit 0; fi
                echo '{"event":"start","total":1}'
                while [ -e "\(hold.path)" ]; do sleep 0.02; done
                echo '{"event":"result","analyzed":1}'
                """)
            model.analyze([1])
            while !library.text("calls.txt").contains("analyze") { try await Task.sleep(for: .milliseconds(10)) }
            model.click(3, command: false, shift: false)
            #expect(model.handle(.saveRecipe(rejects: true)))
            #expect(model.recipes.saving == [3] && model.item(3)?.review.decision == .reject)
            await model.recipes.finish()
            #expect(model.job != nil && model.recipes.saving.isEmpty && model.alert == nil)
            #expect(library.text("ids-save-recipes.txt") == "3\n" && library.text("calls.txt").contains("save-recipes --picked --ids-file"))
            #expect(model.recipes.message == nil)  // the mark on the image is enough
            try FileManager.default.removeItem(at: hold)
            while model.job != nil { try await Task.sleep(for: .milliseconds(10)) }
        }
    }

    @Test(.timeLimit(.minutes(1))) func onlyImagesWithASavedRecipeGoToTheTrash() async throws {
        try await scene { library, model in
            model.review(ReviewChange(decision: .reject), for: [1, 2, 3], named: "Reject")
            try library.writeEngine("""
                if [ "$CMD" = trash ]; then echo '{"event":"result","batch_id":9,"trashed":1,"failed":0}'; exit 0; fi
                case "$ARGS" in
                  *--without-file*) echo '{"event":"result","saved":1,"recipes":1,"new":0,"no_workflow":1,"left":[],"failed":[],"no_preview":[]}';;
                  *) echo '{"event":"warning","message":"No recipe was saved: the file is damaged","path":"/nowhere/3.png"}'
                     echo '{"event":"result","saved":1,"recipes":1,"new":0,"no_workflow":0,"left":[2],"failed":[3],"no_preview":[]}';;
                esac
                """)
            await model.recipes.saveAndTrash([1, 2, 3])
            #expect(library.text("ids-trash.txt") == "1\n" && !library.text("calls.txt").contains("--include-cloud"))
            let question = try #require(model.recipes.cloudQuestion)
            #expect(question.ids == [2] && question.trashes)
            let message = try #require(model.recipes.message)
            #expect(message.isProblem && message.text.contains("1 image couldn’t be read and stayed where it was") && message.details == ["3.png: No recipe was saved: the file is damaged"])
            await model.recipes.saveAndTrash(question.ids, cloud: .withoutWorkflow)
            #expect(library.text("ids-trash.txt") == "2\n")

            // When saving fails as a whole, nothing is moved.
            try library.writeEngine("echo '{\"event\":\"error\",\"message\":\"The disk is full.\"}'; exit 1")
            await model.recipes.saveAndTrash([3])
            #expect(library.text("ids-trash.txt") == "2\n" && model.alert?.text == "The disk is full.")
        }
    }

    @Test(.timeLimit(.minutes(1))) func copiesFromICloudAreRemovedAgain() async throws {
        let library = try TestLibrary()
        defer { library.remove() }
        try library.create { try $0.addImage(1, status: "cloud_only") }
        let model = library.model()
        await model.start()
        let here = library.folder.appending(path: "here"), removed = library.folder.appending(path: "removed")
        model.cloudDownload.isLocal = { _ in FileManager.default.fileExists(atPath: here.path) }
        model.cloudDownload.stamp = { _ in "same" }
        model.cloudDownload.removeLocalCopy = { try Data($0.utf8).write(to: removed) }
        try library.writeEngine("""
            case "$ARGS" in *--include-cloud*) touch "\(here.path)"; echo \(Self.saved);; *) echo '{"event":"result","saved":0,"recipes":0,"new":0,"no_workflow":0,"left":[1],"failed":[],"no_preview":[]}';; esac
            """)
        model.recipes.save([1])
        await model.recipes.finish()
        let question = try #require(model.recipes.cloudQuestion)
        #expect(!question.trashes && !library.text("calls.txt").contains("--include-cloud"))
        model.recipes.answer(question, .download)
        await model.recipes.finish()
        #expect(library.text("removed") == "/nowhere/1.png" && model.borrowed.isEmpty)
    }

    @Test func aDraggedWorkflowIsARealFileNamedAfterTheImage() async throws {
        try await scene { _, model in
            let recipe = try #require(model.recipes.recipe(1)), data = Data("{}".utf8)
            let url = try #require(model.recipes.fileToDrag(data, of: recipe))
            defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
            let written = try Data(contentsOf: url)
            #expect(url.lastPathComponent == "2.json" && written == data)
        }
    }

    // MARK: With the real engine

    /// A picture as ComfyUI writes it: the workflow is in text chunks after the header.
    private func addWorkflow(_ texts: [(String, String)], to file: URL) throws {
        func crc(_ bytes: Data) -> UInt32 {
            ~bytes.reduce(~UInt32(0)) { value, byte in (0..<8).reduce(value ^ UInt32(byte)) { v, _ in v & 1 == 1 ? (v >> 1) ^ 0xEDB8_8320 : v >> 1 } }
        }
        func number(_ value: UInt32) -> Data { withUnsafeBytes(of: value.bigEndian) { Data($0) } }
        var png = try Data(contentsOf: file), chunks = Data()
        for (key, text) in texts {
            let body = Data("tEXt\(key)\0\(text)".utf8)
            chunks += number(UInt32(body.count - 4)) + body + number(crc(body))
        }
        png.insert(contentsOf: chunks, at: 33)
        try png.write(to: file)
    }

    @Test(.enabled(if: RealEngineTests.engine != nil), .timeLimit(.minutes(2))) func aRecipeOutlivesItsImageAndIsEncryptedWithTheLibrary() async throws {
        let library = try TestLibrary()
        defer { library.remove() }
        let base = try #require(realpath(library.folder.path, nil).map { String(cString: $0) }), pictures = URL(fileURLWithPath: base).appending(path: "pictures")
        try FileManager.default.createDirectory(at: pictures, withIntermediateDirectories: true)
        func prompt(_ seed: Int) -> String {
            #"{"1":{"class_type":"CheckpointLoaderSimple","inputs":{"ckpt_name":"made_up_model.safetensors"}},"2":{"class_type":"CLIPTextEncode","inputs":{"text":"A lighthouse at dusk, long exposure","clip":["1",1]}},"4":{"class_type":"EmptyLatentImage","inputs":{"width":64,"height":64,"batch_size":1}},"3":{"class_type":"KSampler","inputs":{"seed":\#(seed),"steps":20,"cfg":7.0,"sampler_name":"euler","scheduler":"normal","denoise":1.0,"model":["1",0],"positive":["2",0],"negative":["2",0],"latent_image":["4",0]}}}"#
        }
        let editor = #"{"nodes": [ {"id":1} ],  "version":0.4}"#
        for seed in 1...2 {
            let file = pictures.appending(path: "made-up-\(seed).png")
            try Synthetic.write(file, width: 60 + seed * 10)
            try addWorkflow([("prompt", prompt(seed)), ("workflow", editor)], to: file)
        }
        let model = library.model()
        model.engineDirectory = try #require(RealEngineTests.engine)
        await model.start()
        try #require(model.phase == .ready)
        await model.index([pictures.path])
        let ids = model.items.sorted { $0.filename < $1.filename }.map(\.id)
        #expect(ids.count == 2)
        model.review(ReviewChange(decision: .reject, notes: .some("Darker sky")), for: ids, named: "Reject")
        await model.recipes.saveAndTrash(ids)
        let batch = model.notice?.undoBatch
        #expect(model.alert == nil && model.items.isEmpty && model.recipes.all.count == 1, "\(model.alert?.text ?? "")")
        #expect(model.recipes.message?.text == "Saved 1 recipe from 2 images.")
        let recipe = try #require(model.recipes.all.first)
        #expect(recipe.runs.count == 2 && recipe.note == "Darker sky" && recipe.hasPreview && recipe.steps == 20 && recipe.prompt == "A lighthouse at dusk, long exposure")

        await model.undoFiles(batch: try #require(batch))  // nothing stays in the Trash
        #expect(model.items.count == 2 && model.recipes.ofImage.count == 2)
        await model.removeRoot(try #require(model.roots.first))
        #expect(model.items.isEmpty && model.recipes.all.map(\.id) == [recipe.id] && model.recipes.ofImage.isEmpty)

        await model.moveLibrary(LibraryMove(trashesOld: false, newKey: .random()))
        #expect(model.phase == .ready && model.isLibraryEncrypted, "\(model.librarySummary?.lines ?? [])")
        let workflow = try #require(await model.recipes.workflow(recipe.id))
        let seed = Int(try #require(recipe.seed))
        #expect(workflow.editor == Data(editor.utf8) && workflow.api == Data(prompt(seed).utf8))
        #expect(await model.recipes.preview(recipe.id)?.isEmpty == false)
        await model.prepareToQuit()
        #expect(try Data(contentsOf: model.location.database).range(of: Data("lighthouse".utf8)) == nil)
    }
}
