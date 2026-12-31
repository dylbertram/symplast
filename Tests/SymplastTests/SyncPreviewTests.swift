import XCTest
@testable import Symplast

final class SyncPreviewTests: XCTestCase {
    private func file(_ path: String, size: Int64 = 10, modified: Int64 = 1_000) -> PreviewFile {
        PreviewFile(path: path, size: size, modified: modified)
    }

    // MARK: - Classification

    func testOneWayLocalToRemoteSafeLeavesTargetOnlyFilesAlone() {
        let entries = SyncPreview.classify(
            local: [file("new.txt"), file("same.txt"), file("newer.txt", size: 20, modified: 2_000),
                    file("older.txt", size: 20, modified: 500)],
            remote: [file("target-only.txt"), file("same.txt"),
                     file("newer.txt", modified: 1_000), file("older.txt", modified: 1_000)],
            oneWaySource: .local, winner: nil)

        XCTAssertEqual(outcome(of: "new.txt", in: entries), .created(.target))
        XCTAssertEqual(outcome(of: "target-only.txt", in: entries), .kept(.target))
        XCTAssertEqual(outcome(of: "same.txt", in: entries), .unchanged)
        XCTAssertEqual(outcome(of: "newer.txt", in: entries), .conflict,
                       "safe mode never overwrites on a first sync, however new the source is")
        XCTAssertEqual(outcome(of: "older.txt", in: entries), .conflict)
    }

    func testOneWayReplicaDeletesAndOverwritesTheTarget() {
        let entries = SyncPreview.classify(
            local: [file("newer.txt", size: 20, modified: 2_000), file("older.txt", size: 20, modified: 500)],
            remote: [file("target-only.txt"), file("newer.txt", modified: 1_000),
                     file("older.txt", modified: 1_000)],
            oneWaySource: .local, winner: .local)

        XCTAssertEqual(outcome(of: "target-only.txt", in: entries), .deleted(.target))
        XCTAssertEqual(outcome(of: "newer.txt", in: entries), .overwritten(.target))
        XCTAssertEqual(outcome(of: "older.txt", in: entries), .overwritten(.target),
                       "replica overwrites even when the target is newer")
    }

    func testOneWayRemoteToLocalTouchesTheLocalFolder() {
        let entries = SyncPreview.classify(
            local: [file("local-only.txt"), file("stale.txt", size: 20, modified: 500)],
            remote: [file("remote-only.txt"), file("stale.txt", modified: 2_000)],
            oneWaySource: .target, winner: nil)

        XCTAssertEqual(outcome(of: "local-only.txt", in: entries), .kept(.local))
        XCTAssertEqual(outcome(of: "remote-only.txt", in: entries), .created(.local))
        XCTAssertEqual(outcome(of: "stale.txt", in: entries), .conflict)

        let replica = SyncPreview.classify(
            local: [file("local-only.txt")], remote: [],
            oneWaySource: .target, winner: .target)
        XCTAssertEqual(outcome(of: "local-only.txt", in: replica), .deleted(.local))
    }

    /// Checked against Mutagen 0.18.1: with no shared history, modification
    /// times never pick a winner.
    func testTwoWayFollowsTheModeInsteadOfModificationTimes() {
        for (winner, expected) in [(nil, PreviewOutcome.conflict), (.local, .overwritten(.target)),
                                   (.target, .overwritten(.local))] as [(PreviewSide?, PreviewOutcome)] {
            let entries = SyncPreview.classify(
                local: [file("local-only.txt"), file("local-newer.txt", size: 20, modified: 2_000),
                        file("remote-newer.txt", size: 20, modified: 1_000), file("tied.txt", size: 10)],
                remote: [file("remote-only.txt"), file("local-newer.txt", modified: 1_000),
                         file("remote-newer.txt", modified: 2_000), file("tied.txt", size: 20)],
                oneWaySource: nil, winner: winner)

            XCTAssertEqual(outcome(of: "local-only.txt", in: entries), .created(.target))
            XCTAssertEqual(outcome(of: "remote-only.txt", in: entries), .created(.local))
            for path in ["local-newer.txt", "remote-newer.txt", "tied.txt"] {
                XCTAssertEqual(outcome(of: path, in: entries), expected, path)
            }
        }
    }

    /// Dates change on copy or checkout, so equal sizes with different dates
    /// must not be reported as an overwrite or conflict in any mode.
    func testIdenticalFilesWithDifferentDatesAreOnlyPossiblyDifferent() async throws {
        let source = try makeDirectory { root in
            try write("copied.txt", in: root, contents: "same", modified: Date(timeIntervalSince1970: 1_000_000))
        }
        let target = try makeDirectory { root in
            try write("copied.txt", in: root, contents: "same", modified: Date(timeIntervalSince1970: 2_000_000))
        }
        defer {
            try? FileManager.default.removeItem(at: source)
            try? FileManager.default.removeItem(at: target)
        }

        for mode in NewSessionDraft.ModeChoice.allCases {
            for safe in [true, false] {
                var draft = NewSessionDraft()
                draft.localPath = source.path
                draft.targetKind = .local
                draft.localTargetPath = target.path
                draft.modeChoice = mode
                draft.oneWaySafe = safe

                let report = await SyncPreviewService.report(for: draft)
                XCTAssertNil(report.notice)
                XCTAssertEqual(report.entries.map(\.outcome), [.possiblyDifferent], "\(mode), safe: \(safe)")
                XCTAssertEqual(report.changedCount, 0)
                XCTAssertEqual(report.possiblyDifferentCount, 1)
            }
        }
    }

