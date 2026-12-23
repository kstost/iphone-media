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

    // iOS reports the storage ID as the parent of top-level folders (seen on a real
    // iPhone: object 1 -> parent 0x00010001, GetObjectInfo on it returns 0x2009).
    @MainActor func testStorageIDParentIsRootWithoutQuery() async throws {
        let storage: UInt32 = 0x0001_0001
        var calls: [UInt32] = []
        let infos = try await CatalogScan.read([1, 2, 3], deadline: .distantFuture) { h, _ in
            calls.append(h)
            switch h {
            case 1: return Self.item("DCIM", storage, folder: true, storage: storage)
            case 2: return Self.item("100APPLE", 1, folder: true, storage: storage)
            default: return Self.item("IMG_0001.HEIC", 2, storage: storage)
            }
        }
        XCTAssertFalse(calls.contains(storage))
        let result = CatalogReconciler.deviceFiles(infos)
        XCTAssertTrue(result.unresolved.isEmpty)
        XCTAssertEqual(result.files.map(\.path), ["DCIM/100APPLE/IMG_0001.HEIC"])
    }

    // Seen on a real iPhone: storage 65540 is also the handle of an ordinary file.
    @MainActor func testStorageIDThatIsAlsoAFileHandleIsRoot() async throws {
        let storage: UInt32 = 65540
        let infos = try await CatalogScan.read([storage, 56093, 56094], deadline: .distantFuture) { h, _ in
            switch h {
            case 56092: return Self.item("DCIM", storage, folder: true, storage: storage)
            case 56093: return Self.item("202612_a", 56092, folder: true, storage: storage)
            case storage: return Self.item("IMG_9999.HEIC", 56093, storage: storage)
            default: return Self.item("CPTF4508.MP4", 56093, storage: storage)
            }
        }
        let result = CatalogReconciler.deviceFiles(infos)
        XCTAssertTrue(result.unresolved.isEmpty)
        XCTAssertEqual(Set(result.files.map(\.path)), ["DCIM/202612_a/CPTF4508.MP4", "DCIM/202612_a/IMG_9999.HEIC"])
    }

    @MainActor func testStorageIDThatIsAlsoAFolderHandleIsAmbiguous() async {
        let storage: UInt32 = 65540
        do {
            _ = try await CatalogScan.read([storage, 56094], deadline: .distantFuture) { h, _ in
                switch h {
                case 56092: return Self.item("DCIM", storage, folder: true, storage: storage)
                case storage: return Self.item("Other", 0, folder: true, storage: storage)
                default: return Self.item("A.MOV", 56092, storage: storage)
                }
            }
            XCTFail("Unexpected success")
        } catch {
            XCTAssertTrue(String(describing: error).contains("Ambiguous"), "\(error)")
        }
    }

    @MainActor func testStorageIDParentOnOtherStorageIsNotRoot() async {
        do {
            _ = try await CatalogScan.read([1], deadline: .distantFuture) { h, _ in
                if h == 1 { return Self.item("A.MOV", 0x0001_0001, storage: 0x0002_0001) }
                throw CatalogScan.Failure("PTP response code 0x2009")
            }
            XCTFail("Unexpected success")
        } catch {
            XCTAssertTrue(String(describing: error).contains("0x2009"))
        }
    }

    func testParseDeviceInfoAndStringPropList() throws {
        func u16(_ v: UInt16) -> [UInt8] { [UInt8(v & 0xff), UInt8(v >> 8)] }
        func u32(_ v: UInt32) -> [UInt8] { (0..<4).map { UInt8((v >> (8 * UInt32($0))) & 0xff) } }
        func str(_ s: String) -> [UInt8] {
            if s.isEmpty { return [0] }
            let units = Array(s.utf16) + [0]
            return [UInt8(units.count)] + units.flatMap(u16)
        }
        func arr(_ v: [UInt16]) -> [UInt8] { u32(UInt32(v.count)) + v.flatMap(u16) }
        let body = u16(100) + u32(6) + u16(110) + str("microsoft.com: 1.0") + u16(0)
            + arr([0x1001, 0x1007, 0x1008]) + arr([0x4002]) + arr([]) + arr([]) + arr([0x3801])
            + str("Apple Inc.") + str("iPhone") + str("26.0") + str("SERIAL")
        let info = try PTP.parseDeviceInfo(Data(body))
        XCTAssertEqual(info.operations, [0x1001, 0x1007, 0x1008])
        XCTAssertEqual(info.model, "iPhone")
        XCTAssertEqual(info.vendorExtensionDesc, "microsoft.com: 1.0")
        XCTAssertThrowsError(try PTP.parseDeviceInfo(Data(body.prefix(20))))

        let list = u32(2) + u32(7) + u16(0xDC07) + u16(0xFFFF) + str("IMG_1.HEIC")
            + u32(8) + u16(0xDC07) + u16(0xFFFF) + str("IMG_2.MOV")
        let parsed = PTP.parseStringPropList(Data(list))
        XCTAssertEqual(parsed.map(\.handle), [7, 8])
        XCTAssertEqual(parsed.map(\.value), ["IMG_1.HEIC", "IMG_2.MOV"])
        XCTAssertEqual(PTP.leadingCount(Data(list)), 2)

        let mixed = u32(3) + u32(7) + u16(0xDC04) + u16(0x0008) + u32(1234) + u32(0)
            + u32(7) + u16(0xDC0B) + u16(0x0006) + u32(0x921E)
            + u32(7) + u16(0xDC07) + u16(0xFFFF) + str("A.MOV")
        let p = PTP.parsePropList(Data(mixed))
        XCTAssertTrue(p.complete)
        XCTAssertEqual(p.elements.map(\.value), [.uint(1234), .uint(0x921E), .string("A.MOV")])
        XCTAssertFalse(PTP.parsePropList(Data(mixed.dropLast(3))).complete)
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
            if handle == 8 { return item("DCIM", 0, folder: true) }
            return item(names[handle] ?? (datHandles.contains(handle) ? "\(handle).DAT" : String(handle)), 8)
        }

        var names: [UInt32: String] = [:]
        var deviceOnly: [CatalogReconciler.DeviceFile] = []
        func assignDeviceOnly(_ files: [CatalogReconciler.DeviceFile]) { deviceOnly = files }

        var datHandles: Set<UInt32> = []
        var assigned: [String: UInt32] = [:]
        var withoutIDs = false
        func assignObjectIDs(_ ids: [String: UInt32]) { assigned = ids }
        func receivedObjectHandles() -> [UInt32] { received }
        func receivedItemCount() -> Int { countCalls += 1; return received.count }
        var extra: [SourceFile] = []
        func currentCatalog() throws -> [SourceFile] {
            pathCalls += 1
            return files.map { path, size in
                let name = (path as NSString).lastPathComponent
                return SourceFile(handle: path, name: name, folderPath: ["DCIM"], size: size,
                                  creationDate: nil, ptpObjectHandle: withoutIDs ? nil : UInt32(name))
            } + extra
        }
    }

    // Mismatched IDs still copy first; deletion waits for the full deferred scan.
    @MainActor func testMismatchedPlanningHandlesCopyFirstThenVerify() async {
        let s = Source()
        s.received = [1, 2, 8]
        let first = await CatalogScan.check(s, mode: .allowEarlyCopy, deadline: .distantFuture)
        XCTAssertEqual(first, .pending(1))
        XCTAssertTrue(s.infoCalls.isEmpty)
        let result = await CatalogScan.check(s, mode: .deferred(1), deadline: .distantFuture)
        XCTAssertEqual(result, .certified(2))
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

    // iOS 27 + macOS: ImageCaptureCore reports object ID 0 for every item.
    @MainActor func testWithoutImageCaptureIDsMatchesByPathAndAssignsDeviceIDs() async {
        let s = Source()
        s.withoutIDs = true
        s.received = [0, 0, 0]
        let first = await CatalogScan.check(s, mode: .allowEarlyCopy, deadline: .distantFuture)
        XCTAssertEqual(first, .pending(1))
        XCTAssertTrue(s.infoCalls.isEmpty)
        let result = await CatalogScan.check(s, mode: .deferred(1), deadline: .distantFuture)
        XCTAssertEqual(result, .certified(2))
        XCTAssertEqual(s.assigned, ["DCIM/1": 1, "DCIM/2": 2])
    }

    @MainActor func testWithoutImageCaptureIDsStillBlocksMissingFileOrTooFewItems() async {
        // Too few items: wait for the rest before planning; never plan from a partial catalog.
        let s = Source()
        s.withoutIDs = true
        s.received = [0]
        let arrival = Task { @MainActor in
            try await Task.sleep(nanoseconds: 600_000_000)
            s.received.append(0)
            s.catalogVersion += 1
        }
        let early = await CatalogScan.check(s, mode: .allowEarlyCopy, deadline: Date().addingTimeInterval(5))
        _ = await arrival.result
        XCTAssertEqual(early, .pending(2))
        XCTAssertTrue(s.infoCalls.isEmpty)
        s.received = [0]
        let stuck = await CatalogScan.check(s, mode: .allowEarlyCopy, deadline: Date().addingTimeInterval(0.5))
        guard case .uncertified = stuck else { return XCTFail("Partial catalog must not be planned: \(stuck)") }

        let t = Source()
        t.withoutIDs = true
        t.files["DCIM/2"] = nil
        t.files["DCIM/9"] = 42 // same count, different name
        let result = await CatalogScan.check(t, mode: .verify, deadline: .distantFuture)
        guard case .uncertified(let reason) = result else { return XCTFail("Expected rejection") }
        XCTAssertTrue(reason.contains("Missing path"), reason)
        XCTAssertTrue(t.assigned.isEmpty)
    }

    // Seen on a real iPhone: ImageCaptureCore had only about half the files after the scan.
    @MainActor func testWaitsForLateDeliveryAfterScanThenMatches() async {
        let s = Source()
        s.files.removeValue(forKey: "DCIM/2")
        let late = Task { @MainActor in
            try await Task.sleep(nanoseconds: 1_500_000_000)
            s.files["DCIM/2"] = 42
            s.catalogVersion += 1
        }
        var messages: [String] = []
        let result = await CatalogScan.check(s, mode: .verify, deadline: Date().addingTimeInterval(10)) { messages.append($0) }
        _ = await late.result
        XCTAssertEqual(result, .certified(2))
        XCTAssertTrue(messages.contains { $0.contains("1 of 2 files") }, "\(messages)")

        let t = Source()
        t.files.removeValue(forKey: "DCIM/2")
        let stuck = await CatalogScan.check(t, mode: .verify, deadline: Date().addingTimeInterval(1.5))
        guard case .uncertified(let reason) = stuck else { return XCTFail("Incomplete delivery must not certify") }
        XCTAssertTrue(reason.contains("deadline"), reason)
    }

    // Seen on a real iPhone: 438 of 440 files delivered, two edit .AAE files never.
    @MainActor func testUndeliveredCompanionComesFromDeviceList() async {
        func source(_ missing: String) -> Source {
            let s = Source()
            s.handles = [1, 2, 3]
            s.names = [3: missing]
            return s
        }
        for mode in [CatalogScan.Mode.verify, .deferred(1)] {
            let s = source("SASYO2694.AAE")
            var messages: [String] = []
            let result = await CatalogScan.check(s, mode: mode, deadline: Date().addingTimeInterval(20), settle: 0.5) { messages.append($0) }
            XCTAssertEqual(result, .certified(3))
            XCTAssertEqual(s.deviceOnly.map(\.path), ["DCIM/SASYO2694.AAE"])
            XCTAssertEqual(s.deviceOnly.map(\.handle), [3])
            XCTAssertEqual(s.assigned.count, 2)
            XCTAssertTrue(messages.contains { $0.contains("copied directly over PTP") }, "\(messages)")
        }

        // copy: finds the file too, but never certifies.
        let c = source("SASYO2694.AAE")
        let copied = await CatalogScan.check(c, mode: .copyOnly, deadline: Date().addingTimeInterval(20), settle: 0.5)
        guard case .uncertified = copied else { return XCTFail("copy must not certify") }
        XCTAssertEqual(c.deviceOnly.count, 1)

        // A missing photo or video is still an incomplete catalog.
        let m = source("SASY2694.MOV")
        let blocked = await CatalogScan.check(m, mode: .verify, deadline: Date().addingTimeInterval(3), settle: 0.5)
        guard case .uncertified = blocked else { return XCTFail("Missing media must not certify") }
        XCTAssertTrue(m.deviceOnly.isEmpty)
    }

    func testMergePrefersDeliveredItemAndKeepsKnownObjectID() {
        let known = CatalogScan.deviceOnlyFile(.init(handle: 196, path: "DCIM/202612_a/RKWQO9736.AAE", size: 695), generation: "g")
        XCTAssertEqual(known.name, "RKWQO9736.AAE")
        XCTAssertEqual(known.folderPath, ["DCIM", "202612_a"])
        XCTAssertEqual(CatalogScan.merge(received: [], deviceOnly: [known]), [known])
        let late = SourceFile(handle: "g#9", name: known.name, folderPath: known.folderPath, size: 695)
        let merged = CatalogScan.merge(received: [late], deviceOnly: [known])
        XCTAssertEqual(merged.map(\.handle), ["g#9"])
        XCTAssertEqual(merged[0].ptpObjectHandle, 196)
        XCTAssertFalse(merged[0].isDeviceOnly)
    }

    func testObjectPayloadRequiresExactSize() throws {
        let body = Data((0..<20).map { UInt8($0) })
        XCTAssertEqual(try PTP.objectPayload(body, expected: 20), body)
        var framed = Data()
        PTP.append32(&framed, 32); PTP.append16(&framed, PTP.typeData)
        PTP.append16(&framed, PTP.opGetObject); PTP.append32(&framed, 7)
        framed += body
        XCTAssertEqual(try PTP.objectPayload(framed, expected: 20), body)
        XCTAssertThrowsError(try PTP.objectPayload(body, expected: 19))
        XCTAssertThrowsError(try PTP.objectPayload(body + body.prefix(12), expected: 20))
    }

    // .DAT files are not skipped: undelivered ones are copied directly, delivered ones matched.
    @MainActor func testUndeliveredDATIsCopiedDirectlyLikeAnyCompanion() async {
        let t = Source()
        t.handles = [1, 2, 3, 4]
        t.datHandles = [3, 4]
        t.files["DCIM/3.DAT"] = 42
        let result = await CatalogScan.check(t, mode: .verify, deadline: Date().addingTimeInterval(10), settle: 0.5)
        XCTAssertEqual(result, .certified(4))
        XCTAssertEqual(t.assigned["DCIM/3.DAT"], 3)
        XCTAssertEqual(t.deviceOnly.map(\.path), ["DCIM/4.DAT"])
    }

    @MainActor func testExpiredDeadlineOrStalePlanSkipsAllQueries() async {
        let s = Source()
        for (mode, deadline) in [(CatalogScan.Mode.verify, Date.distantPast), (.deferred(0), .distantPast)] {
            let result = await CatalogScan.check(s, mode: mode, deadline: deadline)
            guard case .uncertified = result else { return XCTFail("Unexpected result \(result)") }
        }
        XCTAssertEqual(s.handleCalls, 0)
        XCTAssertTrue(s.infoCalls.isEmpty)
    }

    // Late ImageCaptureCore arrivals during the scan are fine: reconciliation uses the final
    // received catalog. A late extra file the device does not list still blocks.
    @MainActor func testLateArrivalsDuringScanUseFinalCatalog() async {
        for mode in [CatalogScan.Mode.verify, .deferred(1)] {
            let s = Source()
            s.files.removeValue(forKey: "DCIM/2")
            s.afterInfo = { [weak s] h in
                if h == 8 { s?.files["DCIM/2"] = 42; s?.catalogVersion += 1 }
            }
            let result = await CatalogScan.check(s, mode: mode, deadline: .distantFuture)
            XCTAssertEqual(result, .certified(2))
            XCTAssertEqual(s.infoCalls, [1, 8, 2])
        }
        let t = Source()
        t.afterInfo = { [weak t] h in if h == 8 { t?.files["DCIM/7"] = 42; t?.catalogVersion += 1 } }
        let blocked = await CatalogScan.check(t, mode: .verify, deadline: .distantFuture)
        guard case .uncertified = blocked else { return XCTFail("Extra received file must block") }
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
            // Same count, wrong name or wrong size: rejected at once, no waiting for delivery.
            if let size { s.files["DCIM/1"] = size } else { s.files.removeValue(forKey: "DCIM/1"); s.files["DCIM/9"] = 42 }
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
