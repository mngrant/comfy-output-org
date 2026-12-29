import Foundation

/// The shared library. The engine owns the schema; the app writes only `reviews`, `settings` and parts of `recipes`.
actor LibraryDatabase {
    static let supportedVersion: Int64 = 1

    let connection: SQLiteConnection

    enum OpenFailure: Error, LocalizedError {
        case notInitialized, newerVersion

        var errorDescription: String? {
            switch self {
            case .notInitialized: "The library hasn’t been set up yet."
            case .newerVersion: "This library was made by a newer version of Comfy Output Org. Update the app, then open it again."
            }
        }
    }

    init(path: String, key: String? = nil) throws {
        connection = try SQLiteConnection(path: path, key: key)
        let version = try connection.query("PRAGMA user_version") { $0.int(0) }.first ?? 0
        let hasTables = try connection.query(
            "SELECT count(*) FROM sqlite_master WHERE type = 'table' AND name IN ('images', 'reviews', 'settings')"
        ) { $0.int(0) }.first == 3
        guard hasTables else { throw OpenFailure.notInitialized }
        guard version <= Self.supportedVersion else { throw OpenFailure.newerVersion }
    }

    /// Moves everything into the main file, before the library is closed or copied.
    func checkpoint() throws { try connection.execute("PRAGMA wal_checkpoint(TRUNCATE)") }

    // MARK: Reading

    func snapshot() throws -> LibrarySnapshot {
        LibrarySnapshot(
            items: try items(),
            roots: try connection.query("SELECT id, path, last_indexed_at FROM roots ORDER BY path") {
                LibraryRoot(id: $0.int(0), path: $0.text(1) ?? "", lastIndexedAt: $0.optDouble(2))
            },
            sourceDirs: try connection.query("SELECT path FROM source_dirs ORDER BY path") { $0.text(0) ?? "" },
            settings: try settings(),
            latestBatch: try latestBatch(),
            notCompared: notCompared())
    }

    /// An older library has no such tables until the engine runs.
    private func notCompared() -> [Int64]? {
        guard let count = (try? connection.query("SELECT count(*) FROM image_looks") { $0.int(0) })?.first, count > 0 else { return nil }
        return try? connection.query("""
            SELECT i.id FROM images i LEFT JOIN image_looks l ON l.image_id = i.id AND l.mtime = i.mtime
            WHERE i.status IN ('present', 'cloud_only') AND l.image_id IS NULL ORDER BY i.id
            """) { $0.int(0) }
    }

    func items() throws -> [ImageItem] {
        try loadItems(filter: "", byImage: "")
    }

    func items(ids: [Int64]) throws -> [ImageItem] {
        guard !ids.isEmpty else { return [] }
        // Integers only, so building the list into the SQL is safe.
        let list = ids.map(String.init).joined(separator: ",")
        return try loadItems(filter: "AND i.id IN (\(list))", byImage: "AND image_id IN (\(list))")
    }

    /// The comparison sheets of these images. None in a library from before there were any.
    func sheets(of ids: [Int64]) -> [Int64] {
        let list = ids.map(String.init).joined(separator: ",")
        return (try? connection.query("SELECT image_id FROM image_sheets WHERE shows IN (\(list)) ORDER BY image_id") { $0.int(0) }) ?? []
    }

    /// Every graded image the person decided on, also those in the Trash. Grades that still miss a check are left out, and
    /// so are comparison sheets, which only repeat the grade of their picture.
    func choices() throws -> [Choice] {
        var skipped: Set<Int64> = [], sets: [Int64: Int64] = [:], flaws: [Int64: Set<Choice.Flaw>] = [:]
        for table in ["postponed", "image_sheets"] { _ = try? connection.query("SELECT image_id FROM \(table)") { skipped.insert($0.int(0)) } }
        _ = try? connection.query("SELECT image_id, set_id FROM image_versions") { sets[$0.int(0)] = $0.int(1) }
        _ = try connection.query("""
            SELECT DISTINCT s.image_id, s.category, s.detector FROM issues s JOIN reviews r ON r.image_id = s.image_id
            WHERE r.decision IN ('keep', 'reject') AND s.severity >= 3 AND s.confidence >= 0.25
            """) { row in
            let detector = row.text(2) ?? ""
            flaws[row.int(0), default: []].insert(Choice.Flaw(kind: Issue.kindLabel(row.text(1) ?? "other", detector: detector), detector: detector))
        }
        return try connection.query("""
            SELECT i.id, r.decision, a.grade, a.verdict, a.analyzed_at, i.status, i.seed, i.positive_prompt
            FROM reviews r JOIN images i ON i.id = r.image_id JOIN analyses a ON a.image_id = r.image_id
            WHERE r.decision IN ('keep', 'reject') AND a.grade IS NOT NULL AND a.error IS NULL ORDER BY i.id
            """) { row -> Choice? in
            let id = row.int(0), status = row.text(5)
            guard !skipped.contains(id), let verdict = row.text(3).flatMap(Verdict.init) else { return nil }
            return Choice(id: id, isKept: row.text(1) == "keep", grade: row.double(2), verdict: verdict, analyzedAt: row.double(4),
                          isHere: status == "present" || status == "cloud_only", versionSet: sets[id],
                          origin: row.optInt(6).flatMap { seed in row.text(7).map { "\(seed) \($0)" } }, flaws: flaws[id] ?? [])
        }.compactMap { $0 }
    }

    private func loadItems(filter: String, byImage: String) throws -> [ImageItem] {
        var loras: [Int64: [String]] = [:]
        _ = try connection.query(
            "SELECT image_id, name FROM image_models WHERE kind = 'lora' \(byImage) ORDER BY image_id, name"
        ) { row in
            if let name = row.text(1) { loras[row.int(0), default: []].append(name) }
        }
        var sets: [Int64: Int64] = [:]
        _ = try? connection.query("SELECT image_id, set_id FROM image_versions WHERE 1 \(byImage)") { sets[$0.int(0)] = $0.int(1) }
        var shown: [Int64: Int64] = [:]
        _ = try? connection.query("SELECT image_id, shows FROM image_sheets WHERE 1 \(byImage)") { shown[$0.int(0)] = $0.int(1) }
        var kinds: [Int64: Set<String>] = [:]
        _ = try connection.query("SELECT DISTINCT image_id, category FROM issues WHERE 1 \(byImage)") { row in
            if let kind = row.text(1) { kinds[row.int(0), default: []].insert(kind) }
        }
        var postponed: Set<Int64> = []
        _ = try? connection.query("SELECT image_id FROM postponed WHERE 1 \(byImage)") { postponed.insert($0.int(0)) }
        return try connection.query("""
            SELECT i.id, i.root_id, i.path, i.filename, i.folder, i.size_bytes, i.width, i.height, i.mtime,
                   i.created_at, i.status, i.is_composite, i.positive_prompt, i.model_name, i.model_family,
                   i.has_likeness_transfer, i.workflow_sig, i.prompt_group, i.prompt_label, i.source_key,
                   i.source_label, i.subject,
                   a.image_id, a.error, a.grade, a.letter, a.verdict, a.likeness_score, a.likeness_verdict,
                   (SELECT count(*) FROM issues s WHERE s.image_id = i.id),
                   r.decision, r.rating, r.subject_override, r.notes, a.analyzed_at, a.duration_s
            FROM images i
            LEFT JOIN analyses a ON a.image_id = i.id
            LEFT JOIN reviews r ON r.image_id = i.id
            WHERE i.status != 'trashed' \(filter)
            """) { row in
            var item = ImageItem(id: row.int(0))
            item.rootID = row.int(1)
            item.path = row.text(2) ?? ""
            item.filename = row.text(3) ?? ""
            item.folder = row.text(4) ?? ""
            item.sizeBytes = row.optInt(5)
            item.width = row.optInt(6).map(Int.init)
            item.height = row.optInt(7).map(Int.init)
            item.modifiedAt = row.double(8)
            item.createdAt = row.double(9)
            item.status = row.text(10).flatMap(FileStatus.init) ?? .present
            item.isComposite = row.bool(11)
            item.prompt = row.text(12)
            item.model = row.text(13)
            item.family = row.text(14)
            item.hasLikenessTransfer = row.bool(15)
            item.workflowSignature = row.text(16)
            item.promptGroup = row.optInt(17)
            item.promptLabel = row.text(18)
            item.sourceKey = row.text(19)
            item.sourceLabel = row.text(20)
            item.subject = row.text(21)
            item.loras = loras[item.id] ?? []
            item.hasAnalysis = !row.isNull(22)
            item.analysisFailed = !row.isNull(23)
            item.grade = row.optDouble(24)
            item.letter = row.text(25)
            item.verdict = row.text(26).flatMap(Verdict.init)
            item.likenessScore = row.optDouble(27)
            item.likeness = row.text(28).flatMap(LikenessVerdict.init)
            item.issueCount = Int(row.int(29))
            item.issueKinds = kinds[item.id] ?? []
            item.review = Review(decision: row.text(30).flatMap(Decision.init) ?? .none, rating: Int(row.int(31)),
                                 subjectOverride: row.text(32), notes: row.text(33))
            item.analyzedAt = row.optDouble(34)
            item.analysisSeconds = row.optDouble(35)
            item.versionSet = sets[item.id]
            item.shows = shown[item.id]
            item.isProvisional = item.isGraded && postponed.contains(item.id)
            item.finalize()
            return item
        }
    }

    func detail(id: Int64) throws -> ImageDetail? {
        let base = try connection.query("""
            SELECT i.negative_prompt, i.seed, i.steps, i.cfg, i.sampler, i.scheduler, i.likeness_method,
                   a.summary, a.model, a.analyzed_at, a.error, a.likeness_cosine, a.likeness_reason, a.likeness_source_id, a.raw_json
            FROM images i LEFT JOIN analyses a ON a.image_id = i.id WHERE i.id = ?
            """, [.int(id)]) { row in
            var d = ImageDetail(id: id)
            d.negativePrompt = row.text(0)
            d.seed = row.optInt(1)
            d.steps = row.optInt(2)
            d.cfg = row.optDouble(3)
            d.sampler = row.text(4)
            d.scheduler = row.text(5)
            d.likenessMethod = row.text(6)
            d.summary = row.text(7)
            d.analysisModel = row.text(8)
            d.analyzedAt = row.optDouble(9)
            d.analysisError = row.text(10)
            d.likenessCosine = row.optDouble(11)
            d.likenessReason = row.text(12)
            d.likenessSourceID = row.optInt(13)
            d.closeUps = CloseUpPlace.read(row.text(14))
            return d
        }
        guard var detail = base.first else { return nil }
        detail.models = try connection.query(
            "SELECT rowid, kind, name, strength FROM image_models WHERE image_id = ? ORDER BY rowid", [.int(id)]
        ) { NamedModel(id: Int($0.int(0)), kind: $0.text(1) ?? "other", name: $0.text(2) ?? "", strength: $0.optDouble(3)) }
        detail.sources = try connection.query(
            "SELECT id, role, filename, resolved_path, match_status FROM image_sources WHERE image_id = ? ORDER BY id", [.int(id)]
        ) {
            ImageSource(id: $0.int(0), role: $0.text(1).flatMap(ImageSource.Role.init) ?? .unknown,
                        filename: $0.text(2) ?? "", resolvedPath: $0.text(3),
                        match: $0.text(4).flatMap(ImageSource.Match.init) ?? .missing)
        }
        // Where each photo really is, when the path above is a saved copy. An older library has no such table yet.
        for index in detail.sources.indices {
            detail.sources[index].originalPath = try? connection.query("""
                SELECT f.path FROM image_sources s JOIN source_files f ON f.sha256 = s.sha256 WHERE s.id = ?1
                UNION ALL
                SELECT i.path FROM image_sources s JOIN images i ON i.sha256 = s.sha256 WHERE s.id = ?1 AND i.status IN ('present', 'cloud_only')
                """, [.int(detail.sources[index].id)]) { $0.text(0) ?? "" }.first { FileManager.default.fileExists(atPath: $0) }
        }
        detail.issues = try connection.query("""
            SELECT id, category, severity, confidence, description, detector, x, y, w, h
            FROM issues WHERE image_id = ? ORDER BY severity DESC, confidence DESC, id
            """, [.int(id)]) { row in
            var box: NormalizedBox?
            if let x = row.optDouble(6), let y = row.optDouble(7), let w = row.optDouble(8), let h = row.optDouble(9) {
                box = NormalizedBox(x: x, y: y, width: w, height: h)
            }
            return Issue(id: row.int(0), category: row.text(1) ?? "other", severity: Int(row.int(2)),
                         confidence: row.double(3), text: row.text(4) ?? "", detector: row.text(5) ?? "", box: box)
        }
        return detail
    }

    func settings() throws -> [String: String] {
        let pairs = try connection.query("SELECT key, value FROM settings") { ($0.text(0) ?? "", $0.text(1) ?? "") }
        return Dictionary(pairs, uniquingKeysWith: { $1 })
    }

    /// Counts images only. Sidecar files that moved along have no image id.
    func latestBatch() throws -> FileBatch? {
        try connection.query("""
            SELECT b.id, b.kind, b.created_at,
                   (SELECT count(*) FROM file_ops o WHERE o.batch_id = b.id AND o.state = 'done' AND o.image_id IS NOT NULL) AS moved
            FROM file_batches b WHERE b.undone_at IS NULL AND moved > 0 ORDER BY b.id DESC LIMIT 1
            """) {
            FileBatch(id: $0.int(0), isTrash: $0.text(1) == "trash", createdAt: $0.double(2), count: Int($0.int(3)))
        }.first
    }

    // MARK: Writing

    func write(_ reviews: [Int64: Review], at time: Double = Date().timeIntervalSince1970) throws {
        try connection.transaction {
            for (id, review) in reviews.sorted(by: { $0.key < $1.key }) {
                if review.isEmpty {
                    try connection.run("DELETE FROM reviews WHERE image_id = ?", [.int(id)])
                } else {
                    try connection.run("""
                        INSERT INTO reviews (image_id, decision, rating, subject_override, notes, reviewed_at)
                        VALUES (?, ?, ?, ?, ?, ?)
                        ON CONFLICT(image_id) DO UPDATE SET decision = excluded.decision, rating = excluded.rating,
                          subject_override = excluded.subject_override, notes = excluded.notes,
                          reviewed_at = excluded.reviewed_at
                        """, [.int(id), .text(review.decision.rawValue), .int(Int64(review.rating)),
                              SQLValue(review.subjectOverride), SQLValue(review.notes), .double(time)])
                }
            }
        }
    }

    func writeSetting(_ key: String, _ value: String) throws {
        try connection.run(
            "INSERT INTO settings (key, value) VALUES (?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value",
            [.text(key), .text(value)])
    }
}
