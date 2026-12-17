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

    @MainActor func testUnlistedParentRequiresTwoReadsAndFullPathMatch() async throws {
        var calls: [UInt32] = []
        let infos = try await CatalogScan.read([1], deadline: .distantFuture) { h, _ in
            calls.append(h)
            return h == 1 ? Self.item("A.MOV", 8) : Self.item("DCIM", .max, folder: true)
        }
        XCTAssertEqual(calls, [1, 8, 8])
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

    @MainActor func testParentChangeAndDeadlineBlockCertification() async {
        for expired in [false, true] {
            var calls = 0
            do {
                _ = try await CatalogScan.read([1], deadline: expired ? .distantPast : .distantFuture) { h, _ in
                    calls += 1
                    return h == 1 ? Self.item("a", 8) : Self.item("folder\(calls)", 0, folder: true)
                }
                XCTFail("Unexpected success")
            } catch { XCTAssertEqual(calls, expired ? 0 : 3) }
        }
    }
}
