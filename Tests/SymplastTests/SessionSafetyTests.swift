import XCTest
@testable import Symplast

/// Sessions and saved definitions must survive failed edits, restarts and
/// sessions made outside the app. Expected Mutagen output matches 0.18.1.
extension ErrorHandlingTests {
    // MARK: - Editing

    @MainActor
    func testRejectedEditKeepsTheSessionAndItsDefinition() async throws {
        for newName in ["project", "renamed"] {
            let live = try sessionJSON(id: "original", name: "project", connected: true)
            let fixture = try makeExecutable("""
            case "$2" in
              list) echo '[\(live)]' ;;
              create) echo 'Error: rejected' >&2; exit 1 ;;
            esac
            """)
            defer { try? FileManager.default.removeItem(at: fixture.directory) }
            let (store, defaults, suite) = try makeStore(script: fixture.script)
            defer { defaults.removePersistentDomain(forName: suite) }
            await store.refresh()
            store.beginEdit(try XCTUnwrap(store.sessions.first))
            store.draft.name = newName
            let succeeded = await store.saveDraft()
            XCTAssertFalse(succeeded)
            XCTAssertEqual(store.saved.map(\.name), ["project"])
            XCTAssertEqual(try savedNames(in: defaults), ["project"])
            XCTAssertTrue(store.lastError?.contains("rejected") == true)
            XCTAssertTrue(store.busySessionIDs.isEmpty)
            let commands = try commands(in: fixture.directory)
            XCTAssertFalse(commands.contains { $0.hasPrefix("sync terminate") }, "\(commands)")
            XCTAssertEqual(commands.filter { $0.hasPrefix("sync pause") || $0.hasPrefix("sync resume") },
                           ["sync pause original", "sync resume original"])
        }
    }

    @MainActor
    func testRenamingReplacesTheSessionOnlyAfterTheNewOneExists() async throws {
        let old = try sessionJSON(id: "old-id", name: "project", connected: true)
        let new = try sessionJSON(id: "new-id", name: "renamed", connected: true)
        let fixture = try makeExecutable("""
        case "$2" in
          list)
            if [ -f "$directory/terminated" ]; then echo '[\(new)]'
            elif [ -f "$directory/created" ]; then echo '[\(old),\(new)]'
            else echo '[\(old)]'; fi ;;
          create) touch "$directory/created" ;;
          terminate) touch "$directory/terminated" ;;
        esac
        """)
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let (store, defaults, suite) = try makeStore(script: fixture.script)
        defer { defaults.removePersistentDomain(forName: suite) }
        await store.refresh()
        store.beginEdit(try XCTUnwrap(store.sessions.first))
        store.draft.name = "renamed"
        let succeeded = await store.saveDraft()
        XCTAssertTrue(succeeded)
        XCTAssertEqual(store.sessions.map(\.id), ["new-id"])
        XCTAssertEqual(try savedNames(in: defaults), ["renamed"])
        let verbs = try commands(in: fixture.directory).map { $0.split(separator: " ")[1] }.filter { $0 != "list" }
        XCTAssertEqual(verbs, ["pause", "create", "terminate"])
    }

    @MainActor
    func testSavingUnderAnotherSessionsNameIsRefused() async throws {
        let live = try sessionJSON(id: "taken-id", name: "taken", connected: true)
        let fixture = try makeExecutable("[ \"$2\" = list ] && echo '[\(live)]'")
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let (store, defaults, suite) = try makeStore(script: fixture.script)
        defer { defaults.removePersistentDomain(forName: suite) }
        await store.refresh()
        let before = store.saved
        store.beginNewSession()
        store.draft.name = "taken"
        store.draft.localPath = "/elsewhere"
        store.draft.sshHost = "host"
        store.draft.sshPath = "/other"
        let succeeded = await store.saveDraft()
        XCTAssertFalse(succeeded)
        XCTAssertEqual(store.saved, before)
        XCTAssertFalse(try commands(in: fixture.directory).contains { $0.hasPrefix("sync create") })
    }

    // MARK: - Sessions from outside the app

