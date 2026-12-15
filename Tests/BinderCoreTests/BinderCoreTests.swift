import Foundation
import BinderCore

struct TestFailure: Error, CustomStringConvertible {
    let message: String
    var description: String { message }
}

func expect(_ condition: @autoclosure () throws -> Bool, _ message: String = "Expectation failed", line: Int = #line) throws {
    if !(try condition()) {
        throw TestFailure(message: "Line \(line): \(message)")
    }
}

func makeTempStore() throws -> (tempDir: URL, store: BinderStore) {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("binder-tests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return (dir, BinderStore(rootURL: dir))
}

@main
struct BinderCoreTestRunner {
    static func main() {
        let cases: [(String, () throws -> Void)] = [
            ("Agent activity retention, concurrent writers and privacy controls", testAgentActivity),
            ("Agent instructions and recipe guidance", testAgentInstructions),
            ("Transient and persistent Git index locks", testIndexLock),
            ("Folder totals and attachment content counts", testAttachmentCounts),
            ("App and linked MCP helper share launch metadata", testBinderBuild),
            ("Project creation and project.yaml round-trip", testProjectCreationAndYAMLConfigRoundTrip),
            ("Auto-detect project from working directory via repo field", testDetectProjectFromWorkingDirectory),
            ("Clip frontmatter round-trip, inbox sorting, and filing into section", testClipFrontmatterRoundTripAndFiling),
            ("Section base_version optimistic concurrency and search-replace edits", testSectionOptimisticConcurrencyAndEdits),
            ("Log-style slicing and token-budgeted context pack with manifest", testLogSectionSlicingAndContextPackBudgeting),
            ("Agent context presets, priority and overrides", testContextPresets),
            ("Context pack limits include oversized metadata", testPackLimits),
            ("Batch inbox filing, archive and failure isolation", testBatchInbox),
            ("Draft recovery, isolation and cleanup", testDraftFiles),
            ("Policy evaluation enforces strictest rule, section overrides, and clip burst cap", testPolicyEvaluationAndBurstLimit),
            ("Atomic proposal queue and AppLock running/Quiet Mode inspection", testAtomicProposalQueueAndAppLock),
            ("Git explicit-path staging isolates uncommitted captures during commit and revert", testGitExplicitPathCommitsAndRevertIsolation),
            ("SQLite FTS5 search (WAL read-only) and direct-file fallback", testSearchFTS5AndFallback),
            ("ClipMediaReader reads image base64 and plain-text file clips", testClipMediaReader),
            ("ProposalApplier atomic apply, stale rejection, expiry, and diffs", testProposalApplierAtomicityAndDiffs),
            ("Uncommitted clip capture-and-file commits cleanly without git pathspec error", testUncommittedClipFileAndCommit),
            ("Dependent and conflicting multi-op proposals are truly all-or-nothing", testMultiOpDependentAndConflictingProposals),
            ("ProposalPolicyEngine scopes trust by project and caps batched add_clip bursts", testProposalPolicyEngineTrustAndBatchedBurst),
            ("Path traversal rejection, malformed file tolerance, ambiguous edit, and token cache", testSecurityResilienceAndPolish),
            ("Native XLSX and DOCX extraction, sheet coverage, limits and token estimates", testOfficeDocumentExtractionAndTokens),
            ("Proposal validation errors, created IDs, section delete lock and URL sources", testProposalValidationCreatedIDsAndSectionDeleteLock),
            ("Trust grant inspection, revocation and expiration pruning", testTrustGrantVisibilityAndRevocation),
            ("Context pack manifest accuracy, log slice notes, heading dedup and line fallback", testContextPackManifestAccuracyHeadingsAndLineTruncation),
            ("Search deduplicates filed text clips and respects includeArchive", testSearchFiledClipDeduplicationAndIncludeArchive),
            ("Removing clips and managed files cleans links and archive without touching external files", testCleanContextRemovalPreservesExternalFiles)
        ]

        var passed = 0
        var failed = 0
        for (name, body) in cases {
            do {
                try body()
                print("  PASS  \(name)")
                passed += 1
            } catch {
                fputs("  FAIL  \(name): \(error)\n", stderr)
                failed += 1
            }
        }
        print("\nBinderCoreTests: \(passed) passed, \(failed) failed")
        exit(failed == 0 ? 0 : 1)
    }

    static func testAgentActivity() throws {
        let (dir, store) = try makeTempStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let log = AgentActivityLog(store: store)
        let event = AgentActivity(client: "Test", project: "demo", tool: "read_section", estimatedTokens: 50)
        try log.setEnabled(false)
        try log.record(event)
        try expect(try log.read().events.isEmpty)
        try log.setEnabled(true)
        DispatchQueue.concurrentPerform(iterations: 12) { index in
            try? AgentActivityLog(store: store).record(AgentActivity(client: "Client-\(index)", project: nil, tool: "list_projects"))
        }
        var snapshot = try log.read()
        try expect(Set(snapshot.events.map(\.client)).count == 12)
        let url = store.binderMetaURL.appendingPathComponent("activity.json")
        let seed = try JSONEncoder().encode(Array(repeating: snapshot.events[0], count: 500))
        try Data(("{\"enabled\":true,\"events\":" + String(decoding: seed, as: UTF8.self) + "}").utf8).write(to: url)
        try log.record(event)
        snapshot = try log.read()
        try expect(snapshot.events.count == 500 && snapshot.events.first?.id == event.id)
        try log.clear()
        try expect(try log.read().events.isEmpty)
    }

    static func testAgentInstructions() throws {
        let (root, store) = try makeTempStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let (slug, original, _) = try store.createProject(name: "Example")
        var config = original
        config.contextPack.whenToUse = "General orientation"
        config.contextPresets["Support"] = ContextPackRecipe(budget: 900, whenToUse: "Troubleshooting")
        _ = try store.saveProjectConfig(config, slug: slug)
        let summary = try store.listProjects().first
        try expect(summary?.defaultRecipe.whenToUse == "General orientation")
        try expect(summary?.contextPresets["Support"]?.whenToUse == "Troubleshooting")
        let instructions = AgentInstructions.markdown(project: slug, config: config)
        try expect(instructions.contains(slug) && instructions.contains("when_to_use"))
        try expect(instructions.contains("get_context_pack") && instructions.contains("read_section"))
        let legacy = try ProjectConfig.decode(fromYAML: "name: Demo\nsections: []\ncontext_pack: {budget: 900, include: []}")
        try expect(legacy.contextPack.whenToUse == nil)
    }

    static func testIndexLock() throws {
        let (root, _) = try makeTempStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let git = GitRepository(rootURL: root)
        try git.initializeIfNeeded()
        let lock = root.appendingPathComponent(".git/index.lock")
        try Data("busy".utf8).write(to: lock)
        try Data("saved".utf8).write(to: root.appendingPathComponent("section.md"))
        do {
            try git.commit(paths: ["section.md"], actor: "test", reason: "Busy")
            throw TestFailure(message: "Unexpected commit while locked")
        } catch BinderError.gitFailed { }
        try expect(try Data(contentsOf: lock) == Data("busy".utf8))
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.08) {
            try? FileManager.default.removeItem(at: lock)
        }
        try git.commit(paths: ["section.md"], actor: "test", reason: "Retry")
        try expect(try git.log().count == 1)
    }

    static func testAttachmentCounts() throws {
        let (root, store) = try makeTempStore()
        defer { try? FileManager.default.removeItem(at: root) }
        try store.initializeIfNeeded()
        let (slug, _, _) = try store.createProject(name: "Count")
        let dir = root.appendingPathComponent("sample")
        let fm = FileManager.default
        for sub in ["src", "build", ".hidden"] {
            try fm.createDirectory(at: dir.appendingPathComponent(sub), withIntermediateDirectories: true)
            try Data("abcdef".utf8).write(to: dir.appendingPathComponent(sub + "/a.swift"))
        }
        let csv = dir.appendingPathComponent("data.CSV")
        let sheet = dir.appendingPathComponent("table.xlsx")
        try Data("abc".utf8).write(to: csv)
        try Data("unsupported".utf8).write(to: sheet)
        try Data([0, 1]).write(to: dir.appendingPathComponent("binary.txt"))
        try fm.createSymbolicLink(at: dir.appendingPathComponent("alias.csv"), withDestinationURL: csv)
        let result = try TokenEstimator().estimateFolder(dir)
        try expect(result.tokens == 3 && result.counted == 2 && result.skipped >= 3)
        do {
            try store.addFileClip(project: slug, sourceFileURL: dir)
            throw TestFailure(message: "Copied a folder")
        } catch BinderError.invalidOperation { }
        let a = try store.addFileClip(project: slug, sourceFileURL: csv).clip
        let b = try store.addFileClip(project: slug, sourceFileURL: sheet).clip
        try expect(try Clip.parse(from: a.serialize()).contentTokens == 1)
        try expect(try Clip.parse(from: b.serialize()).contentTokens == nil)
        try expect(Clip(kind: .file, file: "old.xlsx", tokens: 14, tokensExact: true, body: "label").contentTokens == nil)
    }

    static func testBinderBuild() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let contents = root.appendingPathComponent("Binder.app/Contents")
        let bin = contents.appendingPathComponent("MacOS")
        try fm.createDirectory(at: bin, withIntermediateDirectories: true)
        let info = contents.appendingPathComponent("Info.plist")
        let app = bin.appendingPathComponent("Binder")
        let helper = bin.appendingPathComponent("binder-mcp")
        let link = root.appendingPathComponent("linked-helper")
        try Data().write(to: app)
        try Data().write(to: helper)
        try fm.createSymbolicLink(at: link, withDestinationURL: helper)
        let metadata: [String: Any] = [
            "CFBundleIdentifier": "com.jgreeninfotech.binder",
            "CFBundleShortVersionString": "2.0.0", "CFBundleVersion": "42",
            "BinderChannel": "Beta", "BinderCommit": "1234567890abcdef",
            "BinderBranch": "feature/a&b", "BinderBuiltAt": "2026-12-14T10:00:00Z",
            "LSUIElement": true
        ]
        try PropertyListSerialization.data(fromPropertyList: metadata, format: .xml, options: 0).write(to: info)
        let running = BinderBuild(executable: app)
        try expect(running.details == BinderBuild(executable: link).details)
        try expect(running.branch == "feature/a&b")
        try expect(running.serverVersion == "2.0.0-beta+42.g1234567")
        try fm.removeItem(at: info)
        try expect(running.label == "2.0.0 Beta · Build 42")
        try expect(BinderBuild(executable: app).label == "Development (unbundled)")
    }

    static func testProjectCreationAndYAMLConfigRoundTrip() throws {
        let (tempDir, store) = try makeTempStore()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let (slug, config, touched) = try store.createProject(
            name: "Acme API",
            description: "Public REST API",
            repo: "~/code/acme-api"
        )
        try expect(slug == "acme-api", "slug mismatch")
        try expect(config.sections.count == 5, "expected 5 default sections")
        try expect(touched.count == 6, "expected 6 touched paths")

        let reloaded = try store.loadProjectConfig(slug: slug)
        try expect(reloaded.name == "Acme API")
        try expect(reloaded.description == "Public REST API")
        try expect(reloaded.repo == "~/code/acme-api")
        try expect(reloaded.sections.map(\.slug) == ["overview", "decisions", "architecture", "open-questions", "references"])
        try expect(reloaded.sections[1].effectiveStyle == .log)
        try expect(reloaded.policies.policy(forOperation: "add_clip") == .apply)
        try expect(reloaded.policies.policy(forOperation: "delete") == .alwaysAsk)
        try expect(reloaded.policies.policy(forSection: "decisions") == .alwaysAsk)
    }

    static func testDetectProjectFromWorkingDirectory() throws {
        let (tempDir, store) = try makeTempStore()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fakeRepo = tempDir.appendingPathComponent("repos/acme-api", isDirectory: true)
        let nestedDir = fakeRepo.appendingPathComponent("Sources/Billing", isDirectory: true)
        try FileManager.default.createDirectory(at: nestedDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: fakeRepo.appendingPathComponent(".git"), withIntermediateDirectories: true)

        _ = try store.createProject(name: "Acme API", repo: fakeRepo.path)

        try expect(try store.detectProject(forWorkingDirectory: fakeRepo) == "acme-api")
        try expect(try store.detectProject(forWorkingDirectory: nestedDir) == "acme-api")
        try expect(try store.detectProject(forWorkingDirectory: tempDir) == nil)
    }

    static func testClipFrontmatterRoundTripAndFiling() throws {
        let (tempDir, store) = try makeTempStore()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        _ = try store.createProject(name: "Acme API")
        let t1 = Date(timeIntervalSince1970: 1_797_199_900)
        let t2 = Date(timeIntervalSince1970: 1_797_200_000)

        let (clip1, _) = try store.addTextClip(
            project: "acme-api",
            text: "Rate limit is 100 req/min on free tier.",
            sourceApp: "Safari",
            sourceTitle: "Rate limits",
            sourceURL: "https://example.com/docs/rate-limits",
            note: "Check our tier before launch",
            captured: t1,
            id: "k3f9"
        )
        let (clip2, _) = try store.addTextClip(
            project: "acme-api",
            text: "Enterprise tier gets 10k req/min.",
            sourceApp: "Slack",
            captured: t2,
            id: "m2p1"
        )

        let inbox = try store.listInbox(project: "acme-api")
        try expect(inbox.map(\.id) == ["m2p1", "k3f9"])
        try expect(clip1.sourceApp == "Safari")
        try expect(clip1.note == "Check our tier before launch")
        try expect(clip1.tokens > 0)

        let touched = try store.fileClip(project: "acme-api", clipID: clip1.id, intoSection: "architecture")
        try expect(touched.count == 3)

        try expect(try store.listInbox(project: "acme-api").map(\.id) == [clip2.id])
        try expect(try store.listArchive(project: "acme-api").map(\.id) == [clip1.id])

        let arch = try store.readSection(project: "acme-api", section: "architecture")
        try expect(arch.content.contains("<!-- clip:k3f9 -->"))
        try expect(arch.content.contains("Rate limit is 100 req/min"))
    }

    static func testSectionOptimisticConcurrencyAndEdits() throws {
        let (tempDir, store) = try makeTempStore()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        _ = try store.createProject(name: "Acme API")
        let initial = try store.readSection(project: "acme-api", section: "overview")

        _ = try store.updateSection(
            project: "acme-api",
            section: "overview",
            baseVersion: initial.baseVersion,
            edits: [SectionEdit(find: "# Overview", replace: "# Overview\n\nPublic REST API.")]
        )

        let updated = try store.readSection(project: "acme-api", section: "overview")
        try expect(updated.content.contains("Public REST API."))
        try expect(updated.baseVersion != initial.baseVersion)

        var threwStale = false
        do {
            _ = try store.updateSection(
                project: "acme-api",
                section: "overview",
                baseVersion: initial.baseVersion,
                newContent: "Should fail"
            )
        } catch BinderError.staleVersion(let section, let expected, let actual) {
            threwStale = (section == "overview" && expected == initial.baseVersion && actual == updated.baseVersion)
        }
        try expect(threwStale, "Expected staleVersion error")
    }

    static func testLogSectionSlicingAndContextPackBudgeting() throws {
        let (tempDir, store) = try makeTempStore()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        _ = try store.createProject(name: "Acme API", description: "Billing & REST API")

        let overview = try store.readSection(project: "acme-api", section: "overview")
        _ = try store.updateSection(
            project: "acme-api",
            section: "overview",
            baseVersion: overview.baseVersion,
            newContent: "# Overview\n\nShort summary paragraph."
        )

        let decisions = try store.readSection(project: "acme-api", section: "decisions")
        _ = try store.updateSection(
            project: "acme-api",
            section: "decisions",
            baseVersion: decisions.baseVersion,
            newContent: """
            # Decisions

            ## 2026-10-01 — Old decision
            Old details.

            ## 2026-12-01 — Middle decision
            Middle details.

            ## 2026-12-13 — Latest decision
            Latest details.
            """
        )

        let arch = try store.readSection(project: "acme-api", section: "architecture")
        let longParagraphs = (1...12)
            .map { "Paragraph \($0): " + String(repeating: "architecture details ", count: 12) }
            .joined(separator: "\n\n")
        _ = try store.updateSection(
            project: "acme-api",
            section: "architecture",
            baseVersion: arch.baseVersion,
            newContent: longParagraphs
        )

        let pack = try store.buildContextPack(
            project: "acme-api",
            budgetOverride: 450,
            includeOverride: ["overview", "decisions(last 2)", "architecture", "open-questions"]
        )

        try expect(pack.usedTokens <= 450)
        try expect(pack.markdown.contains("Latest decision"))
        try expect(pack.markdown.contains("Middle decision"))
        try expect(!pack.markdown.contains("Old decision"))

        let statusBySlug = Dictionary(uniqueKeysWithValues: pack.manifest.map { ($0.slug, $0.status) })
        try expect(statusBySlug["overview"] == .included)
        try expect(statusBySlug["decisions"] == .included)
        try expect(statusBySlug["architecture"] == .cut)
        try expect(statusBySlug["open-questions"] == .skipped)
        try expect(statusBySlug["references"] == .skipped)
        try expect(pack.markdown.contains("Context Pack Manifest"))
    }

    static func testBatchInbox() throws {
        let (dir, store) = try makeTempStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        _ = try store.createProject(name: "Batch")
        let applier = ProposalApplier(store: store)
        let ids = try ["one", "two", "three", "four"].map {
            try store.addTextClip(project: "batch", text: "Clip " + $0).clip.id
        }
        let initial = try store.readSection(project: "batch", section: "overview")
        do {
            try applier.organizeInbox(project: "batch", ids: [ids[0], "missing"], section: "overview")
            throw TestFailure(message: "Missing clip should reject the batch")
        } catch is BinderError {}
        try expect(try store.listInbox(project: "batch").count == 4)
        try expect(try store.readSection(project: "batch", section: "overview") == initial)
        try applier.organizeInbox(project: "batch", ids: [ids[1], ids[0]], section: "overview")
        let filed = try store.readSection(project: "batch", section: "overview")
        let first = filed.content.range(of: "Clip two")
        let second = filed.content.range(of: "Clip one")
        guard let first, let second else { throw TestFailure(message: "Filed clips missing") }
        try expect(first.lowerBound < second.lowerBound)
        try applier.organizeInbox(project: "batch", ids: [ids[2], ids[3]], section: nil)
        try expect(try store.listInbox(project: "batch").isEmpty)
        try expect(try store.listArchive(project: "batch").count == 4)
        try expect(try store.readSection(project: "batch", section: "overview") == filed)
    }

    static func testContextPresets() throws {
        let (dir, store) = try makeTempStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (slug, original, _) = try store.createProject(name: "Recipes")
        var config = original
        let recipe = ContextPackRecipe(budget: 600, include: ["references", "overview"])
        config.contextPresets["Research"] = recipe
        _ = try store.saveProjectConfig(config, slug: slug)
        try expect(try store.listProjects().first?.contextPresets["Research"] == recipe)
        let overview = try store.readSection(project: slug, section: "overview")
        _ = try store.updateSection(project: slug, section: "overview", baseVersion: overview.baseVersion,
                                    newContent: String(repeating: "Oversized ", count: 400))
        let ref = try store.readSection(project: slug, section: "references")
        _ = try store.updateSection(project: slug, section: "references", baseVersion: ref.baseVersion,
                                    newContent: "Important finding")
        let pack = try store.buildContextPack(project: slug, preset: "Research")
        try expect(pack.manifest.first?.slug == "references")
        try expect(pack.markdown.contains("Important finding") && pack.budgetTokens == 600)
        let ordinary = try store.buildContextPack(project: slug)
        try expect(!ordinary.markdown.contains("Important finding"))
        try expect(ordinary.budgetTokens == original.contextPack.budget)
        let explicit = try store.buildContextPack(project: slug, preset: "Research", budgetOverride: 250,
                                                  includeOverride: ["overview", "references"])
        try expect(explicit.usedTokens <= 250 && explicit.budgetTokens == 250)
        try expect(explicit.manifest.first?.status == .skipped && explicit.markdown.contains("Important finding"))
        let now = Date()
        let preview = try store.buildContextPack(project: slug, budgetOverride: recipe.budget,
                                                 includeOverride: recipe.include, builtAt: now)
        try expect(try store.buildContextPack(project: slug, preset: "Research", builtAt: now) == preview)
        do {
            _ = try store.buildContextPack(project: slug, preset: "unknown")
            throw TestFailure(message: "An unknown preset must not silently use the default.")
        } catch BinderError.invalidOperation { }
    }

    static func testPackLimits() throws {
        var config = ProjectConfig(name: "Budget", description: String(repeating: "Details ", count: 500))
        config.sections += (1...60).map {
            SectionDefinition(slug: "extra-\($0)", title: String(repeating: "Long title ", count: 25))
        }
        let section = SectionContent(slug: "overview", title: "Overview", style: .prose,
                                     content: "Useful context", estimatedTokens: 5)
        for ratio in [1.0, 3.0, 4.5] {
            let estimator = TokenEstimator(charsPerToken: ratio)
            let builder = ContextPackBuilder(estimator: estimator)
            for limit in [0, 1, 15, 99, 100, 450, 10_000] {
                let pack = builder.build(projectSlug: "budget", config: config, sections: ["overview": section],
                                         budgetOverride: limit, includeOverride: ["overview"])
                try expect(pack.usedTokens == estimator.estimate(pack.markdown))
                try expect(pack.usedTokens <= limit)
                try expect(pack.manifest.count == config.sections.count)
                if limit >= 450 { try expect(pack.markdown.contains("Useful context")) }
            }
        }
    }

    static func testDraftFiles() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = DraftFile(directory: dir, project: "alpha", section: "overview")
        try expect(try file.read() == nil)
        let draft = SectionDraft(baseVersion: "original", content: "Unsaved 📝")
        try file.write(draft)
        try expect(try DraftFile(directory: dir, project: "alpha", section: "overview").read() == draft)
        try expect(try DraftFile(directory: dir, project: "beta", section: "overview").read() == nil)
        try expect(try DraftFile(directory: dir, project: "alpha", section: "notes").read() == nil)
        try file.write(SectionDraft(baseVersion: "original", content: ""))
        try expect(try file.read()?.content == "")
        try file.write(nil)
        try file.write(nil)
        try expect(try file.read() == nil)
    }

    static func testPolicyEvaluationAndBurstLimit() throws {
        let policies = ProjectPolicies()

        let addClipReq = ProposalRequest(
            project: "acme-api",
            agent: "claude-code",
            reason: "Save finding",
            ops: [.addClip(text: "note", source: nil, note: nil)]
        )
        try expect(PolicyEvaluator.effectivePolicy(for: addClipReq, policies: policies, recentAutoAppliedClips: 0) == .apply)
        try expect(PolicyEvaluator.effectivePolicy(for: addClipReq, policies: policies, recentAutoAppliedClips: 20) == .ask)

        let touchDecisionsReq = ProposalRequest(
            project: "acme-api",
            agent: "claude-code",
            reason: "Add decision",
            ops: [.updateSection(section: "decisions", baseVersion: "abc", content: "new", edits: nil)]
        )
        try expect(PolicyEvaluator.effectivePolicy(for: touchDecisionsReq, policies: policies) == .alwaysAsk)
    }

    static func testAtomicProposalQueueAndAppLock() throws {
        let (tempDir, store) = try makeTempStore()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        try store.initializeIfNeeded()
        let queue = ProposalQueue(proposalsURL: store.proposalsURL)

        let req = ProposalRequest(
            id: "p_7h2k",
            project: "acme-api",
            agent: "claude-code",
            reason: "Consolidate clips",
            ops: [
                .updateSection(
                    section: "architecture",
                    baseVersion: "a91c07",
                    content: nil,
                    edits: [SectionEdit(find: "TBD", replace: "100 req/min")]
                ),
                .archiveClips(clipIDs: ["k3f9", "m2p1"])
            ]
        )
        try queue.submit(req)

        let pending = try queue.listPendingRequests()
        try expect(pending.count == 1)
        try expect(pending.first?.id == "p_7h2k")
        try expect(pending.first?.ops.count == 2)

        try queue.writeResult(ProposalResult(id: "p_7h2k", status: .applied, note: "Looks good", commitHash: "deadbeef"))
        try expect(try queue.listPendingRequests().isEmpty)
        let result = try queue.readResult(id: "p_7h2k")
        try expect(result?.status == .applied)
        try expect(result?.commitHash == "deadbeef")

        try expect(!AppLock.inspect(at: store.appLockURL).isRunning)
        let lock = try AppLock.acquire(at: store.appLockURL, quietMode: true)
        let probe = AppLock.inspect(at: store.appLockURL)
        try expect(probe.isRunning)
        try expect(probe.state?.quietMode == true)
        lock.release()
        try expect(!AppLock.inspect(at: store.appLockURL).isRunning)
    }

    static func testGitExplicitPathCommitsAndRevertIsolation() throws {
        let (tempDir, store) = try makeTempStore()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let git = GitRepository(rootURL: tempDir)
        let (_, _, projectPaths) = try store.createProject(name: "Acme API")
        try git.commit(paths: projectPaths, actor: "user", reason: "Create Acme API project")

        let (uncommittedClip, _) = try store.addTextClip(
            project: "acme-api",
            text: "Uncommitted capture that must stay untouched",
            id: "u1a2"
        )

        let overview = try store.readSection(project: "acme-api", section: "overview")
        let overviewPath = try store.updateSection(
            project: "acme-api",
            section: "overview",
            baseVersion: overview.baseVersion,
            newContent: "# Overview\n\nAgent proposed edit."
        )
        let proposalCommit = try git.commit(paths: [overviewPath], actor: "claude-code", reason: "Update overview")

        let log = try git.log(projectSlug: "acme-api")
        try expect(log.count == 2)
        try expect(log[0].subject.contains("claude-code"))

        _ = try git.revert(commitHash: proposalCommit)
        let revertedOverview = try store.readSection(project: "acme-api", section: "overview")
        try expect(!revertedOverview.content.contains("Agent proposed edit."))

        let inboxAfterRevert = try store.listInbox(project: "acme-api")
        try expect(inboxAfterRevert.map(\.id) == [uncommittedClip.id])
    }

    static func testSearchFTS5AndFallback() throws {
        let (tempDir, store) = try makeTempStore()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        _ = try store.createProject(name: "Acme API")
        let arch = try store.readSection(project: "acme-api", section: "architecture")
        _ = try store.updateSection(
            project: "acme-api",
            section: "architecture",
            baseVersion: arch.baseVersion,
            newContent: "# Architecture\n\nUses token bucket rate limiting at the edge."
        )
        _ = try store.addTextClip(project: "acme-api", text: "Edge rate limiting notes from Cloudflare", id: "r1a2")

        // 1. Direct fallback (no index.sqlite yet)
        let fallbackHits = try store.search(query: "rate limiting", project: "acme-api")
        try expect(fallbackHits.count == 2, "expected 2 fallback hits, got \(fallbackHits.count)")

        _ = try store.createProject(name: "Elsewhere")
        _ = try store.addTextClip(project: "elsewhere", text: "İstanbul — rate limiting", id: "r1a3")
        let global = try store.search(query: "rate limiting")
        try expect(global.count == 3 && global.contains { $0.project == "elsewhere" })

        // 2. Build SQLite FTS5 index (WAL mode) and search read-only
        let index = SQLiteSearchIndex(dbURL: store.indexSQLiteURL)
        try index.rebuild(from: store)
        try expect(try store.search(query: "rate limiting").count == 3)
        let ftsHits = try store.search(query: "rate limiting", project: "acme-api")
        try expect(ftsHits.count == 2, "expected 2 FTS5 hits, got \(ftsHits.count)")
    }

    static func testClipMediaReader() throws {
        let (tempDir, store) = try makeTempStore()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        _ = try store.createProject(name: "Acme API")

        // 1x1 PNG bytes
        let pngURL = tempDir.appendingPathComponent("pixel.png")
        let fakePng = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        try fakePng.write(to: pngURL)

        let (imgClip, _) = try store.addFileClip(project: "acme-api", sourceFileURL: pngURL, id: "img1")
        let payload = ClipMediaReader.readPayload(for: imgClip, in: store, project: "acme-api")
        if case .image(let b64, let mime) = payload {
            try expect(mime == "image/png")
            try expect(Data(base64Encoded: b64) == fakePng)
        } else {
            throw TestFailure(message: "Expected .image payload, got \(payload)")
        }
    }

    static func testProposalApplierAtomicityAndDiffs() throws {
        let (tempDir, store) = try makeTempStore()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let git = GitRepository(rootURL: tempDir)
        let applier = ProposalApplier(store: store, git: git)

        let (_, _, projectPaths) = try store.createProject(name: "Acme API")
        try git.commit(paths: projectPaths, actor: "user", reason: "Init project")
        let (clip, clipPath) = try store.addTextClip(project: "acme-api", text: "Rate limit is 100/min.", id: "c1a2")
        try git.commit(paths: [clipPath], actor: "user", reason: "Capture clip")

        let arch = try store.readSection(project: "acme-api", section: "architecture")

        // 1. Preview diff & token delta
        let req = ProposalRequest(
            id: "p_apply1",
            project: "acme-api",
            agent: "claude-code",
            reason: "Consolidate rate limit clip",
            ops: [
                .updateSection(
                    section: "architecture",
                    baseVersion: arch.baseVersion,
                    content: "# Architecture\n\n## Rate Limits\n100 requests per minute.\n",
                    edits: nil
                ),
                .archiveClips(clipIDs: [clip.id])
            ]
        )
        let preview = try applier.preview(req)
        try expect(!preview.isStale)
        try expect(preview.operations.count == 2)
        try expect(preview.totalAddedTokens > 0)

        // 2. Apply atomically -> 1 git commit, clip archived, section updated
        let result = applier.apply(req, reviewerNote: "Ship it")
        try expect(result.status == .applied, "expected applied, got \(result)")
        try expect(result.commitHash != nil)
        try expect(result.note == "Ship it")
        try expect(try store.listInbox(project: "acme-api").isEmpty)
        try expect(try store.listArchive(project: "acme-api").map(\.id) == [clip.id])

        // 3. Stale base_version must fail atomically without archiving a second clip
        let (clip2, _) = try store.addTextClip(project: "acme-api", text: "Second clip", id: "c2b3")
        let staleReq = ProposalRequest(
            id: "p_stale1",
            project: "acme-api",
            agent: "claude-code",
            reason: "Stale update",
            ops: [
                .archiveClips(clipIDs: [clip2.id]),
                .updateSection(section: "architecture", baseVersion: arch.baseVersion, content: "Overwrite", edits: nil)
            ]
        )
        let staleRes = applier.apply(staleReq)
        try expect(staleRes.status == .stale, "expected stale, got \(staleRes)")
        try expect(try store.listInbox(project: "acme-api").map(\.id) == [clip2.id], "clip2 must remain in inbox")

        // 4. 7-day expiration
        let oldDate = Date().addingTimeInterval(-(8 * 24 * 60 * 60))
        let expiredReq = ProposalRequest(
            id: "p_old1",
            project: "acme-api",
            agent: "claude-code",
            reason: "Old proposal",
            ops: [.addClip(text: "old", source: nil, note: nil)],
            created: oldDate
        )
        let expiredRes = applier.apply(expiredReq)
        try expect(expiredRes.status == .expired)
    }

    static func testUncommittedClipFileAndCommit() throws {
        let (tempDir, store) = try makeTempStore()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let git = GitRepository(rootURL: tempDir)
        let (_, _, projectPaths) = try store.createProject(name: "Fresh Clip Test")
        try git.commit(paths: projectPaths, actor: "user", reason: "Init project")

        // Capture a clip and IMMEDIATELY file it without committing the inbox file first (Finding #1).
        let (clip, _) = try store.addTextClip(project: "fresh-clip-test", text: "Brand new clip text")
        try expect(clip.id.count == 8, "expected 8-char clip ID")
        let touched = try store.fileClip(project: "fresh-clip-test", clipID: clip.id, intoSection: "overview", position: "top")
        let hash = try git.commit(paths: touched, actor: "user", reason: "Capture and file straight to Overview")
        try expect(!hash.isEmpty)

        let overview = try store.readSection(project: "fresh-clip-test", section: "overview")
        try expect(overview.content.contains("Brand new clip text"))
        try expect(try store.listArchive(project: "fresh-clip-test").map(\.id) == [clip.id])
    }

    static func testMultiOpDependentAndConflictingProposals() throws {
        let (tempDir, store) = try makeTempStore()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let git = GitRepository(rootURL: tempDir)
        let applier = ProposalApplier(store: store, git: git)
        let (_, _, projectPaths) = try store.createProject(name: "MultiOp")
        try git.commit(paths: projectPaths, actor: "user", reason: "Init")
        let (clip, _) = try store.addTextClip(project: "multiop", text: "Runbook step 1")

        // 1. Dependent multi-op: create_section -> update_section -> file_clip into the newly created section!
        let dependent = ProposalRequest(
            id: "p_depend01",
            project: "multiop",
            agent: "claude-code",
            reason: "Create Runbooks, populate, and file clip",
            ops: [
                .createSection(title: "Runbooks", after: "overview"),
                .updateSection(section: "runbooks", baseVersion: "", content: "# Runbooks\n\nIntro.\n", edits: nil),
                .fileClip(clipID: clip.id, section: "runbooks", position: "bottom")
            ]
        )
        let depRes = applier.apply(dependent)
        try expect(depRes.status == .applied, "expected dependent multi-op to apply, got \(depRes)")
        let runbooks = try store.readSection(project: "multiop", section: "runbooks")
        try expect(runbooks.content.contains("Intro.") && runbooks.content.contains("Runbook step 1"))

        // 2. Conflicting multi-op: two update_section ops with the same base_version must fail atomically (no partial write).
        let beforeContent = runbooks.content
        let conflicting = ProposalRequest(
            id: "p_confl01",
            project: "multiop",
            agent: "claude-code",
            reason: "Conflicting updates",
            ops: [
                .updateSection(section: "runbooks", baseVersion: runbooks.baseVersion, content: "First change\n", edits: nil),
                .updateSection(section: "runbooks", baseVersion: runbooks.baseVersion, content: "Second conflicting change\n", edits: nil)
            ]
        )
        let confRes = applier.apply(conflicting)
        try expect(confRes.status == .stale, "expected conflicting proposal to be stale, got \(confRes)")
        try expect(try store.readSection(project: "multiop", section: "runbooks").content == beforeContent)
    }

    static func testProposalPolicyEngineTrustAndBatchedBurst() throws {
        var engine = ProposalPolicyEngine(clipBurstLimit: 20, trustDuration: 3600)
        let policies = ProjectPolicies()
        let now = Date()

        // 1. Batched 25 add_clip ops in a single proposal must NOT bypass the 20-clip burst cap (Finding #8).
        let burstOps = (0..<25).map { ProposalOperation.addClip(text: "clip \($0)", source: nil, note: nil) }
        let burstReq = ProposalRequest(id: "p_burst001", project: "proj-a", agent: "agent1", reason: "Burst", ops: burstOps)
        try expect(engine.evaluate(request: burstReq, policies: policies, now: now) == .requireReview(.ask))

        // 2. Project-scoped trust windows (Finding #7).
        let editA = ProposalRequest(
            id: "p_edita001", project: "proj-a", agent: "agent1", reason: "Edit A",
            ops: [.updateSection(section: "overview", baseVersion: "1", content: "x", edits: nil)]
        )
        let editB = ProposalRequest(
            id: "p_editb001", project: "proj-b", agent: "agent1", reason: "Edit B",
            ops: [.updateSection(section: "overview", baseVersion: "1", content: "x", edits: nil)]
        )
        let editDecisions = ProposalRequest(
            id: "p_dec00001", project: "proj-a", agent: "agent1", reason: "Edit Decisions",
            ops: [.updateSection(section: "decisions", baseVersion: "1", content: "x", edits: nil)]
        )

        engine.grantTrust(for: editA, policy: .ask, now: now)
        try expect(engine.evaluate(request: editA, policies: policies, now: now) == .autoApply)
        try expect(engine.evaluate(request: editB, policies: policies, now: now) == .requireReview(.ask))
        try expect(engine.evaluate(request: editDecisions, policies: policies, now: now) == .requireReview(.alwaysAsk))
    }

    static func testSecurityResilienceAndPolish() throws {
        let (tempDir, store) = try makeTempStore()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        _ = try store.createProject(name: "Safe Proj")

        // 1. Path traversal rejected (Finding #11)
        var rejectedTraversal = false
        do { _ = try store.loadProjectConfig(slug: "../escape") } catch BinderError.invalidIdentifier { rejectedTraversal = true }
        try expect(rejectedTraversal, "expected path traversal to throw invalidIdentifier")

        // 2. Malformed clip skipped without breaking listInbox (Finding #15)
        let badClipURL = store.inboxURL(for: "safe-proj").appendingPathComponent("2026-12-13-bad00001.md")
        try "NOT VALID FRONTMATTER".write(to: badClipURL, atomically: true, encoding: .utf8)
        let (goodClip, _) = try store.addTextClip(project: "safe-proj", text: "Valid clip")
        try expect(try store.listInbox(project: "safe-proj").map(\.id) == [goodClip.id])

        // 3. Ambiguous edit rejected (Low polish)
        var rejectedAmbiguous = false
        do {
            _ = try SectionOperations.applyEdits([SectionEdit(find: "dup", replace: "x")], to: "dup and dup", sectionSlug: "overview")
        } catch BinderError.editTargetAmbiguous { rejectedAmbiguous = true }
        try expect(rejectedAmbiguous, "expected ambiguous edit rejection")

        // 4. CommonMark <...> wrapping for filenames with spaces
        let spaceClip = Clip(id: "sp123456", sourceTitle: "Shot.png", kind: .file, file: "files/sp123456-Screen Shot 1.png", body: "")
        let appended = SectionOperations.appendClip(spaceClip, to: "# Overview")
        try expect(appended.contains("![Shot.png](<../files/sp123456-Screen Shot 1.png>)"))

        // 5. Idempotent AppLock.release() (Finding #18)
        let lock = try AppLock.acquire(at: store.appLockURL)
        lock.release()
        lock.release() // must not crash or double-close

        // 6. SQLite token_cache & incremental reindexProject + 30-day proposal pruning
        let idx = SQLiteSearchIndex(dbURL: store.indexSQLiteURL)
        try idx.reindexProject("safe-proj", from: store)
        try idx.storeTokenCount(contentHash: "abc123", model: "claude-sonnet-4-5", tokens: 42)
        try expect(idx.cachedTokenCount(contentHash: "abc123", model: "claude-sonnet-4-5") == 42)

        let queue = ProposalQueue(proposalsURL: store.proposalsURL)
        let oldReq = ProposalRequest(
            id: "p_prune001", project: "safe-proj", agent: "a", reason: "old",
            ops: [.addClip(text: "x", source: nil, note: nil)],
            created: Date().addingTimeInterval(-(35 * 24 * 60 * 60))
        )
        try queue.submit(oldReq)
        try queue.writeResult(ProposalResult(id: oldReq.id, status: .applied))
        try expect(queue.pruneOldProposals(olderThanDays: 30) == 1)
    }

    /// Minimal ZIP builder (method 0 / stored) for self-contained OOXML unit tests without external tools.
    private static func makeZip(entries: [(String, String)]) -> Data {
        func u16(_ v: UInt16) -> Data {
            Data([UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF)])
        }
        func u32(_ v: UInt32) -> Data {
            Data([UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8((v >> 24) & 0xFF)])
        }
        var local = Data()
        var central = Data()
        for (name, content) in entries {
            let nameData = Data(name.utf8)
            let bodyData = Data(content.utf8)
            let offset = UInt32(local.count)
            // Local file header
            local.append(u32(0x0403_4b50))
            local.append(u16(20)) // version
            local.append(u16(0))  // flags
            local.append(u16(0))  // method: stored
            local.append(u16(0))  // time
            local.append(u16(0))  // date
            local.append(u32(0))  // crc32 (unused by reader)
            local.append(u32(UInt32(bodyData.count)))
            local.append(u32(UInt32(bodyData.count)))
            local.append(u16(UInt16(nameData.count)))
            local.append(u16(0))  // extra len
            local.append(nameData)
            local.append(bodyData)
            // Central directory header
            central.append(u32(0x0201_4b50))
            central.append(u16(20))
            central.append(u16(20))
            central.append(u16(0))
            central.append(u16(0))
            central.append(u16(0))
            central.append(u16(0))
            central.append(u32(0))
            central.append(u32(UInt32(bodyData.count)))
            central.append(u32(UInt32(bodyData.count)))
            central.append(u16(UInt16(nameData.count)))
            central.append(u16(0))
            central.append(u16(0))
            central.append(u16(0))
            central.append(u16(0))
            central.append(u32(0))
            central.append(u32(offset))
            central.append(nameData)
        }
        let cdOffset = UInt32(local.count)
        let cdSize = UInt32(central.count)
        var archive = local
        archive.append(central)
        // End of central directory
        archive.append(u32(0x0605_4b50))
        archive.append(u16(0))
        archive.append(u16(0))
        archive.append(u16(UInt16(entries.count)))
        archive.append(u16(UInt16(entries.count)))
        archive.append(u32(cdSize))
        archive.append(u32(cdOffset))
        archive.append(u16(0))
        return archive
    }

    static func testOfficeDocumentExtractionAndTokens() throws {
        let (tempDir, store) = try makeTempStore()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        _ = try store.createProject(name: "Office QA")

        // 1. Real XLSX archive with shared strings (including phonetic run), date style, formula value, sparse column, pipe char, and hidden empty sheet.
        let xlsxData = makeZip(entries: [
            ("xl/workbook.xml", """
                <?xml version="1.0" encoding="UTF-8"?>
                <workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">
                  <sheets>
                    <sheet name="Agreements" sheetId="1" r:id="rId1"/>
                    <sheet name="Notes" sheetId="2" r:id="rId2"/>
                    <sheet name="Meta" sheetId="3" state="hidden" r:id="rId3"/>
                  </sheets>
                </workbook>
                """),
            ("xl/_rels/workbook.xml.rels", """
                <?xml version="1.0" encoding="UTF-8"?>
                <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
                  <Relationship Id="rId1" Target="worksheets/sheet1.xml"/>
                  <Relationship Id="rId2" Target="/xl/worksheets/sheet2.xml"/>
                  <Relationship Id="rId3" Target="worksheets/sheet3.xml"/>
                </Relationships>
                """),
            ("xl/sharedStrings.xml", """
                <?xml version="1.0" encoding="UTF-8"?>
                <sst count="3" uniqueCount="3">
                  <si><t>Client</t><rPh sb="0" eb="1"><t>IGNORED_PHONETIC</t></rPh></si>
                  <si><r><t>Acme </t></r><r><t>Corp | West</t></r></si>
                  <si><t>Renewal</t></si>
                </sst>
                """),
            ("xl/styles.xml", """
                <?xml version="1.0" encoding="UTF-8"?>
                <styleSheet>
                  <numFmts count="1">
                    <numFmt numFmtId="164" formatCode="$#,##0.00"/>
                  </numFmts>
                  <cellXfs count="3">
                    <xf numFmtId="0"/>
                    <xf numFmtId="14"/>
                    <xf numFmtId="164"/>
                  </cellXfs>
                </styleSheet>
                """),
            ("xl/worksheets/sheet1.xml", """
                <?xml version="1.0" encoding="UTF-8"?>
                <worksheet><sheetData>
                  <row r="1">
                    <c r="A1" t="s"><v>0</v></c>
                    <c r="B1" t="s"><v>2</v></c>
                    <c r="C1" t="inlineStr"><is><t>Active</t></is></c>
                    <c r="D1" t="inlineStr"><is><t>Total</t></is></c>
                  </row>
                  <row r="2">
                    <c r="A2" t="s"><v>1</v></c>
                    <c r="B2" s="1"><v>46005</v></c>
                    <c r="C2" t="b"><v>1</v></c>
                    <c r="D2" s="2"><f>SUM(E2:F2)</f><v>2500</v></c>
                  </row>
                </sheetData></worksheet>
                """),
            ("xl/worksheets/sheet2.xml", """
                <?xml version="1.0" encoding="UTF-8"?>
                <worksheet><sheetData>
                  <row r="1"><c r="A1" t="inlineStr"><is><t>Note</t></is></c></row>
                  <row r="2"><c r="A2" t="inlineStr"><is><t>\(String(repeating: "Long detail ", count: 25))</t></is></c></row>
                  <row r="3"><c r="A3" t="inlineStr"><is><t>\(String(repeating: "Overflow row ", count: 25))</t></is></c></row>
                </sheetData></worksheet>
                """),
            ("xl/worksheets/sheet3.xml", """
                <?xml version="1.0" encoding="UTF-8"?>
                <worksheet><sheetData/></worksheet>
                """)
        ])

        let xlsxURL = tempDir.appendingPathComponent("Agreements.xlsx")
        try xlsxData.write(to: xlsxURL)

        guard let extracted = OfficeDocumentExtractor.extract(from: xlsxURL) else {
            throw TestFailure(message: "Expected XLSX extraction to succeed")
        }
        try expect(extracted.format == "xlsx")
        try expect(!extracted.truncated)
        try expect(extracted.text.contains("Sheets (3 of 3 included)"))
        try expect(extracted.text.contains("Acme Corp \\| West"))
        try expect(!extracted.text.contains("IGNORED_PHONETIC"))
        try expect(extracted.text.contains("2025-12-14"), "expected Excel serial 46005 -> 2025-12-14, got: \(extracted.text)")
        try expect(extracted.text.contains("TRUE"))
        try expect(extracted.text.contains("2500"))
        try expect(!extracted.text.contains("SUM(E2:F2)"))
        try expect(extracted.text.contains("Meta [hidden] (empty)"))

        // Truncation check
        guard let tight = OfficeDocumentExtractor.extract(from: xlsxURL, maxOutputChars: 250) else {
            throw TestFailure(message: "Expected truncated XLSX extraction")
        }
        try expect(tight.truncated)
        try expect(tight.text.contains("truncated"))

        // Token estimation & ClipMediaReader integration
        let (xlsxClip, _) = try store.addFileClip(project: "office-qa", sourceFileURL: xlsxURL, id: "xlsx0001")
        try expect((xlsxClip.contentTokens ?? 0) > 10)
        if case .documentText(let body, let format) = ClipMediaReader.readPayload(for: xlsxClip, in: store, project: "office-qa") {
            try expect(format == "xlsx" && body.contains("Agreements"))
        } else {
            throw TestFailure(message: "Expected .documentText for XLSX clip")
        }

        // 2. Real DOCX archive with heading, paragraph, tracked deletion exclusion, and table.
        let docxData = makeZip(entries: [
            ("word/document.xml", """
                <?xml version="1.0" encoding="UTF-8"?>
                <w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main">
                  <w:body>
                    <w:p>
                      <w:pPr><w:pStyle w:val="Heading1"/></w:pPr>
                      <w:r><w:t>Runbook Title</w:t></w:r>
                    </w:p>
                    <w:p>
                      <w:r><w:t>Active sentence. </w:t></w:r>
                      <w:del><w:r><w:delText>Deleted text</w:delText></w:r></w:del>
                      <w:r><w:t>Kept ending.</w:t></w:r>
                    </w:p>
                    <w:tbl>
                      <w:tr>
                        <w:tc><w:p><w:r><w:t>Key</w:t></w:r></w:p></w:tc>
                        <w:tc><w:p><w:r><w:t>Value</w:t></w:r></w:p></w:tc>
                      </w:tr>
                      <w:tr>
                        <w:tc><w:p><w:r><w:t>SLA</w:t></w:r></w:p></w:tc>
                        <w:tc><w:p><w:r><w:t>4 hours</w:t></w:r></w:p></w:tc>
                      </w:tr>
                    </w:tbl>
                  </w:body>
                </w:document>
                """)
        ])
        let docxURL = tempDir.appendingPathComponent("Runbook.docx")
        try docxData.write(to: docxURL)

        let (docxClip, _) = try store.addFileClip(project: "office-qa", sourceFileURL: docxURL, id: "docx0001")
        try expect((docxClip.contentTokens ?? 0) > 5)
        if case .documentText(let body, let format) = ClipMediaReader.readPayload(for: docxClip, in: store, project: "office-qa") {
            try expect(format == "docx")
            try expect(body.contains("# Runbook Title"))
            try expect(body.contains("Active sentence. Kept ending."))
            try expect(!body.contains("Deleted text"))
            try expect(body.contains("| SLA | 4 hours |"))
        } else {
            throw TestFailure(message: "Expected .documentText for DOCX clip")
        }

        // 3. Corrupt XLSX stays explicit binaryInfo with nil contentTokens.
        let badXlsxURL = tempDir.appendingPathComponent("corrupt.xlsx")
        try Data("not-a-zip".utf8).write(to: badXlsxURL)
        let (badClip, _) = try store.addFileClip(project: "office-qa", sourceFileURL: badXlsxURL, id: "badx0001")
        try expect(badClip.contentTokens == nil)
        if case .binaryInfo(let name, _) = ClipMediaReader.readPayload(for: badClip, in: store, project: "office-qa") {
            try expect(name.hasSuffix("corrupt.xlsx"))
        } else {
            throw TestFailure(message: "Expected .binaryInfo for corrupt XLSX")
        }
    }

    static func testProposalValidationCreatedIDsAndSectionDeleteLock() throws {
        let (tempDir, store) = try makeTempStore()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let git = GitRepository(rootURL: tempDir)
        let applier = ProposalApplier(store: store, git: git)

        let (_, _, projectPaths) = try store.createProject(name: "Validation")
        try git.commit(paths: projectPaths, actor: "user", reason: "Init")

        // 1. ProjectSummary includes section list
        let summary = try store.listProjects().first
        try expect(summary?.sections.map(\.slug) == ["overview", "decisions", "architecture", "open-questions", "references"])

        // 2. DecodingError helper produces readable field paths
        let missingBaseVersionJSON = Data(#"[{"op":"update_section","section":"overview","content":"hi"}]"#.utf8)
        do {
            _ = try JSONDecoder().decode([ProposalOperation].self, from: missingBaseVersionJSON)
            throw TestFailure(message: "Expected missing base_version decoding failure")
        } catch let err as DecodingError {
            let desc = BinderUtilities.describeDecodingError(err, rootLabel: "ops")
            try expect(desc.contains("ops[0]") && desc.contains("base_version"), "got: \(desc)")
        }

        let badDeleteTargetJSON = Data(#"[{"op":"delete","target":"bogus:foo"}]"#.utf8)
        do {
            _ = try JSONDecoder().decode([ProposalOperation].self, from: badDeleteTargetJSON)
            throw TestFailure(message: "Expected invalid delete target decoding failure")
        } catch let err as DecodingError {
            let desc = BinderUtilities.describeDecodingError(err, rootLabel: "ops")
            try expect(desc.contains("ops[0].target") && desc.contains("section:"), "got: \(desc)")
        }

        // 3. add_clip parses URL source into sourceURL and returns createdClips
        let clipReq = ProposalRequest(
            id: "p_url00001", project: "validation", agent: "test-agent", reason: "Add URL clip",
            ops: [.addClip(text: "URL finding", source: "https://example.com/spec", note: "Read me")]
        )
        let clipRes = applier.apply(clipReq)
        try expect(clipRes.status == .applied)
        try expect(clipRes.createdClips?.count == 1)
        let createdClip = try store.readClip(project: "validation", clipID: clipRes.createdClips![0])
        try expect(createdClip.sourceURL == "https://example.com/spec")
        try expect(createdClip.sourceTitle == nil)

        // 4. create_section supports style + initial content and returns createdSections with baseVersion
        let secReq = ProposalRequest(
            id: "p_sec00001", project: "validation", agent: "test-agent", reason: "Create log section",
            ops: [.createSection(title: "Changelog", after: "decisions", style: .log, content: "# Changelog\n\n## 2026-12-15 Initial\nFirst.\n")]
        )
        let secRes = applier.apply(secReq)
        try expect(secRes.status == .applied)
        try expect(secRes.createdSections?.count == 1)
        let createdSec = secRes.createdSections![0]
        try expect(createdSec.slug == "changelog" && createdSec.title == "Changelog")
        let readCreated = try store.readSection(project: "validation", section: "changelog")
        try expect(readCreated.style == .log && readCreated.baseVersion == createdSec.baseVersion)

        // 5. delete section WITHOUT base_version is rejected; wrong base_version is stale with error (note nil)
        let delMissingVer = applier.apply(ProposalRequest(
            id: "p_del00001", project: "validation", agent: "test-agent", reason: "Delete without version",
            ops: [.delete(target: .section("changelog"), baseVersion: nil)]
        ))
        try expect(delMissingVer.status == .failed && (delMissingVer.error?.contains("base_version") ?? false))

        let delStaleVer = applier.apply(ProposalRequest(
            id: "p_del00002", project: "validation", agent: "test-agent", reason: "Delete stale version",
            ops: [.delete(target: .section("changelog"), baseVersion: "00000000")]
        ))
        try expect(delStaleVer.status == .stale && delStaleVer.note == nil && delStaleVer.error != nil)

        // 6. reorder_sections rejects unknown slugs and deduplicates repeated slugs
        let badReorder = applier.apply(ProposalRequest(
            id: "p_reo00001", project: "validation", agent: "test-agent", reason: "Unknown slug",
            ops: [.reorderSections(order: ["overview", "does-not-exist"])]
        ))
        try expect(badReorder.status == .failed && (badReorder.error?.contains("does-not-exist") ?? false))

        let dupReorder = applier.apply(ProposalRequest(
            id: "p_reo00002", project: "validation", agent: "test-agent", reason: "Duplicate slug",
            ops: [.reorderSections(order: ["changelog", "changelog", "overview"])]
        ))
        try expect(dupReorder.status == .applied)
        let slugsAfter = try store.loadProjectConfig(slug: "validation").sections.map(\.slug)
        try expect(slugsAfter.filter { $0 == "changelog" }.count == 1 && slugsAfter.first == "changelog")

        // 7. buildContextPack rejects unknown slugs in explicit includeOverride
        var rejectedUnknownInclude = false
        do {
            _ = try store.buildContextPack(project: "validation", includeOverride: ["nonexistent-section"])
        } catch BinderError.invalidOperation(let msg) {
            rejectedUnknownInclude = msg.contains("nonexistent-section")
        }
        try expect(rejectedUnknownInclude, "Expected unknown includeOverride to fail")

        // 8. Sub-second clip timestamps preserve strict newest-first order within same second
        let baseDate = Date(timeIntervalSince1970: 1_797_300_000.100)
        let laterDate = Date(timeIntervalSince1970: 1_797_300_000.750)
        _ = try store.addTextClip(project: "validation", text: "Earlier in second", captured: baseDate, id: "sub00001")
        _ = try store.addTextClip(project: "validation", text: "Later in second", captured: laterDate, id: "sub00002")
        let inboxIDs = try store.listInbox(project: "validation").map(\.id)
        let idxEarlier = inboxIDs.firstIndex(of: "sub00001")!
        let idxLater = inboxIDs.firstIndex(of: "sub00002")!
        try expect(idxLater < idxEarlier, "Expected sub-second newer clip first, got \(inboxIDs)")
    }

    static func testTrustGrantVisibilityAndRevocation() throws {
        var engine = ProposalPolicyEngine(clipBurstLimit: 20, trustDuration: 3600)
        let policies = ProjectPolicies()
        let t0 = Date(timeIntervalSince1970: 1_797_300_000)

        let reqA = ProposalRequest(
            id: "p_ta0001", project: "proj-a", agent: "agent1", reason: "Edit A",
            ops: [.updateSection(section: "overview", baseVersion: "1", content: "x", edits: nil)]
        )
        let reqB = ProposalRequest(
            id: "p_tb0001", project: "proj-b", agent: "agent1", reason: "Create B",
            ops: [.createSection(title: "Notes", after: nil)]
        )

        engine.grantTrust(for: reqA, policy: .ask, now: t0)
        engine.grantTrust(for: reqB, policy: .ask, now: t0)

        try expect(engine.activeTrustGrants(now: t0).count == 2)
        let aGrants = engine.activeTrustGrants(forProject: "proj-a", now: t0)
        try expect(aGrants.count == 1 && aGrants[0].opName == "update_section")
        try expect(engine.evaluate(request: reqA, policies: policies, now: t0) == .autoApply)

        engine.revokeTrust(id: aGrants[0].id)
        try expect(engine.activeTrustGrants(forProject: "proj-a", now: t0).isEmpty)
        try expect(engine.evaluate(request: reqA, policies: policies, now: t0) == .requireReview(.ask))
        try expect(engine.evaluate(request: reqB, policies: policies, now: t0) == .autoApply)

        engine.revokeAllTrust(forProject: "proj-b")
        try expect(engine.activeTrustGrants(now: t0).isEmpty)

        // Expiration pruning
        engine.grantTrust(for: reqA, policy: .ask, now: t0)
        let afterExpiry = t0.addingTimeInterval(3601)
        engine.pruneExpiredTrust(now: afterExpiry)
        try expect(engine.activeTrustGrants(now: afterExpiry).isEmpty)
    }

    static func testContextPackManifestAccuracyHeadingsAndLineTruncation() throws {
        let (tempDir, store) = try makeTempStore()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        _ = try store.createProject(name: "Pack QA")

        let ov = try store.readSection(project: "pack-qa", section: "overview")
        _ = try store.updateSection(
            project: "pack-qa", section: "overview", baseVersion: ov.baseVersion,
            newContent: "# Overview\n\nIntro line.\n\n" + (1...15).map { "- Bullet item \($0) with details about routing and policy." }.joined(separator: "\n")
        )
        let dec = try store.readSection(project: "pack-qa", section: "decisions")
        _ = try store.updateSection(
            project: "pack-qa", section: "decisions", baseVersion: dec.baseVersion,
            newContent: """
            # Decisions

            ## 2026-12-01 First
            Old choice.

            ## 2026-12-02 Second
            Middle choice.

            ## 2026-12-03 Third
            Newest choice.
            """
        )

        // 1. Redundant leading `# Overview` stripped; totalTokens consistent whether included or skipped.
        let fullPack = try store.buildContextPack(project: "pack-qa", budgetOverride: 8000, includeOverride: ["overview", "decisions(last 1)"])
        try expect(!fullPack.markdown.contains("\n# Overview\n"), "Redundant leading H1 should be stripped")
        try expect(fullPack.markdown.contains("Intro line."))

        let decEntry = fullPack.manifest.first { $0.slug == "decisions" }!
        try expect(decEntry.status == .included)
        try expect(decEntry.includedTokens < decEntry.totalTokens, "Sliced log should report included < total (\(decEntry.includedTokens)/\(decEntry.totalTokens))")
        try expect(decEntry.note == "last 1 of 3 entries")
        try expect(fullPack.markdown.contains("last 1 of 3 entries"))

        let refIncluded = try store.buildContextPack(project: "pack-qa", includeOverride: ["references"]).manifest.first { $0.slug == "references" }!
        let refSkipped = fullPack.manifest.first { $0.slug == "references" }!
        try expect(refIncluded.totalTokens == refSkipped.totalTokens, "Denominator must match included vs skipped (\(refIncluded.totalTokens) vs \(refSkipped.totalTokens))")

        // 2. Line-level fallback keeps partial bullet lines instead of dropping the whole unbroken list.
        let tightPack = try store.buildContextPack(project: "pack-qa", budgetOverride: 220, includeOverride: ["overview"])
        try expect(tightPack.usedTokens <= 220)
        try expect(tightPack.markdown.contains("Bullet item 1"), "Expected line-level fallback to include early bullets")
        try expect(!tightPack.markdown.contains("Bullet item 15"))
    }

    static func testSearchFiledClipDeduplicationAndIncludeArchive() throws {
        let (tempDir, store) = try makeTempStore()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        _ = try store.createProject(name: "Search Dedup")

        let (filedClip, _) = try store.addTextClip(project: "search-dedup", text: "Unique phrase ALPHA_FILED_777", id: "fc000001")
        _ = try store.fileClip(project: "search-dedup", clipID: filedClip.id, intoSection: "overview")

        let (archClip, _) = try store.addTextClip(project: "search-dedup", text: "Unique phrase BETA_ARCHIVE_888", id: "ac000002")
        _ = try store.archiveClips(project: "search-dedup", clipIDs: [archClip.id])

        // 1. Direct-file fallback scan
        let fallbackFiled = try store.search(query: "ALPHA_FILED_777", project: "search-dedup")
        try expect(fallbackFiled.count == 1 && fallbackFiled[0].kind == "section", "Expected deduplicated section hit, got \(fallbackFiled)")
        try expect(try store.search(query: "BETA_ARCHIVE_888", project: "search-dedup", includeArchive: true).count == 1)
        try expect(try store.search(query: "BETA_ARCHIVE_888", project: "search-dedup", includeArchive: false).isEmpty)

        // 2. SQLite FTS5 index
        let idx = SQLiteSearchIndex(dbURL: store.indexSQLiteURL)
        try idx.rebuild(from: store)

        let ftsFiled = try store.search(query: "ALPHA_FILED_777", project: "search-dedup")
        try expect(ftsFiled.count == 1 && ftsFiled[0].kind == "section", "Expected deduplicated FTS section hit, got \(ftsFiled)")
        try expect(try store.search(query: "BETA_ARCHIVE_888", project: "search-dedup", includeArchive: true).count == 1)
        try expect(try store.search(query: "BETA_ARCHIVE_888", project: "search-dedup", includeArchive: false).isEmpty)
    }

    static func testCleanContextRemovalPreservesExternalFiles() throws {
        let (tempDir, store) = try makeTempStore()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let git = GitRepository(rootURL: tempDir)
        let applier = ProposalApplier(store: store, git: git)

        let (_, _, projectPaths) = try store.createProject(name: "Removal QA")
        try git.commit(paths: projectPaths, actor: "user", reason: "Init")

        // Create external original files outside ~/Binder/
        let externalDir = tempDir.appendingPathComponent("_external", isDirectory: true)
        try FileManager.default.createDirectory(at: externalDir, withIntermediateDirectories: true)
        let origCSV = externalDir.appendingPathComponent("Agreements.csv")
        try Data("client,tier\nacme,pro\n".utf8).write(to: origCSV)
        let origLinked = externalDir.appendingPathComponent("LargeAsset.bin")
        try Data("external-linked-bytes".utf8).write(to: origLinked)

        // 1. Add managed file clip, file into architecture alongside prose, then removeProjectFile.
        let arch0 = try store.readSection(project: "removal-qa", section: "architecture")
        _ = try store.updateSection(
            project: "removal-qa", section: "architecture", baseVersion: arch0.baseVersion,
            newContent: "# Architecture\n\nKeep this prose intact.\n"
        )
        let (csvClip, csvPaths) = try store.addFileClip(project: "removal-qa", sourceFileURL: origCSV, note: "Pricing sheet", id: "csv00001")
        let filedPaths = try store.fileClip(project: "removal-qa", clipID: csvClip.id, intoSection: "architecture")
        try git.commit(paths: Array(Set(csvPaths + filedPaths)), actor: "user", reason: "Attach and file CSV")

        let managedCopyURL = store.filesURL(for: "removal-qa").appendingPathComponent("csv00001-Agreements.csv")
        try expect(FileManager.default.fileExists(atPath: managedCopyURL.path))
        let archBefore = try store.readSection(project: "removal-qa", section: "architecture")
        try expect(archBefore.content.contains("<!-- clip:csv00001 -->") && archBefore.content.contains("Agreements.csv"))

        let removedPaths = try store.removeProjectFile(project: "removal-qa", fileURL: managedCopyURL)
        try expect(removedPaths.count >= 3)
        try expect(FileManager.default.fileExists(atPath: origCSV.path), "Original external file must NEVER be deleted")
        try expect(!FileManager.default.fileExists(atPath: managedCopyURL.path), "Binder's internal copy should be removed")
        try expect(try store.listArchive(project: "removal-qa").isEmpty, "Clip record should be removed from archive")

        let archAfter = try store.readSection(project: "removal-qa", section: "architecture")
        try expect(archAfter.content.contains("Keep this prose intact."))
        try expect(!archAfter.content.contains("csv00001") && !archAfter.content.contains("Agreements.csv") && !archAfter.content.contains("Pricing sheet"))

        // 2. Refuses removing a path outside files/
        var refusedOutside = false
        do {
            _ = try store.removeProjectFile(project: "removal-qa", fileURL: origCSV)
        } catch BinderError.invalidOperation {
            refusedOutside = true
        }
        try expect(refusedOutside && FileManager.default.fileExists(atPath: origCSV.path))

        // 3. Deleting an external-linked (>50 MB style) file clip must NEVER delete the external file.
        let linkedClip = Clip(
            id: "ext00001", sourceApp: "Finder", sourceTitle: "LargeAsset.bin",
            kind: .file, file: origLinked.path, tokens: 0, body: "Attached file: LargeAsset.bin\n"
        )
        let linkedDest = store.inboxURL(for: "removal-qa").appendingPathComponent(linkedClip.filename)
        try BinderUtilities.writeAtomically(Data(try linkedClip.serialize().utf8), to: linkedDest)
        _ = try store.fileClip(project: "removal-qa", clipID: "ext00001", intoSection: "architecture")
        _ = try store.deleteClip(project: "removal-qa", clipID: "ext00001")
        try expect(FileManager.default.fileExists(atPath: origLinked.path), "External linked file must NEVER be deleted")
        try expect(!(try store.readSection(project: "removal-qa", section: "architecture").content.contains("LargeAsset.bin")))

        // 4. ProposalApplier delete clip:<id> cleans managed copy + section link atomically in git.
        let (csvClip2, csv2Paths) = try store.addFileClip(project: "removal-qa", sourceFileURL: origCSV, id: "csv00002")
        let filed2 = try store.fileClip(project: "removal-qa", clipID: csvClip2.id, intoSection: "overview")
        try git.commit(paths: Array(Set(csv2Paths + filed2)), actor: "user", reason: "Attach second CSV")
        let managedCopy2 = store.filesURL(for: "removal-qa").appendingPathComponent("csv00002-Agreements.csv")
        try expect(FileManager.default.fileExists(atPath: managedCopy2.path))

        let delRes = applier.apply(ProposalRequest(
            id: "p_rmfile1", project: "removal-qa", agent: "test-agent", reason: "Remove CSV from Binder",
            ops: [.delete(target: .clip("csv00002"), baseVersion: nil)]
        ))
        try expect(delRes.status == .applied)
        try expect(FileManager.default.fileExists(atPath: origCSV.path))
        try expect(!FileManager.default.fileExists(atPath: managedCopy2.path))
        try expect(!(try store.readSection(project: "removal-qa", section: "overview").content.contains("csv00002")))

        // 5. restoreClipToInbox moves archived clip back to inbox
        let (txtClip, _) = try store.addTextClip(project: "removal-qa", text: "Archive and restore me", id: "res00001")
        _ = try store.archiveClips(project: "removal-qa", clipIDs: [txtClip.id])
        try expect(try store.listInbox(project: "removal-qa").isEmpty)
        _ = try store.restoreClipToInbox(project: "removal-qa", clipID: txtClip.id)
        try expect(try store.listInbox(project: "removal-qa").map(\.id) == [txtClip.id])
        try expect(try store.listArchive(project: "removal-qa").isEmpty)
    }
}
