import Foundation
import XCTest
@testable import MediaCore

final class CatalogScanTests: XCTestCase {
    func testExactPlanningOnly() {
        XCTAssertTrue(CatalogScan.canPlan([1, 2], received: [2, 1]))
        for bad: [UInt32] in [[1], [1, 1], [1, 3], [1, 2, 2], [0, 2]] {
            XCTAssertFalse(CatalogScan.canPlan([1, 2], received: bad))
        }
        XCTAssertFalse(CatalogScan.canPlan([], received: []))
    }

    private static func item(_ name: String, _ parent: UInt32, folder: Bool = false,
                             storage: UInt32 = 1) -> PTPObjectInfo {
        PTPObjectInfo(storageID: storage, format: folder ? 0x3001 : 0x3801,
                      compressedSize: 42, parent: parent, filename: name)
    }

    @MainActor func testListedParentFetchedOnce() async throws {
        var calls: [UInt32] = []
        let infos = try await CatalogScan.read([1, 2, 8], deadline: .distantFuture) { h, _ in
            calls.append(h)
            return h == 8 ? Self.item("DCIM", 0, folder: true) : Self.item("\(h).MOV", 8)
        }
        XCTAssertEqual(calls, [1, 8, 2])
        XCTAssertEqual(CatalogReconciler.deviceFiles(infos).files.count, 2)
    }

    @MainActor func testUnlistedParentReadOnceAndFullPathRequired() async throws {
        var calls: [UInt32] = []
        let infos = try await CatalogScan.read([1], deadline: .distantFuture) { h, _ in
            calls.append(h)
            return h == 1 ? Self.item("A.MOV", 8) : Self.item("DCIM", .max, folder: true)
        }
        XCTAssertEqual(calls, [1, 8])
        let files = CatalogReconciler.deviceFiles(infos).files
        XCTAssertEqual(files.map(\.path), ["DCIM/A.MOV"])
        XCTAssertEqual(CatalogReconciler.reconcile(device: files, received: ["A.MOV": 42]).missing.count, 1)
        XCTAssertEqual(CatalogReconciler.reconcile(device: files, received: ["DCIM/A.MOV": 43]).sizeMismatch.count, 1)
    }

    @MainActor func testBadParentStopsEarly() async {
        for mode in 0...4 {
            var calls = 0
            do {
                _ = try await CatalogScan.read(Set(UInt32(1)...UInt32(18683)), deadline: .distantFuture) { h, _ in
                    calls += 1
                    if h == 1 { return Self.item("a", 99999) }
                    switch mode {
                    case 0: throw CatalogScan.Failure("not found")
                    case 1: return Self.item("loop", 99999, folder: true)
                    case 2: return Self.item("ordinary file", 0)
                    case 3: return Self.item("other storage", 0, folder: true, storage: 2)
                    default: return Self.item("", 0, folder: true)
                    }
                }
                XCTFail("Unexpected success")
            } catch {
                XCTAssertEqual(calls, 2)
                XCTAssertTrue(String(describing: error).contains("99999"))
            }
        }
    }

    @MainActor
    private final class Source: CatalogSource {
        var catalogVersion = 1
        var isConnected = true
        var isAccessRestricted = false
        var handles: Set<UInt32> = [1, 2]
        var received: [UInt32] = [1, 2]
        var files: [String: Int64?] = ["DCIM/1": 42, "DCIM/2": 42]
        var handleCalls = 0
        var infoCalls: [UInt32] = []
        var countCalls = 0
        var pathCalls = 0
        var afterInfo: ((UInt32) -> Void)?
        var onFinalQuery: (() -> Void)?

        func deviceObjectHandles() async throws -> Set<UInt32> {
            handleCalls += 1
            if handleCalls == 2 { onFinalQuery?() }
            return handles
        }

        func deviceObjectInfo(_ handle: UInt32) async throws -> PTPObjectInfo {
            infoCalls.append(handle)
            afterInfo?(handle)
            return handle == 8 ? item("DCIM", 0, folder: true) : item(String(handle), 8)
        }

        func receivedObjectHandles() -> [UInt32] { received }
        func receivedItemCount() -> Int { countCalls += 1; return received.count }
        var extra: [SourceFile] = []
        func currentCatalog() throws -> [SourceFile] {
            pathCalls += 1
            return files.map { path, size in
                let name = (path as NSString).lastPathComponent
                return SourceFile(handle: path, name: name, folderPath: ["DCIM"], size: size,
                                  creationDate: nil, ptpObjectHandle: UInt32(name))
            } + extra
        }
    }

    @MainActor func testMismatchedPlanningHandlesReuseOpeningListAndSharedParent() async {
        let s = Source()
        s.received = [1, 2, 8]
        let result = await CatalogScan.check(s, mode: .allowEarlyCopy, deadline: .distantFuture)
        XCTAssertEqual(result, .certified(2))
        XCTAssertEqual(s.handleCalls, 2)
        XCTAssertEqual(s.infoCalls, [1, 8, 2])
        XCTAssertEqual(s.pathCalls, 1)
    }

