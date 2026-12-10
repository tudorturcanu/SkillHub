import XCTest
#if canImport(SkillKitLib)
@testable import SkillKitLib
#else
@testable import SkillKit
#endif

/// `SkillUpdater.apply` rewrites a user's file with upstream content, so every guard
/// that stops a stale or unsafe review is pinned here, along with the rollback path.
@MainActor
final class SkillUpdaterTests: XCTestCase {

    private var root: URL!
    /// Files the stores write under Application Support for paths in `root`; removed in tearDown.
    private var storeFiles: [URL] = []

    private let installedText = "---\nname: pdf\ndescription: Work with PDFs\n---\nStep one\nStep two\nStep three\nStep four\nStep five\n"
    private let upstreamText = "---\nname: pdf-tools\ndescription: Merge and split PDFs\n---\nStep one\nStep two, improved\nStep three\nStep four\nStep five\n"

    override func setUpWithError() throws {
        try super.setUpWithError()
        root = FileManager.default.temporaryDirectory.appendingPathComponent("SkillUpdater-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        for url in storeFiles { try? FileManager.default.removeItem(at: url) }
        if let root { try? FileManager.default.removeItem(at: root) }
        try super.tearDownWithError()
    }

    // MARK: - Helpers

    private func revision(_ content: String, commit: String) -> SkillSourceRevision {
        SkillSourceRevision(source: "acme/skills", branch: "main", path: "pdf/SKILL.md", revision: commit, content: content)
    }

    private var installed: SkillSourceRevision { revision(installedText, commit: "1111111111aaaa") }
    private var upstream: SkillSourceRevision { revision(upstreamText, commit: "2222222222bbbb") }

    /// Writes `content` at `relativePath`, records `installed` as its tracked source, and
    /// registers the store and history files for cleanup.
    private func makeInstalledSkill(at relativePath: String = "pdf/SKILL.md", content: String? = nil) throws -> Skill {
        let file = root.appendingPathComponent(relativePath)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try (content ?? installedText).write(to: file, atomically: true, encoding: .utf8)
        trackStoreFiles(for: file.path)
        try SkillSourceStore.save(installed, for: file.path)
        return makeSkill(at: file.path)
    }

    private func makeSkill(at path: String) -> Skill {
        let parsed = FrontmatterParser.parse(installedText)
        return Skill(
            filePath: path, toolSource: .claude, isDirectory: false, name: parsed.name,
            skillDescription: parsed.description, content: parsed.content, frontmatter: parsed.frontmatter,
            fileModifiedDate: .distantPast, fileSize: 1, isGlobal: true, resolvedPath: path, kind: .skill
        )
    }

    private func trackStoreFiles(for path: String) {
        storeFiles.append(SkillSourceStore.storageURL(for: path))
        let history = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("SkillKit/VersionHistory", isDirectory: true)
            .appendingPathComponent(SkillVersionHistory.historyFileName(for: path))
        storeFiles.append(history)
    }

    private func read(_ path: String) throws -> String {
        try String(contentsOfFile: path, encoding: .utf8)
    }

    private func assertStaleReview(_ expression: @autoclosure () throws -> Void, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try expression(), file: file, line: line) { error in
            guard case SkillUpdater.UpdateError.staleReview = error else {
                return XCTFail("Expected staleReview, got \(error)", file: file, line: line)
            }
        }
    }

    // MARK: - Applying

    func testApplyWritesContentUpdatesIndexAndAdvancesTrackedSource() throws {
        let skill = try makeInstalledSkill()
        let proposal = SkillUpdateProposal(filePath: skill.filePath, installed: installed, upstream: upstream, local: installedText)

        try SkillUpdater.apply(proposal, resolvedContent: upstreamText, to: skill)

        XCTAssertEqual(try read(skill.filePath), upstreamText)
        XCTAssertEqual(skill.name, "pdf-tools")
        XCTAssertEqual(skill.skillDescription, "Merge and split PDFs")
        XCTAssertTrue(skill.content.contains("Step two, improved"))
        XCTAssertEqual(skill.fileSize, upstreamText.utf8.count)
        XCTAssertGreaterThan(skill.fileModifiedDate, .distantPast)
        XCTAssertEqual(try SkillSourceStore.load(for: skill.filePath), upstream)
    }

    func testApplyRecordsARollbackSnapshotOfThePreUpdateFile() throws {
        let skill = try makeInstalledSkill()
        let proposal = SkillUpdateProposal(filePath: skill.filePath, installed: installed, upstream: upstream, local: installedText)

        try SkillUpdater.apply(proposal, resolvedContent: upstreamText, to: skill)

        let snapshot = try XCTUnwrap(SkillVersionHistory.snapshots(for: skill).first)
        XCTAssertEqual(snapshot.content, installedText)
        XCTAssertEqual(snapshot.sourceRevision, installed, "the snapshot must remember the pre-update source")
        XCTAssertTrue(snapshot.reason.contains("22222222"), snapshot.reason)
    }

    func testRestoringTheSnapshotRollsBackFileAndTrackedSource() throws {
        let skill = try makeInstalledSkill()
        let proposal = SkillUpdateProposal(filePath: skill.filePath, installed: installed, upstream: upstream, local: installedText)
        try SkillUpdater.apply(proposal, resolvedContent: upstreamText, to: skill)

        let snapshot = try XCTUnwrap(SkillVersionHistory.snapshots(for: skill).first)
        try SkillVersionHistory.restore(snapshot, to: skill)

        XCTAssertEqual(try read(skill.filePath), installedText)
        XCTAssertEqual(skill.name, "pdf")
        XCTAssertEqual(try SkillSourceStore.load(for: skill.filePath), installed)
    }

