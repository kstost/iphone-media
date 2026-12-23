import XCTest
@testable import MediaCore

@MainActor
final class WorkflowTests: XCTestCase {

    // MARK: copy

    func testCopyCommitsAllWithV2AndNeverDeletes() async throws {
        let s = Scenario()
        let code = await s.app.run(s.options("copy"))
        XCTAssertEqual(code, .success, s.output.all)
        XCTAssertEqual(s.session.totalDeleteRequests, 0)
        let run = try XCTUnwrap(s.runIDs.first)
        let store = try s.store(run)
        XCTAssertEqual(store.manifest.records.count, 5)
        for r in store.manifest.records {
            XCTAssertEqual(r.state, .committed)
            XCTAssertEqual(r.verificationLevel, .v2)
            let url = s.root.appendingPathComponent(r.relativePath!)
            XCTAssertEqual(try Data(contentsOf: url).count, Int(r.expectedBytes!))
        }
        // Live Photo 두 파일은 같은 그룹 디렉터리에 있다.
        let live = store.manifest.records.filter { $0.sourceName.hasPrefix("IMG_0001") }
        XCTAssertEqual(Set(live.map { ($0.relativePath! as NSString).deletingLastPathComponent }).count, 1)
        // staging은 정리되었다.
        let staging = s.root.appendingPathComponent(".iphone-media/staging/\(run)")
        XCTAssertEqual((try? FileManager.default.contentsOfDirectory(atPath: staging.path))?.count ?? 0, 0)
    }

    func testSecondCopyAcceptsIdenticalExistingFiles() async throws {
        let s = Scenario()
        _ = await s.app.run(s.options("copy"))
        let app2 = MediaApp(provider: s.provider, confirmer: s.confirmer, output: s.output, cancel: s.cancel)
        app2.timeZone = TimeZone(identifier: "UTC")!
        let code = await app2.run(s.options("copy"))
        XCTAssertEqual(code, .success, s.output.all)
        XCTAssertEqual(s.runIDs.count, 2)
    }

    func testConflictingExistingFileIsNotOverwritten() async throws {
        let s = Scenario()
        _ = await s.app.run(s.options("copy"))
        let store = try s.store(s.runIDs[0])
        let target = s.root.appendingPathComponent(store.manifest.records[0].relativePath!)
        try Data("different".utf8).write(to: target)
        let app2 = MediaApp(provider: s.provider, confirmer: s.confirmer, output: s.output, cancel: s.cancel)
        app2.timeZone = TimeZone(identifier: "UTC")!
        let code = await app2.run(s.options("copy"))
        XCTAssertEqual(code, .transfer)
        XCTAssertEqual(try Data(contentsOf: target), Data("different".utf8), "기존 파일을 덮어쓰지 않는다")
    }

