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
            ("Project creation and project.yaml round-trip", testProjectCreationAndYAMLConfigRoundTrip),
            ("Auto-detect project from working directory via repo field", testDetectProjectFromWorkingDirectory),
            ("Clip frontmatter round-trip, inbox sorting, and filing into section", testClipFrontmatterRoundTripAndFiling),
            ("Section base_version optimistic concurrency and search-replace edits", testSectionOptimisticConcurrencyAndEdits),
            ("Log-style slicing and token-budgeted context pack with manifest", testLogSectionSlicingAndContextPackBudgeting),
            ("Context pack limits include oversized metadata", testPackLimits),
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
            ("Path traversal rejection, malformed file tolerance, ambiguous edit, and token cache", testSecurityResilienceAndPolish)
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

        // 2. Build SQLite FTS5 index (WAL mode) and search read-only
        let index = SQLiteSearchIndex(dbURL: store.indexSQLiteURL)
        try index.rebuild(from: store)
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
}