    @MainActor
    func testUnnamedSessionsAreListedAndAddressedByIdentifier() async throws {
        // Mutagen leaves "name" out entirely when a session has none.
        let unnamed = try editedJSON(sessionJSON(id: "sync_abc", connected: true)) { $0["name"] = nil }
        let named = try sessionJSON(id: "named", connected: true)
        let fixture = try makeExecutable("[ \"$2\" = list ] && echo '[\(unnamed),\(named)]'; exit 0")
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let (store, defaults, suite) = try makeStore(script: fixture.script)
        defer { defaults.removePersistentDomain(forName: suite) }
        await store.refresh()
        XCTAssertNil(store.lastError)
        XCTAssertEqual(store.sessions.count, 2)
        XCTAssertEqual(store.saved.map(\.name), ["named"])
        store.terminate(try XCTUnwrap(store.sessions.first { $0.id == "sync_abc" }))
        let deadline = Date().addingTimeInterval(3)
        while !store.busySessionIDs.isEmpty && Date() < deadline { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(try commands(in: fixture.directory).contains("sync terminate sync_abc"))
    }

    /// Mutagen allows several sessions with one name, so a name could hit the wrong one.
    @MainActor
    func testActionsAddressNamedSessionsByIdentifier() async throws {
        let running = try sessionJSON(id: "sync_one", name: "project", connected: true)
        let paused = try editedJSON(sessionJSON(id: "sync_two", name: "project", connected: true)) {
            $0["paused"] = true
        }
        let fixture = try makeExecutable("[ \"$2\" = list ] && echo '[\(running),\(paused)]'; exit 0")
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let (store, defaults, suite) = try makeStore(script: fixture.script)
        defer { defaults.removePersistentDomain(forName: suite) }
        await store.refresh()
        let one = try XCTUnwrap(store.sessions.first { $0.id == "sync_one" })
        let two = try XCTUnwrap(store.sessions.first { $0.id == "sync_two" })
        XCTAssertEqual([one.name, two.name], ["project", "project"])

        let actions = [{ store.togglePause(one) }, { store.togglePause(two) }, { store.flush(one) },
                       { store.reset(one) }, { store.terminate(one) }]
        for action in actions {
            action()
            let deadline = Date().addingTimeInterval(3)
            while !store.busySessionIDs.isEmpty && Date() < deadline { try await Task.sleep(nanoseconds: 10_000_000) }
        }
        XCTAssertEqual(try commands(in: fixture.directory).filter { !$0.hasPrefix("sync list") },
                       ["sync pause sync_one", "sync resume sync_two", "sync flush --skip-wait sync_one",
                        "sync reset sync_one", "sync terminate sync_one"])
    }

    @MainActor
    func testRememberedDefinitionMatchesTheLiveSession() async throws {
        let live = try editedJSON(sessionJSON(id: "id", name: "project", connected: true)) {
            $0["mode"] = "one-way-replica"
            $0["ignore"] = ["paths": ["dist/"], "vcs": true]
            var beta = $0["beta"] as! [String: Any]
            beta["port"] = 2222
            $0["beta"] = beta
        }
        let fixture = try makeExecutable("[ \"$2\" = list ] && echo '[\(live)]'")
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        // What earlier versions remembered for this session.
        let lossy = SavedSession(name: "project", alpha: "/local", beta: "admin@host:/remote", ignoreVCS: false)
        for saved in [[], [lossy]] {
            let (store, defaults, suite) = try makeStore(script: fixture.script, saved: saved)
            defer { defaults.removePersistentDomain(forName: suite) }
            await store.refresh()
            let definition = try XCTUnwrap(store.saved.first)
            XCTAssertEqual(store.saved.count, 1)
            XCTAssertEqual(definition.mode, "one-way-replica")
            XCTAssertEqual(definition.beta, "admin@host:2222:/remote")
            XCTAssertEqual(definition.ignorePaths, ["dist/"])
            XCTAssertTrue(definition.ignoreVCS)
        }
    }

    func testConflictsAreCountedWhileMutagenReportsWatching() throws {
        let json = try editedJSON(sessionJSON(id: "id", connected: true)) {
            $0["conflicts"] = [["root": "a"], ["root": "b"]]
            $0["excludedConflicts"] = 3
        }
        let session = try JSONDecoder().decode(MutagenSession.self, from: Data(json.utf8))
        XCTAssertEqual(session.state, .watching)
        XCTAssertEqual(session.conflictCount, 5)
    }

    // MARK: - Stored data

    @MainActor
    func testUnreadableStoredDataIsKeptBeforeItIsOverwritten() async throws {
        let live = try sessionJSON(id: "id", connected: true)
        let fixture = try makeExecutable("[ \"$2\" = list ] && echo '[\(live)]'")
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let (_, defaults, suite) = try makeStore(script: fixture.script)
        defer { defaults.removePersistentDomain(forName: suite) }
        let unreadable = Data("[{\"name\":\"from-a-newer-version\"}]".utf8)
        defaults.set(unreadable, forKey: "symplast.savedSessions")
        let store = AppStore(defaults: defaults)
        await store.refresh()
        XCTAssertEqual(try savedNames(in: defaults), ["id"], "the original value has been replaced")
        XCTAssertEqual(defaults.data(forKey: "symplast.savedSessions.unreadable"), unreadable)
    }

    // MARK: - Commands

    func testCreateUsesMutagensPortSyntaxAndRefusesOptionLikeEndpoints() async throws {
        let fixture = try makeExecutable("")
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let client = MutagenClient(executableURL: fixture.script)
        try await client.create(SavedSession(name: "a", alpha: "/local", beta: "ssh://me@host:2222/srv"))
        XCTAssertTrue(try commands(in: fixture.directory)[0].hasPrefix("sync create /local me@host:2222:/srv "))
        do {
            try await client.create(SavedSession(name: "b", alpha: "/local", beta: "-oProxyCommand=x:/srv"))
            XCTFail("ssh would run this as an option")
        } catch {}
        XCTAssertEqual(try commands(in: fixture.directory).count, 1)
    }

    @MainActor
    func testFailedDaemonStartIsShownWhileTheDaemonIsDown() async throws {
        // `mutagen daemon start` exits 0 even when the daemon dies right away.
        let fixture = try makeExecutable("[ \"$1\" = daemon ] || { echo 'unable to connect to daemon' >&2; exit 1; }")
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let (store, defaults, suite) = try makeStore(script: fixture.script)
        defer { defaults.removePersistentDomain(forName: suite) }
        await store.refresh()
        XCTAssertFalse(store.daemonAvailable)
        XCTAssertNil(store.listError, "the daemon banner already covers this")
        store.startDaemon()
        let deadline = Date().addingTimeInterval(3)
        while store.listError == nil && Date() < deadline { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(store.listError.map(ErrorSummary.short), "The Mutagen daemon could not be started.")
    }

    func testProbeSurvivesNoisyHangingAndBackgroundingStartupFiles() throws {
        let start = Date()
        XCTAssertEqual(MutagenClient.probe("/bin/sh", ["-c", "head -c 300000 /dev/zero | tr '\\0' x; echo; echo end"])?
            .hasSuffix("\nend\n"), true, "more output than a pipe holds")
        XCTAssertNil(MutagenClient.probe("/bin/sh", ["-c", "trap '' TERM; while :; do :; done"], timeout: 0.3))
        XCTAssertEqual(MutagenClient.probe("/bin/sh", ["-c", "sleep 8 & echo done"]), "done\n",
                       "a background process keeps the pipe open")
        XCTAssertLessThan(Date().timeIntervalSince(start), 5)
    }

    // MARK: - Helpers

    private func commands(in directory: URL) throws -> [String] {
        let file = directory.appendingPathComponent("commands")
        guard FileManager.default.fileExists(atPath: file.path) else { return [] }
        return try String(contentsOf: file).split(separator: "\n").map(String.init)
    }

    private func savedNames(in defaults: UserDefaults) throws -> [String] {
        let data = try XCTUnwrap(defaults.data(forKey: "symplast.savedSessions"))
        return try JSONDecoder().decode([SavedSession].self, from: data).map(\.name)
    }

    private func editedJSON(_ json: String, _ edit: (inout [String: Any]) -> Void) throws -> String {
        var value = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        edit(&value)
        return String(decoding: try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]), as: UTF8.self)
    }
}
