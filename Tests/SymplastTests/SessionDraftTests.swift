import XCTest
@testable import Symplast

final class SessionDraftTests: XCTestCase {
    func testBuildIgnoresIncludeNodeModules() {
        XCTAssertTrue(NewSessionDraft.buildIgnores.contains("node_modules/"))
    }

    func testBuildIgnoreCheckboxBlocksNodeModules() {
        var draft = NewSessionDraft()
        draft.ignoreBuildArtifacts = true
        XCTAssertTrue(draft.effectiveIgnores.contains("node_modules/"))
        draft.ignoreBuildArtifacts = false
        XCTAssertFalse(draft.effectiveIgnores.contains("node_modules/"))
    }

    func testBuildIgnoreStateRoundTripsThroughSavedSession() {
        var draft = NewSessionDraft()
        draft.name = "project-sync"
        draft.localPath = "/Users/test/project"
        draft.sshHost = "host.example"
        draft.sshPath = "/srv/project"
        draft.ignoreBuildArtifacts = true

        let definition = draft.toSavedSession()
        XCTAssertTrue(definition.ignorePaths.contains("node_modules/"))

        let restored = NewSessionDraft(from: definition)
        XCTAssertTrue(restored.ignoreBuildArtifacts)
        XCTAssertFalse(restored.ignoreText.contains("node_modules/"),
                       "node_modules/ belongs to the checkbox, not the free-form list")
    }

    func testDefinitionFromBeforeNodeModulesStillRestoresBuildCheckbox() {
        let definition = SavedSession(name: "project-sync",
                                      alpha: "/Users/test/project",
                                      beta: "host.example:/srv/project",
                                      mode: "two-way-safe",
                                      ignorePaths: ["target/"],
                                      ignoreVCS: false)
        let restored = NewSessionDraft(from: definition)
        XCTAssertTrue(restored.ignoreBuildArtifacts)
        XCTAssertTrue(restored.toSavedSession().ignorePaths.contains("node_modules/"))
    }

    // MARK: - Sync modes

    func testOneWayModesMapToMutagenModesViaSafeCheckbox() {
        typealias Mode = NewSessionDraft.ModeChoice
        XCTAssertEqual(Mode.oneWayLocalToRemote.mutagenMode(oneWaySafe: true), "one-way-safe")
        XCTAssertEqual(Mode.oneWayLocalToRemote.mutagenMode(oneWaySafe: false), "one-way-replica")
        XCTAssertEqual(Mode.oneWayRemoteToLocal.mutagenMode(oneWaySafe: true), "one-way-safe")
        XCTAssertEqual(Mode.oneWayRemoteToLocal.mutagenMode(oneWaySafe: false), "one-way-replica")
        XCTAssertEqual(Mode.twoWaySafe.mutagenMode(oneWaySafe: false), "two-way-safe")
    }

    func testOneWayDirectionIsExpressedByEndpointOrder() {
        var draft = remoteDraft()
        draft.modeChoice = .oneWayLocalToRemote
        var saved = draft.toSavedSession()
        XCTAssertEqual(saved.alpha, "/Users/test/project")
        XCTAssertEqual(saved.beta, "admin@host.example:/srv/project")
        XCTAssertEqual(saved.mode, "one-way-safe")

        draft.modeChoice = .oneWayRemoteToLocal
        draft.oneWaySafe = false
        saved = draft.toSavedSession()
        XCTAssertEqual(saved.alpha, "admin@host.example:/srv/project")
        XCTAssertEqual(saved.beta, "/Users/test/project")
        XCTAssertEqual(saved.mode, "one-way-replica")
    }

    func testOneWayDirectionAndSafeFlagRoundTripWhenEditing() {
        var draft = remoteDraft()
        draft.modeChoice = .oneWayRemoteToLocal
        draft.oneWaySafe = false

        let restored = NewSessionDraft(from: draft.toSavedSession())
        XCTAssertEqual(restored.modeChoice, .oneWayRemoteToLocal)
        XCTAssertFalse(restored.oneWaySafe)
        XCTAssertEqual(restored.localPath, "/Users/test/project")
        XCTAssertEqual(restored.sshHost, "host.example")

        draft.modeChoice = .oneWayLocalToRemote
        draft.oneWaySafe = true
        let safe = NewSessionDraft(from: draft.toSavedSession())
        XCTAssertEqual(safe.modeChoice, .oneWayLocalToRemote)
        XCTAssertTrue(safe.oneWaySafe)
    }