    func testCorruptDownloadRetriesThenFails() async throws {
        let s = Scenario()
        s.session.files[2].size = 2999 // 장치 보고 크기와 실제가 다름 → 크기 불일치
        let code = await s.app.run(s.options("copy"))
        XCTAssertEqual(code, .transfer)
        let store = try s.store(s.runIDs[0])
        let failed = store.manifest.records.filter { $0.state == .copyFailed }
        XCTAssertEqual(failed.count, 1)
        XCTAssertEqual(failed[0].attempts, 3, "최초 1회 + 재시도 2회")
        XCTAssertTrue(failed[0].lastError!.contains("Size mismatch"), failed[0].lastError!)
        // 실패한 임시 파일은 격리된다.
        let q = s.root.appendingPathComponent(".iphone-media/quarantine/\(s.runIDs[0])")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: q.path).count, 3)
    }

    func testDisconnectAbortsRun() async throws {
        let s = Scenario()
        s.session.isConnected = false
        let code = await s.app.run(s.options("copy"))
        XCTAssertEqual(code, .device)
    }

    // MARK: move

    func testMoveHappyPathDeletesVerifiedGroupsOneByOne() async throws {
        let s = Scenario()
        let code = await s.app.run(s.options("move"))
        XCTAssertEqual(code, .success, s.output.all)
        XCTAssertEqual(s.session.deleteCalls.count, 3, "그룹 단위 순차 삭제")
        XCTAssertEqual(s.session.deleteCalls.map(\.count).sorted(), [1, 2, 2])
        let store = try s.store(s.runIDs[0])
        XCTAssertTrue(store.manifest.records.allSatisfy { $0.state == .deleted })
        XCTAssertTrue(store.manifest.records.allSatisfy { $0.verificationLevel == .v3 })
        XCTAssertEqual(store.manifest.approvals.count, 1)
        XCTAssertEqual(store.manifest.approvals[0].confirmationPhrase, "DELETE 5 \(s.device.shortID)")
        // 백업은 그대로 남아 있다.
        for r in store.manifest.records {
            XCTAssertTrue(FileManager.default.fileExists(atPath: s.root.appendingPathComponent(r.relativePath!).path))
        }
    }

    func testMoveV3ViaRedownloadWhenRangeReadUnsupported() async throws {
        let s = Scenario()
        s.session.rangeReadSupported = false
        let code = await s.app.run(s.options("move"))
        XCTAssertEqual(code, .success, s.output.all)
        XCTAssertEqual(s.session.downloadCount, 10, "복사 5회 + 검증용 재다운로드 5회")
        XCTAssertEqual(s.session.deleteCalls.count, 3)
    }

    func testMoveWithWrongConfirmationDeletesNothing() async throws {
        let s = Scenario()
        s.confirmer.autoApprove = false
        s.confirmer.answer = "DELETE 5 XXXX"
        let code = await s.app.run(s.options("move"))
        XCTAssertEqual(code, .deletion)
        XCTAssertEqual(s.session.totalDeleteRequests, 0)
        XCTAssertTrue(s.output.all.contains("did not approve"), s.output.all)
        let store = try s.store(s.runIDs[0])
        XCTAssertTrue(store.manifest.records.allSatisfy { $0.state == .committed })
    }

    func testMoveNonInteractiveDeletesNothing() async throws {
        let s = Scenario()
        s.confirmer.isInteractive = false
        let code = await s.app.run(s.options("move"))
        XCTAssertEqual(code, .deletion)
        XCTAssertEqual(s.session.totalDeleteRequests, 0)
        XCTAssertTrue(s.output.all.contains("non-interactive"), s.output.all)
        XCTAssertTrue(s.confirmer.prompts.isEmpty)
    }

    func testMoveWithAnyCopyFailureDeletesNothing() async throws {
        let s = Scenario()
        s.session.corruptDownloads = []
        s.session.files[0].size = 1 // 한 파일만 실패
        let code = await s.app.run(s.options("move"))
        XCTAssertEqual(code, .transfer)
        XCTAssertEqual(s.session.totalDeleteRequests, 0, "하나라도 실패하면 MVP는 모든 삭제를 중지")
    }

    func testSourceMismatchAtV3StopsAllDeletion() async throws {
        let s = Scenario()
        // 복사 후 소스 내용이 달라진 상황(다운로드는 정상, 범위 읽기 결과가 다름)
        s.session.corruptDownloads = []
        let original = s.session.contents
        var changed = original
        changed["s1#1"]![10] ^= 0x01
        let engineSession = s.session
        // 첫 그룹(Live Photo)의 범위 읽기 시점에 내용이 바뀌도록 복사 직후 교체
        s.confirmer.autoApprove = true
        let swapper = ContentSwapper(session: engineSession, newContents: changed)
        s.confirmer.onAsk = { swapper.swap() }
        let code = await s.app.run(s.options("move"))
        XCTAssertEqual(code, .deletion)
        XCTAssertEqual(s.session.totalDeleteRequests, 0)
        XCTAssertTrue(s.output.all.contains("Source range-read hash differs from backup"), s.output.all)
        let store = try s.store(s.runIDs[0])
        XCTAssertFalse(store.manifest.records.contains { $0.state == .deleted })
    }

    func testCorruptedBackupBeforeDeletionBlocks() async throws {
        let s = Scenario()
        s.confirmer.onAsk = {
            // 승인 직후, 삭제 전에 백업 파일이 훼손됨
            let store = try! ManifestStore.open(root: s.root, runID: s.runIDs[0])
            for r in store.manifest.records {
                let u = s.root.appendingPathComponent(r.relativePath!)
                var d = try! Data(contentsOf: u)
                d[0] ^= 0xff
                try! d.write(to: u)
            }
        }
        let code = await s.app.run(s.options("move"))
        XCTAssertEqual(code, .deletion)
        XCTAssertEqual(s.session.totalDeleteRequests, 0)
        XCTAssertTrue(s.output.all.contains("backup file hash does not match the record"), s.output.all)
    }

    func testPartialDeleteStopsSubsequentGroups() async throws {
        let s = Scenario()
        s.session.deleteBehavior = { handles in
            if handles.count == 2 {
                // 그룹 안 일부만 성공, 일부는 결과 누락
                return DeleteOutcome(succeeded: [handles[0]])
            }
            return DeleteOutcome(succeeded: Set(handles))
        }
        let code = await s.app.run(s.options("move"))
        XCTAssertEqual(code, .deletion)
        let store = try s.store(s.runIDs[0])
        let states = store.manifest.records.map(\.state)
        XCTAssertTrue(states.contains(.deleteUnknown))
        // 첫 그룹(Live Photo, 2개)에서 멈춰야 하므로 이후 그룹 요청 없음
        XCTAssertEqual(s.session.deleteCalls.count, 1)
        XCTAssertEqual(states.filter { $0 == .committed }.count, 3)
    }

    func testDeleteFailureIsRecorded() async throws {
        let s = Scenario()
        s.session.deleteBehavior = { handles in DeleteOutcome(failed: Dictionary(uniqueKeysWithValues: handles.map { ($0, "locked") })) }
        let code = await s.app.run(s.options("move"))
        XCTAssertEqual(code, .deletion)
        let store = try s.store(s.runIDs[0])
        XCTAssertEqual(store.manifest.records.filter { $0.state == .deleteFailed }.count, 2)
        XCTAssertEqual(s.session.deleteCalls.count, 1)
    }

    func testUnrelatedLateAdditionDoesNotBlockDeletion() async throws {
        let s = Scenario()
        s.confirmer.onAsk = {
            s.session.addLate(SourceFile(handle: "s1#99", name: "IMG_0500.JPG", folderPath: ["DCIM", "100APPLE"], size: 10,
                                         creationDate: Date(timeIntervalSince1970: 1_790_000_000)), data: Data(count: 10))
        }
        let code = await s.app.run(s.options("move"))
        XCTAssertEqual(code, .success, s.output.all)
        XCTAssertEqual(s.session.deleteCalls.count, 3)
        XCTAssertFalse(s.session.deleteCalls.flatMap { $0 }.contains("s1#99"), "계획에 없던 항목은 지우지 않는다")
    }

    func testLateRelatedFileBlocksOnlyThatGroup() async throws {
        let s = Scenario()
        // 승인 이후 Live Photo 그룹에 관련 파일(AAE)이 늦게 도착
        s.confirmer.onAsk = {
            s.session.addLate(SourceFile(handle: "s1#98", name: "IMG_O0001.AAE", folderPath: ["DCIM", "100APPLE"], size: 50,
                                         creationDate: Date(timeIntervalSince1970: 1_780_000_000), groupUUID: "LIVE-1"), data: Data(count: 50))
        }
        let code = await s.app.run(s.options("move"))
        XCTAssertEqual(code, .success, s.output.all)
        let deleted = Set(s.session.deleteCalls.flatMap { $0 })
        XCTAssertFalse(deleted.contains("s1#1"))
        XCTAssertFalse(deleted.contains("s1#2"))
        XCTAssertTrue(deleted.contains("s1#3"))
        XCTAssertTrue(deleted.contains("s1#4"))
        XCTAssertTrue(s.output.all.contains("Group composition changed"), s.output.all)
    }

    func testRelatedFileMissingFromSnapshotIsCaughtBeforeDeletion() async throws {
        let s = Scenario()
        // 복사가 끝난 뒤 JPG 그룹에 관련 파일(AAE)이 늦게 도착 — 삭제 후보 평가에서 그 그룹만 차단되어야 한다
        let late = SourceFile(handle: "s1#97", name: "IMG_0002.AAE", folderPath: ["DCIM", "100APPLE"], size: 40,
                              creationDate: Date(timeIntervalSince1970: 1_780_100_000), sidecarHandles: [])
        var jpg = s.session.files[2]
        jpg.sidecarHandles = ["s1#97"]
        let copyHook = s.session
        copyHook.afterDownloads = 5 // 5개 복사 직후
        copyHook.onAfterDownloads = {
            copyHook.files[2] = jpg
            copyHook.addLate(late, data: Data(count: 40))
        }
        let code = await s.app.run(s.options("move"))
        XCTAssertEqual(code, .success, s.output.all)
        XCTAssertFalse(s.session.deleteCalls.flatMap { $0 }.contains("s1#3"))
        XCTAssertEqual(s.session.deleteCalls.count, 2)
    }

    func testDeviceLockedDuringDeletionStops() async throws {
        let s = Scenario()
        s.confirmer.onAsk = { s.session.isAccessRestricted = true }
        let code = await s.app.run(s.options("move"))
        XCTAssertEqual(code, .deletion)
        XCTAssertEqual(s.session.totalDeleteRequests, 0)
        XCTAssertTrue(s.output.all.contains("locked"), s.output.all)
    }

    func testNoDeleteCapabilityOrControlAuthorizationBlocks() async throws {
        let s = Scenario()
        s.session.canDeleteFiles = false
        let code1 = await s.app.run(s.options("move"))
        XCTAssertEqual(code1, .deletion)
        XCTAssertEqual(s.session.totalDeleteRequests, 0)

        let s2 = Scenario()
        s2.provider.controlAuth = .denied
        let code2 = await s2.app.run(s2.options("move"))
        XCTAssertEqual(code2, .deletion)
        XCTAssertEqual(s2.session.totalDeleteRequests, 0)
    }

    func testRenamedByDeviceIsCopiedButNotDeleted() async throws {
        let s = Scenario()
        s.session.renameOnDownload["s1#3"] = "IMG_0002.JPEG"
        let code = await s.app.run(s.options("move"))
        XCTAssertEqual(code, .success, s.output.all)
        let store = try s.store(s.runIDs[0])
        let r = store.manifest.records.first { $0.sourceName == "IMG_0002.JPG" }!
        XCTAssertTrue(r.renamedByDevice)
        XCTAssertEqual(r.state, .committed)
        XCTAssertTrue(r.relativePath!.hasSuffix("IMG_0002.JPEG"))
        XCTAssertFalse(s.session.deleteCalls.flatMap { $0 }.contains("s1#3"))
    }

    func testStemOnlyGroupsAreCopiedButNotDeleted() async throws {
        let s = Scenario()
        s.session.files[0].groupUUID = nil
        s.session.files[1].groupUUID = nil
        let code = await s.app.run(s.options("move"))
        XCTAssertEqual(code, .success, s.output.all)
        let deleted = Set(s.session.deleteCalls.flatMap { $0 })
        XCTAssertFalse(deleted.contains("s1#1"))
        XCTAssertFalse(deleted.contains("s1#2"))
        XCTAssertTrue(deleted.contains("s1#3"))
    }

    func testCancellationBeforeDeletion() async throws {
        let s = Scenario()
        s.confirmer.onAsk = { s.cancel.cancel() }
        let code = await s.app.run(s.options("move"))
        XCTAssertEqual(code, .interrupted)
        XCTAssertEqual(s.session.totalDeleteRequests, 0)
    }

    func testMoveWithSizeFilterOnlyTouchesSelectedGroups() async throws {
        let s = Scenario()
        var o = s.options("move")
        o.filter.maxBytes = 15_000 // Live Photo 그룹(5000+9000)만
        let code = await s.app.run(o)
        XCTAssertEqual(code, .success, s.output.all)
        let store = try s.store(s.runIDs[0])
        XCTAssertEqual(Set(store.manifest.records.map(\.sourceName)), ["IMG_0001.HEIC", "IMG_0001.MOV"])
        XCTAssertEqual(Set(s.session.deleteCalls.flatMap { $0 }), ["s1#1", "s1#2"])
    }

    func testAutoDeleteWithMatchingDeviceIDNeedsNoPrompt() async throws {
        let s = Scenario()
        s.confirmer.isInteractive = false
        var o = s.options("move")
        o.autoDeleteDeviceID = s.device.shortID
        let code = await s.app.run(o)
        XCTAssertEqual(code, .success, s.output.all)
        XCTAssertTrue(s.confirmer.prompts.isEmpty)
        XCTAssertEqual(s.session.deleteCalls.count, 3)
        XCTAssertTrue(try s.store(s.runIDs[0]).manifest.records.allSatisfy { $0.state == .deleted && $0.verificationLevel == .v3 })
    }

    func testAutoDeleteWithWrongDeviceIDDeletesNothing() async throws {
        let s = Scenario()
        var o = s.options("move")
        o.autoDeleteDeviceID = s.device.shortID == "0000" ? "1111" : "0000"
        let code = await s.app.run(o)
        XCTAssertEqual(code, .deletion)
        XCTAssertEqual(s.session.totalDeleteRequests, 0)
    }

    func testAutoDeleteStillBlocksOnSourceMismatch() async throws {
        let s = Scenario()
        var changed = s.session.contents
        changed["s1#1"]![10] ^= 0x01
        let swapper = ContentSwapper(session: s.session, newContents: changed)
        // 자동 삭제에는 프롬프트가 없으므로 복사 직후(첫 삭제 게이트 전) 내용을 바꾼다.
        s.session.onFirstReadData = { swapper.swap() }
        var o = s.options("move")
        o.autoDeleteDeviceID = s.device.shortID
        let code = await s.app.run(o)
        XCTAssertEqual(code, .deletion)
        XCTAssertEqual(s.session.totalDeleteRequests, 0)
    }

    func testWaitsForUnlockThenContinues() async throws {
        let s = Scenario()
        s.provider.lockedOpenAttempts = 3
        let code = await s.app.run(s.options("copy"))
        XCTAssertEqual(code, .success, s.output.all)
        XCTAssertEqual(s.provider.openAttempts, 4)
        XCTAssertTrue(s.output.all.contains("unlock it"))
    }

    func testGivesUpWhenStillLocked() async throws {
        let s = Scenario()
        s.provider.lockedOpenAttempts = .max
        s.app.unlockWait = 0.05
        let code = await s.app.run(s.options("copy"))
        XCTAssertEqual(code, .device)
        XCTAssertTrue(s.runIDs.isEmpty)
    }

    // MARK: fingerprint / --each

    func testFingerprintMatchSkipsFullReread() async throws {
        let s = Scenario()
        s.session.fingerprintEnabled = true
        var o = s.options("move")
        o.preferFingerprint = true
        o.autoDeleteDeviceID = s.device.shortID
        let code = await s.app.run(o)
        XCTAssertEqual(code, .success, s.output.all)
        XCTAssertEqual(s.session.readDataCalls, 0)
        XCTAssertEqual(s.session.downloadCount, 5, "재다운로드 없음")
        let records = try s.store(s.runIDs[0]).manifest.records
        XCTAssertTrue(records.allSatisfy { $0.state == .deleted && $0.sourceVerificationMethod == "fingerprint" })
    }

    func testFingerprintMismatchFallsBackToFullReread() async throws {
        let s = Scenario()
        s.session.fingerprintEnabled = true
        s.session.fingerprintOverride["s1#3"] = "something-else"
        var o = s.options("move")
        o.preferFingerprint = true
        o.autoDeleteDeviceID = s.device.shortID
        let code = await s.app.run(o)
        XCTAssertEqual(code, .success, s.output.all)
        let r = try s.store(s.runIDs[0]).manifest.records.first { $0.sourceName == "IMG_0002.JPG" }!
        XCTAssertEqual(r.sourceVerificationMethod, "range-read")
        XCTAssertEqual(r.state, .deleted)
    }

    func testFingerprintMismatchAndContentMismatchBlocks() async throws {
        let s = Scenario()
        s.session.fingerprintEnabled = true
        var changed = s.session.contents
        changed["s1#3"]![0] ^= 0xff
        let swapper = ContentSwapper(session: s.session, newContents: changed)
        s.session.afterDownloads = 5
        s.session.onAfterDownloads = { swapper.swap() }
        var o = s.options("move")
        o.preferFingerprint = true
        o.autoDeleteDeviceID = s.device.shortID
        let code = await s.app.run(o)
        XCTAssertEqual(code, .deletion)
        XCTAssertFalse(s.session.deleteCalls.flatMap { $0 }.contains("s1#3"))
    }

    func testFullVerifyIgnoresFingerprint() async throws {
        let s = Scenario()
        s.session.fingerprintEnabled = true
        var o = s.options("move")
        o.autoDeleteDeviceID = s.device.shortID
        o.fullVerify = true
        let code = await s.app.run(o)
        XCTAssertEqual(code, .success, s.output.all)
        XCTAssertGreaterThan(s.session.readDataCalls, 0)
        XCTAssertTrue(try s.store(s.runIDs[0]).manifest.records.allSatisfy { $0.sourceVerificationMethod == "range-read" })
    }

    func testEachDeletesGroupBeforeCopyingNext() async throws {
        let s = Scenario()
        s.session.fingerprintEnabled = true
        var o = s.options("move")
        o.autoDeleteDeviceID = s.device.shortID
        o.each = true
        let code = await s.app.run(o)
        XCTAssertEqual(code, .success, s.output.all)
        // 첫 그룹(Live Photo) 삭제가 다음 그룹 다운로드보다 먼저
        let ev = s.session.events
        XCTAssertLessThan(ev.firstIndex(of: "del:s1#1")!, ev.firstIndex(of: "dl:s1#3")!)
        XCTAssertLessThan(ev.firstIndex(of: "del:s1#3")!, ev.firstIndex(of: "dl:s1#4")!)
        XCTAssertEqual(s.session.deleteCalls.count, 3)
        let m = try s.store(s.runIDs[0]).manifest
        XCTAssertTrue(m.records.allSatisfy { $0.state == .deleted })
        XCTAssertEqual(m.approvals.count, 1, "승인 기록은 한 번")
    }

    /// ImageCaptureCore가 전달하지 않은 AAE는 백업하고, 이름이 관련된 MOV는 남기고, 나머지는 옮긴다.
    func testMoveEachBacksUpDeviceOnlyCompanionAndKeepsRelatedVideo() async throws {
        for (directCopyWorks, trust) in [(true, true), (true, false), (false, true)] {
            let folder = ["DCIM", "202612_a"]
            let aae = CatalogScan.deviceOnlyFile(.init(handle: 194, path: "DCIM/202612_a/SASYO2694.AAE", size: 7), generation: "s1")
            let s = Scenario(files: [
                SourceFile(handle: "s1#1", name: "SASY2694.MOV", folderPath: folder, size: 30, ptpObjectHandle: 193),
                SourceFile(handle: "s1#2", name: "IMG_0475.DNG", folderPath: folder, size: 20, ptpObjectHandle: 191),
                aae,
            ], contents: ["s1#1": Data(count: 30), "s1#2": Data(count: 20)]
                .merging(directCopyWorks ? [aae.handle: Data(count: 7)] : [:]) { a, _ in a })
            var o = s.options("move")
            o.autoDeleteDeviceID = s.device.shortID
            o.each = true
            o.trustTransfer = trust
            o.filter.smallestFirst = true
            let code = await s.app.run(o)
            XCTAssertEqual(code, directCopyWorks ? .success : .transfer, s.output.all)
            XCTAssertEqual(s.session.deleteCalls, [["s1#2"]], s.output.all)
            let records = try s.store(s.runIDs[0]).manifest.records
            func state(_ name: String) -> RecordState? { records.first { $0.sourceName == name }?.state }
            XCTAssertEqual(state("SASYO2694.AAE"), directCopyWorks ? .committed : .copyFailed)
            XCTAssertEqual(state("SASY2694.MOV"), .committed)
            XCTAssertEqual(state("IMG_0475.DNG"), .deleted)
        }
    }

    /// 관련 원본을 알 수 없는 미전달 파일은 선택 조건과 무관하게 먼저 백업하고, 백업하지 못하면 아무것도 지우지 않는다.
    func testUnrelatedDeviceOnlyFileMustBeBackedUpBeforeAnyDeletion() async throws {
        for (each, works) in [(true, true), (true, false), (false, true), (false, false)] {
            let folder = ["DCIM", "202612_a"]
            let dat = CatalogScan.deviceOnlyFile(.init(handle: 50, path: "DCIM/202612_a/UNKNOWN.DAT", size: 7), generation: "s1")
            let s = Scenario(files: [
                SourceFile(handle: "s1#1", name: "IMG_0475.DNG", folderPath: folder, size: 20, ptpObjectHandle: 191),
                SourceFile(handle: "s1#2", name: "IMG_0476.DNG", folderPath: folder, size: 30, ptpObjectHandle: 192),
                dat,
            ], contents: ["s1#1": Data(count: 20), "s1#2": Data(count: 30)]
                .merging(works ? [dat.handle: Data(count: 7)] : [:]) { a, _ in a })
            var o = s.options("move")
            o.autoDeleteDeviceID = s.device.shortID
            o.each = each
            o.filter.smallestFirst = true
            o.filter.limit = 1
            let code = await s.app.run(o)
            XCTAssertEqual(s.session.events.first, "dl:\(dat.handle)")
            XCTAssertFalse(s.session.events.contains("dl:s1#2"), "선택하지 않은 사진은 복사하지 않음")
            XCTAssertEqual(code == .success, works, s.output.all)
            XCTAssertEqual(s.session.deleteCalls, works ? [["s1#1"]] : [], s.output.all)
        }
    }

    func testDeleteFromRunRefusesWhenUnrelatedDeviceOnlyFileIsNotInRun() async throws {
        let s = Scenario()
        _ = await s.app.run(s.options("copy"))
        s.session.files.append(CatalogScan.deviceOnlyFile(.init(handle: 50, path: "DCIM/100APPLE/UNKNOWN.DAT", size: 7), generation: "s1"))
        var o = s.options("delete", run: s.runIDs[0])
        o.autoDeleteDeviceID = s.device.shortID
        let code = await s.app.run(o)
        XCTAssertEqual(code, .deletion, s.output.all)
        XCTAssertTrue(s.session.deleteCalls.isEmpty)
        XCTAssertTrue(s.output.all.contains("UNKNOWN.DAT"))
    }

    func testWholeGroupRemovalReusesOtherGroupsAndCountsEvents() async {
        for each in [true, false] {
            let s = Scenario()
            var options = s.options("move")
            options.each = each
            options.autoDeleteDeviceID = s.device.shortID
            let code = await s.app.run(options)
            XCTAssertEqual(code, .success, s.output.all)
            XCTAssertEqual(s.session.catalogReads, 1)
            XCTAssertEqual(s.session.deleteCalls.count, 3)
            XCTAssertTrue(s.output.all.contains("removal events: 5/5"), s.output.all)
        }
    }

    func testMissingRemovalEventsRequireRefresh() async {
        let s = Scenario()
        s.session.emitRemovalEvents = false
        let code = await s.app.run(s.options("move"))
        XCTAssertEqual(code, .success, s.output.all)
        XCTAssertEqual(s.session.catalogReads, 3)
        XCTAssertTrue(s.output.all.contains("removal events: 0/5"), s.output.all)
    }

    func testUnrelatedEventsDuringDeletionInvalidateCachedGroups() async {
        for each in [true, false] {
            let s = Scenario()
            let session = s.session
            session.deleteBehavior = { [weak session] handles in
                if handles.contains("s1#1") {
                    let late = SourceFile(handle: "late", name: "IMG_0002.AAE",
                                          folderPath: ["DCIM", "100APPLE"], size: 42, creationDate: nil)
                    session?.addLate(late, data: Data(count: 42))
                }
                return DeleteOutcome(succeeded: Set(handles))
            }
            var options = s.options("move")
            options.each = each
            options.autoDeleteDeviceID = s.device.shortID
            let code = await s.app.run(options)
            XCTAssertEqual(code, .success, s.output.all)
            XCTAssertEqual(session.catalogReads, 2)
            XCTAssertEqual(Set(session.deleteCalls.flatMap { $0 }), ["s1#1", "s1#2", "s1#4", "s1#5"])
        }
    }

    func testTrustTransferSkipsSourceReread() async throws {
        let s = Scenario()
        var o = s.options("move")
        o.autoDeleteDeviceID = s.device.shortID
        o.each = true
        o.trustTransfer = true
        let code = await s.app.run(o)
        XCTAssertEqual(code, .success, s.output.all)
        XCTAssertEqual(s.session.readDataCalls, 0)
        XCTAssertEqual(s.session.downloadCount, 5)
        let records = try s.store(s.runIDs[0]).manifest.records
        XCTAssertTrue(records.allSatisfy { $0.state == .deleted && $0.sourceVerificationMethod == "trusted-transfer" && $0.verificationLevel == .v2 })
    }

    func testTrustTransferStillBlocksCorruptedBackupAndRenamed() async throws {
        let s = Scenario()
        s.session.renameOnDownload["s1#3"] = "IMG_0002.JPEG"
        var o = s.options("move")
        o.autoDeleteDeviceID = s.device.shortID
        o.trustTransfer = true
        let code = await s.app.run(o)
        XCTAssertEqual(code, .success, s.output.all)
        XCTAssertFalse(s.session.deleteCalls.flatMap { $0 }.contains("s1#3"), "이름이 바뀐 파일은 trust-transfer여도 삭제 금지")
    }

    func testCertificationOnlyRequestedForDeletingCommands() async throws {
        let s = Scenario()
        _ = await s.app.run(s.options("copy"))
        XCTAssertEqual(s.session.certifyRequested, false)
        let s2 = Scenario()
        _ = await s2.app.run(s2.options("move", dryRun: true))
        XCTAssertEqual(s2.session.certifyRequested, true)
    }

    func testUncertifiedCatalogStopsMoveBeforeAnyCopy() async throws {
        for each in [false, true] {
            let s = Scenario()
            s.session.catalogCertified = false
            s.session.catalogCertificationNote = "iPhone 보고 10개 중 5개만 수신"
            var o = s.options("move")
            o.autoDeleteDeviceID = s.device.shortID
            o.each = each
            o.trustTransfer = true
            let code = await s.app.run(o)
            XCTAssertEqual(code, .catalog, s.output.all)
            XCTAssertEqual(s.session.downloadCount, 0, "검증 실패 시 아무것도 받지 않음")
            XCTAssertEqual(s.session.totalDeleteRequests, 0)
            XCTAssertTrue(s.output.all.contains("completeness not confirmed"), s.output.all)
            XCTAssertTrue(s.output.all.contains("Nothing was copied or deleted"), s.output.all)
        }
    }

    func testEachStopsAtFirstCopyFailure() async throws {
        let s = Scenario()
        s.session.files[2].size = 1 // 두 번째 그룹(IMG_0002.JPG) 크기 불일치 → 복사 실패
        var o = s.options("move")
        o.autoDeleteDeviceID = s.device.shortID
        o.each = true
        let code = await s.app.run(o)
        XCTAssertEqual(code, .transfer)
        let deleted = Set(s.session.deleteCalls.flatMap { $0 })
        XCTAssertEqual(deleted, ["s1#1", "s1#2"], "앞 그룹만 삭제되고 이후는 중지")
        XCTAssertFalse(s.session.events.contains("dl:s1#4"), "실패 이후 그룹은 복사하지 않음")
    }

    func testEachSkipsBlockedGroupAndContinues() async throws {
        let s = Scenario()
        s.session.files[0].groupUUID = nil  // Live Photo 관계 불명 → 두 그룹 모두 삭제 차단
        s.session.files[1].groupUUID = nil
        var o = s.options("move")
        o.autoDeleteDeviceID = s.device.shortID
        o.each = true
        let code = await s.app.run(o)
        XCTAssertEqual(code, .success, s.output.all)
        let deleted = Set(s.session.deleteCalls.flatMap { $0 })
        XCTAssertEqual(deleted, ["s1#3", "s1#4", "s1#5"])
    }

    // MARK: dry-run / verify / delete / resume

    func testMoveDryRunDownloadsAndDeletesNothing() async throws {
        let s = Scenario()
        let code = await s.app.run(s.options("move", dryRun: true))
        XCTAssertEqual(code, .success)
        XCTAssertEqual(s.session.downloadCount, 0)
        XCTAssertEqual(s.session.totalDeleteRequests, 0)
        XCTAssertTrue(s.runIDs.isEmpty)
    }

    func testVerifyDetectsTampering() async throws {
        let s = Scenario()
        _ = await s.app.run(s.options("copy"))
        let run = s.runIDs[0]
        let code3 = await s.app.run(s.options("verify", run: run))
        XCTAssertEqual(code3, .success)
        let store = try s.store(run)
        let target = s.root.appendingPathComponent(store.manifest.records[1].relativePath!)
        var d = try Data(contentsOf: target)
        d[d.count - 1] ^= 1
        try d.write(to: target)
        let code4 = await s.app.run(s.options("verify", run: run))
        XCTAssertEqual(code4, .transfer)
        try FileManager.default.removeItem(at: target)
        let code5 = await s.app.run(s.options("verify", run: run))
        XCTAssertEqual(code5, .transfer)
        XCTAssertEqual(s.session.totalDeleteRequests, 0)
    }

    func testDeleteFromRunWithNewSession() async throws {
        let s = Scenario()
        _ = await s.app.run(s.options("copy"))
        let run = s.runIDs[0]

        // 재연결: 새 세션, 다른 핸들
        let newFiles = s.session.files.map { f -> SourceFile in
            var g = f
            g.handle = f.handle.replacingOccurrences(of: "s1#", with: "s2#")
            g.sidecarHandles = f.sidecarHandles.map { $0.replacingOccurrences(of: "s1#", with: "s2#") }
            return g
        }
        var newContents: [String: Data] = [:]
        for (k, v) in s.session.contents { newContents[k.replacingOccurrences(of: "s1#", with: "s2#")] = v }
        let session2 = FakeSession(device: s.device, files: newFiles, contents: newContents)
        let app2 = MediaApp(provider: FakeProvider(session: session2), confirmer: s.confirmer, output: s.output, cancel: s.cancel)
        app2.timeZone = TimeZone(identifier: "UTC")!
        app2.postDeleteSettle = 0

        let code6 = await app2.run(s.options("delete", dryRun: true, run: run))
        XCTAssertEqual(code6, .success)
        XCTAssertEqual(session2.totalDeleteRequests, 0)
        XCTAssertEqual(session2.downloadCount, 0)

        let code7 = await app2.run(s.options("delete", run: run))
        XCTAssertEqual(code7, .success, s.output.all)
        XCTAssertEqual(session2.deleteCalls.count, 3)
        XCTAssertTrue(session2.deleteCalls.flatMap { $0 }.allSatisfy { $0.hasPrefix("s2#") })
        XCTAssertTrue(try s.store(run).manifest.records.allSatisfy { $0.state == .deleted })
    }

    func testDeleteRefusesOtherDevice() async throws {
        let s = Scenario()
        _ = await s.app.run(s.options("copy"))
        let other = DeviceInfo(rawID: "OTHER-DEVICE", name: "Other")
        let session2 = FakeSession(device: other, files: s.session.files, contents: s.session.contents)
        let app2 = MediaApp(provider: FakeProvider(session: session2), confirmer: s.confirmer, output: s.output, cancel: s.cancel)
        var o = s.options("delete", run: s.runIDs[0])
        o.device = other.deviceKey
        let otherCode = await app2.run(o)
        XCTAssertEqual(otherCode, .device)
        XCTAssertEqual(session2.totalDeleteRequests, 0)
    }

    func testUnknownDeleteResultIsNeverRetried() async throws {
        let s = Scenario()
        s.session.deleteBehavior = { _ in DeleteOutcome(callError: "timeout") }
        _ = await s.app.run(s.options("move"))
        let run = s.runIDs[0]
        XCTAssertEqual(s.session.deleteCalls.count, 1)

        s.session.deleteBehavior = nil
        s.session.changes = CatalogChanges()
        let code8 = await s.app.run(s.options("delete", run: run))
        XCTAssertEqual(code8, .success, s.output.all)
        let unknownHandles = Set(s.session.deleteCalls[0])
        let laterHandles = Set(s.session.deleteCalls.dropFirst().flatMap { $0 })
        XCTAssertTrue(unknownHandles.isDisjoint(with: laterHandles), "결과 불명 항목은 자동 재삭제 금지")
        XCTAssertFalse(laterHandles.isEmpty)
    }

    func testResumeContinuesFailedCopies() async throws {
        let s = Scenario()
        let realSize = s.session.files[2].size
        s.session.files[2].size = 1
        let code9 = await s.app.run(s.options("copy"))
        XCTAssertEqual(code9, .transfer)
        let run = s.runIDs[0]
        // 크기가 다르면 식별 키가 달라 대응되지 않는다 → 원래대로 고쳐 재개
        s.session.files[2].size = realSize
        // 기록된 식별 정보는 실패 당시 값이므로 대응 불가로 남아야 한다(보수적)
        let code10 = await s.app.run(s.options("resume", run: run))
        XCTAssertEqual(code10, .transfer)

        // 일시적 다운로드 실패 후 같은 식별 정보로 재개하면 성공한다.
        let s2 = Scenario()
        let saved = s2.session.contents["s1#4"]
        s2.session.contents["s1#4"] = nil // 다운로드 실패 유발(재시도 불가 오류)
        let code11 = await s2.app.run(s2.options("copy"))
        XCTAssertEqual(code11, .transfer)
        let run2 = s2.runIDs[0]
        s2.session.contents["s1#4"] = saved
        let app3 = MediaApp(provider: s2.provider, confirmer: s2.confirmer, output: s2.output, cancel: s2.cancel)
        app3.timeZone = TimeZone(identifier: "UTC")!
        let code12 = await app3.run(s2.options("resume", run: run2))
        XCTAssertEqual(code12, .success, s2.output.all)
        XCTAssertTrue(try s2.store(run2).manifest.records.allSatisfy { $0.state == .committed })
        XCTAssertEqual(s2.session.totalDeleteRequests, 0, "resume은 삭제하지 않는다")
    }
}

@MainActor
final class ContentSwapper {
    let session: FakeSession
    let newContents: [String: Data]
    init(session: FakeSession, newContents: [String: Data]) {
        self.session = session
        self.newContents = newContents
    }
    func swap() { session.contents = newContents }
}