    // MARK: - Ignore patterns

    func testIgnoreMatcherCoversNamesFoldersAndWildcards() {
        let matcher = IgnoreMatcher(patterns: ["node_modules/", "*.o", "build/out/", "/config/*.json"])

        XCTAssertTrue(matcher.ignores("node_modules/left-pad/index.js"))
        XCTAssertTrue(matcher.ignores("packages/app/node_modules/x.js"))
        XCTAssertFalse(matcher.ignores("src/node_modulesx.txt"))
        XCTAssertFalse(matcher.ignores("node_modules"),
                       "a file named like an ignored folder is not covered by the folder rule")

        XCTAssertTrue(matcher.ignores("src/main.o"))
        XCTAssertFalse(matcher.ignores("src/main.c"))

        XCTAssertTrue(matcher.ignores("build/out/report.xml"))
        XCTAssertFalse(matcher.ignores("build/report.xml"))

        XCTAssertTrue(matcher.ignores("config/app.json"))
        XCTAssertFalse(matcher.ignores("other/config/app.json"),
                       "a leading slash anchors the pattern to the root")
    }

    func testIgnoreMatcherPrunesIgnoredDirectories() {
        let matcher = IgnoreMatcher(patterns: ["node_modules/", "build/out/"])
        XCTAssertTrue(matcher.ignoresDirectory("node_modules"))
        XCTAssertTrue(matcher.ignoresDirectory("packages/app/node_modules"))
        XCTAssertTrue(matcher.ignoresDirectory("build/out"))
        XCTAssertFalse(matcher.ignoresDirectory("build"))
        XCTAssertFalse(matcher.ignoresDirectory("src"))
    }

    // MARK: - Remote inventory parsing

    func testRemoteInventoryParsesGNUAndBSDStatOutput() {
        let files = RemoteInventory.parse("""
        docs/readme.md\t120\t1697040000.123456789
        ./src/main.c\t5\t1697040001
        broken-line-without-tabs
        """)
        XCTAssertEqual(files, [
            PreviewFile(path: "docs/readme.md", size: 120, modified: 1_697_040_000),
            PreviewFile(path: "src/main.c", size: 5, modified: 1_697_040_001)
        ])
    }

    // MARK: - Local scan and full report

    func testLocalInventoryScansSizesAndSkipsIgnoredTrees() throws {
        let root = try makeDirectory { root in
            try write("readme.md", in: root, contents: "hello")
            try write("src/main.c", in: root, contents: "int main(){}")
            try write("node_modules/huge/index.js", in: root, contents: "ignored")
        }
        defer { try? FileManager.default.removeItem(at: root) }

        let (files, truncated) = SyncPreviewService.localInventory(
            at: root.path, ignores: IgnoreMatcher(patterns: ["node_modules/"]))
        XCTAssertFalse(truncated)
        XCTAssertEqual(files.map(\.path).sorted(), ["readme.md", "src/main.c"])
        XCTAssertEqual(files.first { $0.path == "readme.md" }?.size, 5)
    }

    func testReportClassifiesTwoLocalFoldersWithTheDraftMode() async throws {
        let source = try makeDirectory { root in
            try write("kept.txt", in: root, contents: "same", modified: Date(timeIntervalSince1970: 1_000_000))
            try write("changed.txt", in: root, contents: "newer", modified: Date(timeIntervalSince1970: 2_000_000))
            try write("new.txt", in: root, contents: "fresh", modified: Date(timeIntervalSince1970: 2_000_000))
        }
        let target = try makeDirectory { root in
            try write("kept.txt", in: root, contents: "same", modified: Date(timeIntervalSince1970: 1_000_000))
            try write("changed.txt", in: root, contents: "old", modified: Date(timeIntervalSince1970: 1_000_000))
            try write("target-only.txt", in: root, contents: "gone", modified: Date(timeIntervalSince1970: 1_000_000))
        }
        defer {
            try? FileManager.default.removeItem(at: source)
            try? FileManager.default.removeItem(at: target)
        }

        var draft = NewSessionDraft()
        draft.name = "preview-test"
        draft.localPath = source.path
        draft.targetKind = .local
        draft.localTargetPath = target.path
        draft.modeChoice = .oneWayLocalToRemote
        draft.oneWaySafe = false

        let report = await SyncPreviewService.report(for: draft)
        XCTAssertNil(report.notice)
        XCTAssertEqual(report.unchangedCount, 1)
        XCTAssertEqual(Set(report.entries.map(\.outcome)),
                       [.created(.target), .overwritten(.target), .deleted(.target)],
                       "replica mode: new file created, changed file overwritten, target-only file deleted")
        XCTAssertEqual(outcome(of: "changed.txt", in: report.entries), .overwritten(.target))
        XCTAssertEqual(outcome(of: "target-only.txt", in: report.entries), .deleted(.target))
    }