    func testOneWayDetailTextFollowsSafeCheckbox() {
        typealias Mode = NewSessionDraft.ModeChoice
        for mode in [Mode.oneWayLocalToRemote, Mode.oneWayRemoteToLocal] {
            let safe = mode.detail(oneWaySafe: true)
            let replica = mode.detail(oneWaySafe: false)
            XCTAssertNotEqual(safe, replica)
            XCTAssertTrue(safe.contains("left untouched"), safe)
            XCTAssertTrue(replica.contains("deleted"), replica)
        }
    }

    func testRemoteWinsMakesALocalTargetWinToo() {
        var draft = remoteDraft()
        draft.targetKind = .local
        draft.localTargetPath = "/Volumes/Backup/project"
        draft.modeChoice = .twoWayRemoteWins
        let saved = draft.toSavedSession()
        XCTAssertEqual(saved.alpha, "/Volumes/Backup/project", "Mutagen resolves conflicts in favour of alpha")
        XCTAssertEqual(saved.mode, "two-way-resolved")
    }

    func testLocalTargetsAreNotCalledRemote() {
        for mode in NewSessionDraft.ModeChoice.allCases {
            for safe in [true, false] {
                let text = mode.title(targetIsLocal: true) + mode.detail(oneWaySafe: safe, targetIsLocal: true)
                XCTAssertFalse(text.lowercased().contains("remote"), text)
            }
        }
    }

    // MARK: - SSH targets

    func testCustomPortUsesMutagensSyntaxAndRoundTrips() {
        // Mutagen has no ssh:// scheme; it would connect to a host named "ssh".
        var draft = remoteDraft()
        draft.sshPort = "2222"
        let saved = draft.toSavedSession()
        XCTAssertEqual(saved.beta, "admin@host.example:2222:/srv/project")
        for target in [saved.beta, "ssh://admin@host.example:2222/srv/project"] {
            let restored = NewSessionDraft(from: SavedSession(name: "a", alpha: "/local", beta: target))
            XCTAssertEqual(restored.targetKind, .remote)
            XCTAssertEqual(restored.sshHost, "host.example")
            XCTAssertEqual(restored.sshPort, "2222")
            XCTAssertEqual(restored.sshPath, "/srv/project")
        }
    }

    func testRemoteHomePathsStayRelativeToHome() {
        var draft = remoteDraft()
        draft.sshPath = "~/project"
        XCTAssertEqual(draft.resolvedTarget, "admin@host.example:~/project")
        // A session made outside the app may use Mutagen's home-relative form.
        let restored = NewSessionDraft(from: SavedSession(name: "a", alpha: "/local", beta: "me@host:project"))
        XCTAssertEqual(restored.resolvedTarget, "me@host:~/project")
    }

    func testMissingUserIsNotReplacedByAdmin() {
        XCTAssertEqual(NewSessionDraft.parseSSHEndpoint("ssh://host:22/srv")?.user, "")
    }

    func testProblemsMutagenWouldMisreadAreCaughtInTheForm() {
        XCTAssertTrue(remoteDraft().isValid)
        let edits: [(inout NewSessionDraft) -> Void] = [
            { $0.name = "my project" }, { $0.name = "1project" }, { $0.sshPath = "" },
            { $0.sshPort = "22a" }, { $0.sshPort = "70000" }, { $0.sshHost = "a/b" },
            { $0.sshUser = ""; $0.sshHost = "-oProxyCommand=x" },
            { $0.targetKind = .custom; $0.customTarget = "-oProxyCommand=x:/srv" }
        ]
        for (index, edit) in edits.enumerated() {
            var draft = remoteDraft()
            edit(&draft)
            XCTAssertFalse(draft.isValid, "edit \(index)")
        }
    }

    func testSuggestedNamesAreValid() {
        XCTAssertEqual(NewSessionDraft.suggestedName(forFolder: "/a/My site_v1.2"), "My-site-v1-2-sync")
        XCTAssertEqual(NewSessionDraft.suggestedName(forFolder: "/a/2024"), "folder-2024-sync")
        XCTAssertEqual(NewSessionDraft.suggestedName(forFolder: "/a/__"), "folder-sync")
    }

    private func remoteDraft() -> NewSessionDraft {
        var draft = NewSessionDraft()
        draft.name = "project-sync"
        draft.localPath = "/Users/test/project"
        draft.sshHost = "host.example"
        draft.sshPath = "/srv/project"
        return draft
    }
}
