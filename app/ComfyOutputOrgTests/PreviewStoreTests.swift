import AppKit
import Testing
@testable import ComfyOutputOrg

struct PreviewStoreTests {
    private static let green = CGColor(red: 0, green: 1, blue: 0, alpha: 1)

    /// A library folder, a store that knows image 1, and an image that is red on the left.
    private func setUp(freeSpace: Int64 = 10_000_000_000) async throws -> (library: TestLibrary, store: PreviewStore, image: URL) {
        let library = try TestLibrary(), store = PreviewStore(freeSpace: { _ in freeSpace })
        let image = library.folder.appending(path: "wide.png")
        try Synthetic.write(image, width: 1600, height: 800)
        await store.open(library.folder)
        await store.update([1: 5.25], isOn: true)
        return (library, store, image)
    }

    private func files(_ library: TestLibrary) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: library.folder.appending(path: PreviewStore.folderName).path)) ?? []).sorted()
    }

    private func isRed(_ image: DecodedImage) throws -> Bool {
        let color = try #require(NSBitmapImageRep(cgImage: image.cgImage).colorAt(x: 5, y: 5)?.usingColorSpace(.sRGB))
        return color.redComponent > 0.7 && color.greenComponent < 0.3
    }

    private func waitFor(_ store: PreviewStore, count: Int) async throws {
        while await store.status.count != count { try await Task.sleep(for: .milliseconds(5)) }
    }

    @Test(.timeLimit(.minutes(1))) func anImageThatWasSeenIsSavedAndUsedNextTime() async throws {
        let (library, store, file) = try await setUp()
        defer { library.remove() }
        let saved = SavedPreview(store: store, id: 1)
        _ = try await ImageStore().thumbnail(path: file.path, status: .present, version: 5.25, pixels: 192, saved: saved)
        try await waitFor(store, count: 1)
        #expect(files(library) == ["1-5250.heic"])
        let preview = library.folder.appending(path: "\(PreviewStore.folderName)/1-5250.heic")
        let size = try #require(CGImageSourceCreateWithURL(preview as CFURL, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) })
        #expect(size.width == 1024 && size.height == 512)
        let mode = try FileManager.default.attributesOfItem(atPath: preview.deletingLastPathComponent().path)[.posixPermissions] as? Int
        #expect(mode == 0o700)

        // The original now looks different, but says it is unchanged. So red can only come from the preview.
        try Synthetic.write(file, width: 1600, height: 800, left: Self.green)
        await store.open(library.folder)
        await store.update([1: 5.25], isOn: true)
        let again = try await ImageStore().thumbnail(path: file.path, status: .present, version: 5.25, pixels: 192, saved: saved)
        #expect(try isRed(again) && again.size == CGSize(width: 192, height: 96) && !again.isPreview)
        // The viewer always shows the original.
        let full = try await ImageStore().full(path: file.path, status: .present, version: 5.25, saved: saved)
        #expect(try !isRed(full) && full.size.width == 1600)
        // A changed image isn't shown with its old preview, and that is replaced.
        await store.update([1: 6], isOn: true)
        #expect(try await !isRed(ImageStore().thumbnail(path: file.path, status: .present, version: 6, pixels: 192, saved: saved)))
        while files(library) != ["1-6000.heic"] { try await Task.sleep(for: .milliseconds(5)) }
        // A file that is gone isn't shown as if it were there.
        try FileManager.default.removeItem(at: file)
        await #expect(throws: LocalFile.Failure.missing) {
            try await ImageStore().thumbnail(path: file.path, status: .present, version: 6, pixels: 192, saved: saved)
        }
    }

    @Test(.timeLimit(.minutes(1))) func aDamagedPreviewIsMadeAgain() async throws {
        let (library, store, file) = try await setUp()
        defer { library.remove() }
        await store.make(1, path: file.path, status: .present, version: 5.25)
        let preview = library.folder.appending(path: "\(PreviewStore.folderName)/1-5250.heic")
        try Data("half a file".utf8).write(to: preview)
        #expect(try await isRed(ImageStore().thumbnail(path: file.path, status: .present, version: 5.25, pixels: 192, saved: SavedPreview(store: store, id: 1))))
        while (try? Data(contentsOf: preview).count) ?? 0 < 100 { try await Task.sleep(for: .milliseconds(5)) }
        #expect(await store.status.count == 1)
    }

    @Test(.timeLimit(.minutes(1))) func iCloudPreviewsAreFetchedOnceAndReplacedByTheOriginal() async throws {
        let (library, store, file) = try await setUp()
        defer { library.remove() }
        let saved = SavedPreview(store: store, id: 1), picture = try await ImageStore.decode(path: file.path, status: .present, pixels: 1024)
        let online = CloudPreviews(facts: { _ in .init(isDataless: true, size: 4_000_000) }, fetch: { _, pixels in #expect(pixels == 1024); return picture })
        let offline = CloudPreviews(facts: { _ in .init(isDataless: true, size: 4_000_000) }, fetch: { _, _ in throw CocoaError(.fileReadUnknown) })
        func look(_ previews: CloudPreviews) async throws -> DecodedImage {
            try await ImageStore(previews: previews, isAway: { _ in true }).thumbnail(path: file.path, status: .cloudOnly, version: 5.25, pixels: 192, saved: saved)
        }
        await #expect(throws: LocalFile.Failure.cloudOnly) { try await look(offline) }
        let first = try await look(online)
        #expect(first.isPreview && first.size == CGSize(width: 192, height: 96) && files(library) == ["1-5250c.heic"])
        let later = try await look(offline)
        #expect(try later.isPreview && isRed(later))
        let full = try await ImageStore(previews: offline, isAway: { _ in true }).full(path: file.path, status: .cloudOnly, version: 5.25, saved: saved)
        #expect(full.isPreview && full.size.width == 1024)
        // Downloaded: made again from the original, which is sharper than iCloud's thumbnail.
        _ = try await ImageStore().thumbnail(path: file.path, status: .present, version: 5.25, pixels: 192, saved: saved)
        while files(library) != ["1-5250.heic"] { try await Task.sleep(for: .milliseconds(5)) }
        #expect(try await look(offline).isPreview)  // and still used after the download is removed
        #expect(await store.status.count == 1)
    }

    @Test func aTinyPictureFromICloudIsShownButNotSaved() async throws {
        let (library, store, file) = try await setUp()
        defer { library.remove() }
        let tiny = try await ImageStore.decode(path: file.path, status: .present, pixels: 160)
        let cloud = CloudPreviews(facts: { _ in .init(isDataless: true, size: 4_000_000) }, fetch: { _, _ in tiny })
        let image = try await ImageStore(previews: cloud, isAway: { _ in true })
            .thumbnail(path: file.path, status: .cloudOnly, version: 5.25, pixels: 192, saved: SavedPreview(store: store, id: 1))
        #expect(image.isPreview && image.size.width == 160 && files(library).isEmpty)
    }

    @Test func onlyWhatBelongsIsSavedAndKept() async throws {
        let (library, store, file) = try await setUp()
        defer { library.remove() }
        func make(_ id: Int64, _ version: Double = 5.25) async { await store.make(id, path: file.path, status: .present, version: version) }
        await make(2)       // not in the library
        await make(1, 4)    // not this version
        await store.make(1, path: file.path, status: .cloudOnly, version: 5.25)  // would need a download
        #expect(files(library).isEmpty)
        await store.turn(on: false)
        await make(1)
        #expect(files(library).isEmpty)
        await store.update([1: 5.25, 2: 5.25], isOn: true)
        await make(1)
        await make(2)
        let two = await store.status
        #expect(two.count == 2 && two.bytes > 0)
        // Leftovers of a crash go. Files that aren't ours stay, even with Clear.
        let folder = library.folder.appending(path: PreviewStore.folderName)
        try Data().write(to: folder.appending(path: "x.tmp"))
        try Data().write(to: folder.appending(path: "mine.txt"))
        await store.open(library.folder)
        await store.update([2: 5.25], isOn: true)
        await store.sweep()
        #expect(files(library) == ["2-5250.heic", "mine.txt"])
        await store.clear()
        #expect(files(library) == ["mine.txt"])
        #expect(await store.status == PreviewStore.Status())
        await store.close()
        await make(2)
        #expect(files(library) == ["mine.txt"])
    }

    @Test func roomIsLeftForTheLibraryAndAMissingDriveIsNotReplaced() async throws {
        let (library, store, file) = try await setUp(freeSpace: PreviewStore.spareSpace)
        defer { library.remove() }
        await store.make(1, path: file.path, status: .present, version: 5.25)
        #expect(files(library).isEmpty)
        #expect(await store.status.isPaused)

        let gone = PreviewStore(freeSpace: { _ in 10_000_000_000 }), place = library.folder.appending(path: "Drive/Library")
        await gone.open(place)
        await gone.update([1: 5.25], isOn: true)
        await gone.make(1, path: file.path, status: .present, version: 5.25)
        #expect(!FileManager.default.fileExists(atPath: library.folder.appending(path: "Drive").path))
        #expect(await gone.status.isPaused)
        #expect(PreviewStore.freeSpace(library.folder) ?? 0 > 0)
    }
}