    @MainActor func testLargeCatalogReadsEachObjectAndSharedParentOnce() async {
        let s = Source()
        let count = 18_683
        s.handles = Set(UInt32(100)..<UInt32(100 + count))
        s.files = Dictionary(uniqueKeysWithValues: s.handles.map { ("DCIM/\($0)", 42) })
        let result = await CatalogScan.check(s, mode: .verify, deadline: .distantFuture)
        XCTAssertEqual(result, .certified(count))
        XCTAssertEqual(s.infoCalls.count, count + 1)
        XCTAssertEqual(Set(s.infoCalls), s.handles.union([8]))
        XCTAssertEqual(s.handleCalls, 2)
        XCTAssertEqual(s.pathCalls, 1)
    }

    @MainActor func testEarlyCopyStillRequiresFreshVerification() async {
        let s = Source()
        let first = await CatalogScan.check(s, mode: .allowEarlyCopy, deadline: .distantFuture)
        XCTAssertEqual(first, .pending(1))
        XCTAssertEqual(s.handleCalls, 1)
        XCTAssertTrue(s.infoCalls.isEmpty)
        let result = await CatalogScan.check(s, mode: .deferred(1), deadline: .distantFuture)
        XCTAssertEqual(result, .certified(2))
        XCTAssertEqual(s.handleCalls, 3)
        XCTAssertEqual(s.infoCalls, [1, 8, 2])
    }

    @MainActor func testExpiredDeadlineOrStalePlanSkipsAllQueries() async {
        let s = Source()
        for (mode, deadline) in [(CatalogScan.Mode.verify, Date.distantPast), (.deferred(0), .distantFuture)] {
            let result = await CatalogScan.check(s, mode: mode, deadline: deadline)
            guard case .uncertified = result else { return XCTFail("Unexpected result \(result)") }
        }
        XCTAssertEqual(s.handleCalls, 0)
        XCTAssertTrue(s.infoCalls.isEmpty)
    }

    @MainActor func testParentChangeAbortsImmediatelyWithoutRestart() async {
        for mode in [CatalogScan.Mode.verify, .deferred(1)] {
            let s = Source()
            s.afterInfo = { [weak s] h in if h == 8 { s?.catalogVersion += 1 } }
            let result = await CatalogScan.check(s, mode: mode, deadline: .distantFuture)
            guard case .uncertified(let reason) = result else { return XCTFail("Unexpected success") }
            XCTAssertTrue(reason.contains("changed"))
            XCTAssertEqual(s.infoCalls, [1, 8])
            XCTAssertEqual(s.handleCalls, 1)
            XCTAssertEqual(s.pathCalls, 0)
        }
    }

    @MainActor func testFinalQueryStillRejectsChangedCatalogLockAndDisconnect() async {
        for change in 0..<4 {
            let s = Source()
            s.onFinalQuery = { [weak s] in
                switch change {
                case 0: s?.handles.insert(3)
                case 1: s?.catalogVersion += 1
                case 2: s?.isAccessRestricted = true
                default: s?.isConnected = false
                }
            }
            let result = await CatalogScan.check(s, mode: .deferred(1), deadline: .distantFuture)
            guard case .uncertified = result else { return XCTFail("Unexpected success") }
            XCTAssertEqual(s.handleCalls, 2)
            XCTAssertEqual(s.infoCalls, [1, 8, 2])
        }
    }

    @MainActor func testMissingPathAndWrongSizeBlockWithoutPolling() async {
        for size: Int64? in [nil, 43] {
            let s = Source()
            if let size { s.files["DCIM/1"] = size } else { s.files.removeValue(forKey: "DCIM/1") }
            let result = await CatalogScan.check(s, mode: .verify, deadline: Date().addingTimeInterval(2))
            guard case .uncertified = result else { return XCTFail("Unexpected success") }
            XCTAssertEqual(s.pathCalls, 1)
            XCTAssertEqual(s.handleCalls, 1)
        }
    }

    @MainActor func testCopyWaitCountsOnlyOnVersionChange() async {
        let s = Source()
        s.received = [1]
        let update = Task { @MainActor in
            try await Task.sleep(nanoseconds: 700_000_000)
            s.received.append(2)
            s.catalogVersion += 1
        }
        let result = await CatalogScan.check(s, mode: .copyOnly, deadline: Date().addingTimeInterval(4))
        _ = await update.result
        XCTAssertEqual(result, .uncertified("File-level reconciliation skipped (command does not delete)"))
        XCTAssertEqual(s.countCalls, 2)
        XCTAssertTrue(s.infoCalls.isEmpty)
    }

    @MainActor func testReceivedDuplicatePathOrHandleBlocksCertification() async {
        for duplicatePath in [true, false] {
            let s = Source()
            s.files.removeValue(forKey: "DCIM/2")
            s.extra = [SourceFile(handle: "another", name: duplicatePath ? "1" : "2",
                                  folderPath: ["DCIM"], size: 42, creationDate: nil,
                                  ptpObjectHandle: duplicatePath ? 2 : 1)]
            let result = await CatalogScan.check(s, mode: .verify, deadline: .distantFuture)
            guard case .uncertified(let reason) = result else { return XCTFail("Expected rejection") }
            XCTAssertTrue(reason.contains("duplicate"), reason)
        }
    }

    func testInvalidPTPResponsesCannotBeCollapsedIntoSets() throws {
        for ids: [UInt32] in [[1, 1], [0, 1], [.max]] {
            XCTAssertThrowsError(try CatalogScan.checkedHandles(ids))
        }
        XCTAssertEqual(try CatalogScan.checkedHandles([]), [])
    }
}
