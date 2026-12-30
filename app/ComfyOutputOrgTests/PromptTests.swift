import Foundation
import Testing
@testable import ComfyOutputOrg

/// Prompt from Image, with a pretend engine. Nothing here looks at an image or contacts a ComfyUI.
@MainActor
@Suite(.timeLimit(.minutes(1)))
struct PromptTests {
    /// Notes each question from standard input. `away` makes the ComfyUI one on another computer.
    private static let engine = #"""
    D="$(dirname "$DB")"
    case "$CMD" in describe|workflow|comfy) read -r LINE; echo "$LINE" >> "$D/asked-$CMD.txt";; esac
    case "$ARGS" in
    *" index "*) while [ ! -f "$D/indexed" ]; do sleep 0.02; done; echo '{"event":"result"}';;
    *describe*) while [ -f "$D/hold" ]; do sleep 0.02; done
      [ -f "$D/fails" ] && { echo '{"event":"error","message":"Ollama is not running on this Mac."}'; exit 1; }
      echo '{"event":"result","prompt":"A woman on a pier."}';;
    *"workflow look"*) case "$LINE" in *recipe_id*) S='';; *) S='{"node":"4","title":"Body","file":"pose.png"},{"node":"3","title":"Face","file":"face.png"}';; esac
      [ -f "$D/bare" ] && { echo '{"event":"error","message":"This file has no workflow."}'; exit 1; }
      echo '{"event":"result","slots":['"$S"'],"opens":true}';;
    *"workflow run"*) echo '{"event":"result","prompt_id":"p","partly":null}';;
    *"workflow save"*) echo '{"event":"result","name":"1 new prompt"}';;
    *comfy*) [ -f "$D/none" ] && { echo '{"event":"result","found":[]}'; exit 0; }
      if [ -f "$D/away" ]; then echo '{"event":"result","found":[{"address":"http://192.168.1.20:8188","version":"0.50.0","here":false}]}'
      else echo '{"event":"result","found":[{"address":"http://127.0.0.1:8188","version":"0.50.0","here":true}]}'; fi;;
    *) echo '{"event":"result"}';;
    esac
    """#

    private func opened(_ files: String...) async throws -> (TestLibrary, PromptMaker, AppModel) {
        let library = try TestLibrary()
        try library.create { db in
            try db.addImage(1)
            try db.addImage(2)
            try db.execute("""
                UPDATE images SET model_family = 'SDXL' WHERE id = 2;
                INSERT INTO recipes (id, fingerprint, created_at, updated_at, filename, details, prompt_data) VALUES (5, 'a', 1, 1, 'r.png', '{"sources":[]}', x'00'),
                    (6, 'b', 1, 2, 's.png', '{"sources":[{"role":"body","filename":"b.png"}]}', x'00'), (7, 'c', 1, 3, 't.png', '{"sources":[]}', NULL);
                """)
        }
        try library.writeEngine(Self.engine)
        for file in files { try Data().write(to: library.folder.appending(path: file)) }
        let model = library.model()
        await model.start()
        model.prompts.open(1)
        let maker = model.prompts
        try await until { maker.workflow != .reading && maker.connection != .looking }
        return (library, maker, model)
    }

    private func until(_ line: Int = #line, _ condition: () -> Bool) async throws {
        for _ in 0..<2000 where !condition() { try await Task.sleep(for: .milliseconds(5)) }
        try #require(condition(), "Timed out in line \(line)")
    }

    private func asked(_ library: TestLibrary, _ command: String) throws -> [JSONValue] {
        try library.text("asked-\(command).txt").split(separator: "\n").map {
            let line = try JSONDecoder().decode(JSONValue.self, from: Data($0.utf8))
            return try JSONDecoder().decode(JSONValue.self, from: Data(try #require(line["request"]?.string).utf8))
        }
    }

    @Test func writesAndRunsWithoutShowingThePromptToOtherPrograms() async throws {
        let (library, maker, model) = try await opened()
        defer { library.remove() }
        #expect(model.sheet?.id == "prompt" && maker.slot == "4" && !maker.canDeliver)
        maker.write()
        try await until { maker.writingSince == nil }
        #expect(maker.prompt == "A woman on a pier." && maker.problem == nil && maker.canDeliver && maker.canAdd)
        #expect(try asked(library, "describe").last?["mode"]?.string == "text")
        maker.deliver(.run)
        try await until { maker.message != nil }
        #expect(maker.message?.isProblem == false && maker.question == nil)
        let sent = try #require(try asked(library, "workflow").last)
        #expect(sent["prompt"]?.string == "A woman on a pier." && sent["uses_image"]?.bool == false && sent["address"]?.string == "http://127.0.0.1:8188" && sent["image_id"]?.int == 1)
        #expect(!library.text("calls.txt").contains("pier") && !library.text("activity.jsonl").contains("pier"))
    }

    @Test func anEditNeedsAWishAndAPlaceForTheImage() async throws {
        let (library, maker, model) = try await opened()
        defer { withExtendedLifetime(model) { library.remove() } }  // the maker holds it weakly
        maker.mode = .edit
        #expect(!maker.canWrite && maker.style == .instruction)
        maker.wish = "Snow"
        #expect(maker.canWrite)
        maker.part = .item
        #expect(!maker.canWrite)
        maker.item = "the bag"
        maker.write()
        try await until { !maker.prompt.isEmpty }
        let question = try #require(try asked(library, "describe").last)
        #expect(question["replace"]?.string == "item" && question["item"]?.string == "the bag" && question["wish"]?.string == "Snow" && question["style"]?.string == "instruction")
        #expect(maker.recipeChoices.map(\.id) == [6])  // the others take no image, or can't be run
        maker.choose(recipe: 5)
        try await until { maker.workflow != .reading }
        #expect(maker.workflowProblem?.contains("takes no input image") == true && !maker.canDeliver)
        maker.mode = .text
        #expect(maker.workflowProblem == nil && maker.canDeliver && maker.recipeChoices.map(\.id) == [6, 5])
    }

    @Test func asksBeforeAnythingLeavesThisMac() async throws {
        let (library, maker, model) = try await opened("away")
        defer { library.remove() }
        maker.prompt = "Mine"
        maker.deliver(.save)
        #expect(maker.question == .save && maker.warning.contains("192.168.1.20") && maker.warning.contains("isn’t encrypted") && !maker.warning.contains("This image"))
        #expect(!library.text("calls.txt").contains("workflow save"))
        maker.confirm(.save, always: false)
        try await until { maker.message != nil }
        #expect(maker.message?.text.contains("1 new prompt") == true)
        maker.deliver(.run)
        #expect(maker.question == .run)
        maker.confirm(.run, always: true)
        try await until { maker.delivering == nil }
        maker.deliver(.run)
        #expect(maker.question == nil)
        try await until { maker.delivering == nil }
        #expect(model.setting(PromptMaker.trustedKey) == "http://192.168.1.20:8188")
        #expect(try asked(library, "workflow").last?["image_may_leave"]?.bool == false)

        // That yes was for prompts. An image needs one of its own.
        maker.mode = .edit
        maker.deliver(.run)
        #expect(maker.question == .run && maker.warning.hasPrefix("This image") && maker.delivering == nil)
        maker.confirm(.run, always: true)
        try await until { maker.delivering == nil }
        #expect(try asked(library, "workflow").last?["image_may_leave"]?.bool == true)
        maker.deliver(.run)
        #expect(maker.question == nil)
        try await until { maker.delivering == nil }
    }

    @Test func problemsAreSaidAndTheRestStillWorks() async throws {
        let (library, maker, model) = try await opened("bare", "none", "fails")
        defer { withExtendedLifetime(model) { library.remove() } }  // the maker holds it weakly
        #expect(maker.workflowProblem == "This file has no workflow." && maker.connection == .none && maker.server == nil)
        maker.write()
        try await until { maker.problem != nil }
        #expect(maker.problem == "Ollama is not running on this Mac." && maker.prompt.isEmpty && maker.canWrite)
        maker.prompt = "Typed"
        #expect(!maker.canDeliver)
    }

    @Test func closingStopsTheModelAndKeepsWhatWasWritten() async throws {
        let (library, maker, model) = try await opened("hold")
        defer { library.remove() }
        maker.prompt = "Mine"
        maker.write()
        try await until { library.text("asked-describe.txt").contains("text") }
        maker.close()
        try await until { maker.writingSince == nil }
        #expect(maker.prompt == "Mine" && maker.problem == nil)
        maker.open(1)
        #expect(maker.prompt == "Mine")
        maker.open(2)
        #expect(maker.prompt.isEmpty && maker.style == .tags)
        await model.prepareToQuit()
    }

    @Test(arguments: [false, true]) func theCopyFromICloudGoesAgainUnlessAnAnalysisWantsIt(isWanted: Bool) async throws {
        let library = try TestLibrary()
        defer { library.remove() }
        try library.create { db in
            try db.addImage(1, path: "/cloud/1.png", status: "cloud_only")
            try db.execute("INSERT INTO settings VALUES ('app_queue', '1')")
        }
        try library.writeEngine(Self.engine)
        let model = library.model()
        var here = false, removed: [String] = []
        model.cloudDownload.isLocal = { _ in here }
        model.cloudDownload.stamp = { _ in "same" }
        model.cloudDownload.removeLocalCopy = { removed.append($0) }
        await model.start()
        let maker = model.prompts
        maker.open(1)
        #expect(model.borrowed == ["/cloud/1.png": "same"])  // noted before the download starts
        try await until { maker.workflow != .reading && maker.connection != .looking }
        here = true
        try #require(model.inQueue([1]) == [1])
        let job = isWanted ? Task { await model.index(["/x"]) } : nil
        if isWanted { try await until { model.job != nil } }
        maker.close()
        if isWanted {
            try await Task.sleep(for: .milliseconds(200))
            #expect(removed.isEmpty && model.borrowed.count == 1)  // the analysis removes it later
            try Data().write(to: library.folder.appending(path: "indexed"))
            await job?.value
        } else {
            try await until { !removed.isEmpty }
            #expect(removed == ["/cloud/1.png"] && model.borrowed.isEmpty)
        }
    }

    @Test func theKeyIsUnderTheLeftHand() {
        #expect(KeyCommand(characters: "g", keyCode: 5, modifiers: [], focus: .none) == .writePrompt)
        #expect(KeyCommand(characters: "g", keyCode: 5, modifiers: [], focus: .text) == nil)
    }
}