    func testLocalEditsSurviveWhenTheMergedResultIsApplied() throws {
        let local = installedText + "My own note\n"
        let skill = try makeInstalledSkill(content: local)
        let proposal = SkillUpdateProposal(filePath: skill.filePath, installed: installed, upstream: upstream, local: local)

        XCTAssertTrue(proposal.hasLocalEdits)
        let merged = try XCTUnwrap(proposal.merged, "non-overlapping edits should merge cleanly")
        XCTAssertTrue(merged.contains("Step two, improved"))
        XCTAssertTrue(merged.contains("My own note"))

        try SkillUpdater.apply(proposal, resolvedContent: merged, to: skill)

        XCTAssertEqual(try read(skill.filePath), merged)
        XCTAssertEqual(try XCTUnwrap(SkillVersionHistory.snapshots(for: skill).first).content, local)
    }

    func testApplyWritesThroughASymlinkWithoutReplacingIt() throws {
        let skill = try makeInstalledSkill()
        let link = root.appendingPathComponent("linked/SKILL.md")
        try FileManager.default.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: skill.filePath)
        trackStoreFiles(for: link.path)
        try SkillSourceStore.save(installed, for: link.path)
        let linkedSkill = makeSkill(at: link.path)
        let proposal = SkillUpdateProposal(filePath: link.path, installed: installed, upstream: upstream, local: installedText)

        try SkillUpdater.apply(proposal, resolvedContent: upstreamText, to: linkedSkill)

        let type = try FileManager.default.attributesOfItem(atPath: link.path)[.type] as? FileAttributeType
        XCTAssertEqual(type, .typeSymbolicLink, "an atomic write must not replace the link with a copy")
        XCTAssertEqual(try read(skill.filePath), upstreamText)
    }

    // MARK: - Refusals leave everything untouched

    func testRefusesWhenTheFileChangedAfterReview() throws {
        let skill = try makeInstalledSkill()
        let proposal = SkillUpdateProposal(filePath: skill.filePath, installed: installed, upstream: upstream, local: installedText)
        let editedMeanwhile = installedText + "Edited in another editor\n"
        try editedMeanwhile.write(toFile: skill.filePath, atomically: true, encoding: .utf8)

        assertStaleReview(try SkillUpdater.apply(proposal, resolvedContent: upstreamText, to: skill))

        XCTAssertEqual(try read(skill.filePath), editedMeanwhile)
        XCTAssertEqual(try SkillSourceStore.load(for: skill.filePath), installed)
        XCTAssertTrue(SkillVersionHistory.snapshots(for: skill).isEmpty, "no snapshot for an update that never happened")
    }

    func testRefusesWhenTheTrackedSourceChangedAfterReview() throws {
        let skill = try makeInstalledSkill()
        let proposal = SkillUpdateProposal(filePath: skill.filePath, installed: installed, upstream: upstream, local: installedText)
        let otherBaseline = revision(installedText, commit: "3333333333cccc")
        try SkillSourceStore.save(otherBaseline, for: skill.filePath)

        assertStaleReview(try SkillUpdater.apply(proposal, resolvedContent: upstreamText, to: skill))

        XCTAssertEqual(try read(skill.filePath), installedText)
        XCTAssertEqual(try SkillSourceStore.load(for: skill.filePath), otherBaseline)
    }

    func testRefusesWhenTheSkillHasNoTrackedSource() throws {
        let skill = try makeInstalledSkill()
        try FileManager.default.removeItem(at: SkillSourceStore.storageURL(for: skill.filePath))
        let proposal = SkillUpdateProposal(filePath: skill.filePath, installed: installed, upstream: upstream, local: installedText)

        assertStaleReview(try SkillUpdater.apply(proposal, resolvedContent: upstreamText, to: skill))
        XCTAssertEqual(try read(skill.filePath), installedText)
    }

    func testRefusesAProposalReviewedForADifferentFile() throws {
        let skill = try makeInstalledSkill()
        let other = try makeInstalledSkill(at: "other/SKILL.md")
        let proposal = SkillUpdateProposal(filePath: other.filePath, installed: installed, upstream: upstream, local: installedText)

        assertStaleReview(try SkillUpdater.apply(proposal, resolvedContent: upstreamText, to: skill))
        XCTAssertEqual(try read(skill.filePath), installedText)
        XCTAssertEqual(try read(other.filePath), installedText)
    }

    func testRefusesReadOnlyPluginSkills() throws {
        let skill = try makeInstalledSkill(at: ".claude/plugins/acme/skills/pdf/SKILL.md")
        XCTAssertTrue(skill.isReadOnly)
        let proposal = SkillUpdateProposal(filePath: skill.filePath, installed: installed, upstream: upstream, local: installedText)

        assertStaleReview(try SkillUpdater.apply(proposal, resolvedContent: upstreamText, to: skill))
        XCTAssertEqual(try read(skill.filePath), installedText)
        XCTAssertTrue(SkillVersionHistory.snapshots(for: skill).isEmpty)
    }

    // MARK: - Proposal

    func testProposalWhoseLocalTextAlreadyMatchesUpstreamOnlyAdvancesTheBaseline() {
        let proposal = SkillUpdateProposal(filePath: "/x/SKILL.md", installed: installed, upstream: upstream, local: upstreamText)
        XCTAssertEqual(proposal.merged, upstreamText)
    }

    func testProposalWithoutLocalEditsMergesToUpstream() {
        let proposal = SkillUpdateProposal(filePath: "/x/SKILL.md", installed: installed, upstream: upstream, local: installedText)
        XCTAssertFalse(proposal.hasLocalEdits)
        XCTAssertEqual(proposal.merged, upstreamText)
    }
}
