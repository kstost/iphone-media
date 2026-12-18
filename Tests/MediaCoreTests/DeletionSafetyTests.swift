import Foundation
import XCTest
@testable import MediaCore

@MainActor
final class DeletionSafetyTests: XCTestCase {
    func testBackupMovedDuringSourceRead() async throws {
        let s = Scenario()
        let root = s.root
        var moved = false
        s.session.onFirstReadData = {
            do {
                let store = try s.store(s.runIDs[0])
                let rec = try XCTUnwrap(store.manifest.records.first { $0.sourceName == "IMG_0001.HEIC" })
                let path = root.appendingPathComponent(try XCTUnwrap(rec.relativePath))
                try FileManager.default.moveItem(at: path, to: root.appendingPathComponent("moved-test-backup"))
                moved = true
            } catch { XCTFail("\(error)") }
        }
        let code = await s.app.run(s.options("move"))
        XCTAssertEqual(code, .deletion)
        XCTAssertTrue(moved)
        XCTAssertFalse(s.session.deleteCalls.flatMap { $0 }.contains("s1#1"))
    }

    func testCallbackConflict() async throws {
        let s = Scenario()
        s.session.deleteBehavior = { handles in DeleteOutcome(succeeded: Set(handles), callError: "simulated error") }
        let code = await s.app.run(s.options("move"))
        XCTAssertEqual(code, .deletion)
        XCTAssertEqual(s.session.totalDeleteRequests, 1)
        XCTAssertEqual(try s.store(s.runIDs[0]).manifest.records.filter { $0.state == .deleteUnknown }.count, 2)
        XCTAssertTrue(s.output.all.contains("simulated error"))
    }

    func testCancelledDuringRead() async throws {
        let s = Scenario()
        s.session.onFirstReadData = { s.cancel.cancel() }
        let code = await s.app.run(s.options("move"))
        XCTAssertEqual(code, .interrupted)
        XCTAssertEqual(s.session.deleteCalls.count, 0)
    }

    func testSameSizeReplacementBlocksEvenWithTrustedTransfer() async throws {
        let s = Scenario()
        var options = s.options("move")
        options.trustTransfer = true
        s.session.inventoryHook = { call, ids in
            if call == 1 {
                let store = try s.store(s.runIDs[0])
                let record = try XCTUnwrap(store.manifest.records.first { $0.sourceName == "IMG_0001.HEIC" })
                let url = s.root.appendingPathComponent(try XCTUnwrap(record.relativePath))
                let data = try Data(contentsOf: url)
                try data.write(to: url, options: .atomic)
            }
            return ids
        }
        let code = await s.app.run(options)
        s.session.inventoryHook = nil
        XCTAssertEqual(code, .deletion)
        XCTAssertTrue(s.session.deleteCalls.isEmpty)
        XCTAssertTrue(s.output.all.contains("changed during verification"), s.output.all)
    }

    func testUnchangedDeviceAfterSuccessIsUnknownInBothModes() async throws {
        for each in [false, true] {
            let s = Scenario()
            var options = s.options("move")
            options.each = each
            options.autoDeleteDeviceID = s.device.shortID
            var original = Set<UInt32>()
            s.session.inventoryHook = { call, ids in
                if call == 1 { original = ids }
                return original
            }
            let code = await s.app.run(options)
            XCTAssertEqual(code, .deletion)
            XCTAssertEqual(s.session.totalDeleteRequests, 1)
            let records = try s.store(s.runIDs[0]).manifest.records
            XCTAssertEqual(records.filter { $0.state == .deleteUnknown }.count, 2)
            XCTAssertFalse(records.contains { $0.state == .deleted })
        }
    }

    func testDisappearingUnselectedObjectWithoutEventStopsImmediately() async throws {
        let s = Scenario()
        var options = s.options("move")
        options.filter.limit = 2
        let extra = try XCTUnwrap(s.session.files.last?.ptpObjectHandle)
        s.session.inventoryHook = { call, ids in call > 1 ? ids.subtracting([extra]) : ids }
        let code = await s.app.run(options)
        XCTAssertEqual(code, .deletion)
        XCTAssertEqual(s.session.totalDeleteRequests, 1)
        XCTAssertTrue(s.output.all.contains("Unexpected removal"), s.output.all)
    }

    func testUnexpectedRemovalEventStopsEvenWhenInventoryLooksNormal() async throws {
        for unknown in [false, true] {
            let s = Scenario()
            s.session.deleteBehavior = { [weak session = s.session] handles in
                if unknown { session?.changes.unknownRemovedCount += 1 }
                else { session?.changes.removedHandles.insert("unrequested") }
                return DeleteOutcome(succeeded: Set(handles))
            }
            let code = await s.app.run(s.options("move"))
            XCTAssertEqual(code, .deletion)
            XCTAssertEqual(s.session.totalDeleteRequests, 1)
            XCTAssertTrue(s.output.all.contains("Unexpected removal"), s.output.all)
        }
    }

    func testDeviceInventoryFailureBeforeOrAfterRequestStops() async throws {
        for failureAt in [1, 2] {
            let s = Scenario()
            s.session.inventoryHook = { call, ids in
                if call == failureAt { throw MediaError.device("test offline") }
                return ids
            }
            let code = await s.app.run(s.options("move"))
            XCTAssertEqual(code, .deletion)
            XCTAssertEqual(s.session.totalDeleteRequests, failureAt - 1)
            let records = try s.store(s.runIDs[0]).manifest.records
            XCTAssertEqual(records.filter { $0.state == .deleteUnknown }.count, failureAt == 1 ? 0 : 2)
            XCTAssertFalse(records.contains { $0.state == .deleted })
        }
    }

    func testStaleInventoryRetriesOnlyTheRead() async throws {
        let s = Scenario()
        s.app.postDeleteSettle = 0.001
        var initial = Set<UInt32>()
        s.session.inventoryHook = { call, ids in
            if call == 1 { initial = ids }
            return call == 2 ? initial : ids
        }
        let code = await s.app.run(s.options("move"))
        XCTAssertEqual(code, .success, s.output.all)
        XCTAssertEqual(s.session.inventoryReads, 5)
        XCTAssertEqual(s.session.totalDeleteRequests, 3)
    }

    func testDefaultUsesSHA256EvenWithMatchingFingerprints() async throws {
        let s = Scenario()
        s.session.fingerprintEnabled = true
        let code = await s.app.run(s.options("move"))
        XCTAssertEqual(code, .success, s.output.all)
        XCTAssertEqual(s.session.readDataCalls, 5)
        XCTAssertEqual(s.session.inventoryReads, 4)
        XCTAssertTrue(try s.store(s.runIDs[0]).manifest.records.allSatisfy { $0.sourceVerificationMethod == "range-read" })
    }

    func testCancelDuringPreflightPreventsSubmission() async throws {
        let s = Scenario()
        let flag = s.cancel
        s.session.inventoryHook = { _, ids in flag.cancel(); return ids }
        let code = await s.app.run(s.options("move"))
        XCTAssertEqual(code, .interrupted)
        XCTAssertTrue(s.session.deleteCalls.isEmpty)
        XCTAssertTrue(try s.store(s.runIDs[0]).manifest.records.allSatisfy { $0.state == .committed })
    }
}