    /// Each mode picks its own winner, which decides what the first sync overwrites.
    func testReportFollowsEverySyncModeForLocalFolders() async throws {
        let source = try makeDirectory { root in
            try write("changed.txt", in: root, contents: "local version")
            try write("local-only.txt", in: root, contents: "a")
        }
        let target = try makeDirectory { root in
            try write("changed.txt", in: root, contents: "target")
            try write("target-only.txt", in: root, contents: "b")
        }
        defer {
            try? FileManager.default.removeItem(at: source)
            try? FileManager.default.removeItem(at: target)
        }

        // Mode, one-way safe, then the outcome of each of the three files.
        let cases: [(NewSessionDraft.ModeChoice, Bool, PreviewOutcome, PreviewOutcome, PreviewOutcome)] = [
            (.twoWaySafe, true, .conflict, .created(.target), .created(.local)),
            (.twoWayLocalWins, true, .overwritten(.target), .created(.target), .created(.local)),
            (.twoWayRemoteWins, true, .overwritten(.local), .created(.target), .created(.local)),
            (.oneWayLocalToRemote, true, .conflict, .created(.target), .kept(.target)),
            (.oneWayLocalToRemote, false, .overwritten(.target), .created(.target), .deleted(.target)),
            (.oneWayRemoteToLocal, true, .conflict, .kept(.local), .created(.local)),
            (.oneWayRemoteToLocal, false, .overwritten(.local), .deleted(.local), .created(.local))
        ]
        for (mode, safe, changed, localOnly, targetOnly) in cases {
            var draft = NewSessionDraft()
            draft.localPath = source.path
            draft.targetKind = .local
            draft.localTargetPath = target.path
            draft.modeChoice = mode
            draft.oneWaySafe = safe

            let report = await SyncPreviewService.report(for: draft)
            let label = "\(mode), safe: \(safe)"
            XCTAssertNil(report.notice, label)
            XCTAssertEqual(outcome(of: "changed.txt", in: report.entries), changed, label)
            XCTAssertEqual(outcome(of: "local-only.txt", in: report.entries), localOnly, label)
            XCTAssertEqual(outcome(of: "target-only.txt", in: report.entries), targetOnly, label)
        }
    }

    func testReportExplainsWhenTheTargetCannotBeCompared() async {
        var draft = NewSessionDraft()
        draft.localPath = NSHomeDirectory()
        draft.targetKind = .custom
        draft.customTarget = "docker://container/srv/app"

        let report = await SyncPreviewService.report(for: draft)
        XCTAssertNotNil(report.notice)
        XCTAssertTrue(report.notice?.contains("Preview isn’t available") == true, report.notice ?? "")
        XCTAssertTrue(report.entries.isEmpty)
    }

    /// Ignore patterns apply to both sides of a sync, but the SSH inventory
    /// lists everything — an ignored `.git/` on the remote must not show up as
    /// "added locally".
    func testIgnoredPathsAreExcludedFromBothSidesOfThePreview() async throws {
        let source = try makeDirectory { root in
            try write("readme.md", in: root, contents: "same",
                      modified: Date(timeIntervalSince1970: 1_000_000))
        }
        defer { try? FileManager.default.removeItem(at: source) }

        let fixture = try makeFakeSSH { """
        printf '%s\\t%s\\t%s\\n' 'readme.md' '4' '1000000'
        printf '%s\\t%s\\t%s\\n' '.git/config' '395' '1000000'
        """ }
        defer { try? FileManager.default.removeItem(at: fixture.directory) }

        var draft = NewSessionDraft()
        draft.name = "preview-test"
        draft.localPath = source.path
        draft.targetKind = .remote
        draft.sshHost = "host.example"
        draft.sshPath = "/srv/app"

        let report = await SyncPreviewService.report(for: draft, sshExecutable: fixture.script)
        XCTAssertNil(report.notice)
        XCTAssertEqual(report.unchangedCount, 1, "readme.md is identical on both sides")
        XCTAssertTrue(report.entries.isEmpty,
                      "the ignored .git/config must not appear: \(report.entries)")
    }

    // MARK: - Fixtures

    private func makeFakeSSH(_ body: () -> String) throws -> (directory: URL, script: URL) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("opencode/symplast-preview-ssh-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let script = directory.appendingPathComponent("ssh")
        try "#!/bin/sh\n\(body())\n".write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        return (directory, script)
    }

    private func makeDirectory(_ populate: (URL) throws -> Void) throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("opencode/symplast-preview-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try populate(directory)
        return directory
    }

    private func write(_ relativePath: String, in root: URL, contents: String,
                       modified: Date? = nil) throws {
        let url = root.appendingPathComponent(relativePath)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try contents.write(to: url, atomically: true, encoding: .utf8)
        if let modified {
            try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)
        }
    }

    private func outcome(of path: String, in entries: [SyncPreview.Entry]) -> PreviewOutcome? {
        entries.first { $0.path == path }?.outcome
    }
}
