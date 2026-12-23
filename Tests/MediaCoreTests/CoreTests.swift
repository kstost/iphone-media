import XCTest
@testable import MediaCore

final class HashingTests: XCTestCase {
    func testKnownVectors() {
        XCTAssertEqual(SHA256Hasher.hex(of: ""), "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
        XCTAssertEqual(SHA256Hasher.hex(of: "abc"), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        XCTAssertEqual(SHA256Hasher.hex(of: "abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq"),
                       "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1")
    }

    func testIncrementalEqualsOneShot() {
        let data = Data((0..<200_003).map { UInt8(truncatingIfNeeded: $0 &* 7) })
        var h = SHA256Hasher()
        var i = 0
        for step in [1, 63, 64, 65, 1000, 4096] where i < data.count {
            let end = min(data.count, i + step)
            h.update(data: data.subdata(in: i..<end))
            i = end
        }
        h.update(data: data.subdata(in: i..<data.count))
        XCTAssertEqual(h.finalizeHex(), SHA256Hasher.hex(of: data))
    }

    func testMillionA() {
        XCTAssertEqual(SHA256Hasher.hex(of: Data(repeating: 0x61, count: 1_000_000)),
                       "cdc76e5c9914fb9281a1c7e284d73e67f1809a48a497200e046d39ccc7112cd0")
    }
}

final class CatalogTests: XCTestCase {
    func file(_ h: String, _ name: String, group: String? = nil, related: String? = nil,
              sidecars: [String] = [], size: Int64? = 10) -> SourceFile {
        SourceFile(handle: h, name: name, folderPath: ["DCIM"], size: size, creationDate: Date(timeIntervalSince1970: 1000),
                   groupUUID: group, relatedUUID: related, sidecarHandles: sidecars)
    }

    func testLivePhotoGroupedByUUID() {
        let groups = MediaCatalog.group([file("1", "IMG_0001.HEIC", group: "A"), file("2", "IMG_0001.MOV", group: "A")])
        XCTAssertEqual(groups.count, 1)
        XCTAssertEqual(groups[0].members.count, 2)
        XCTAssertTrue(groups[0].deleteBlockedReasons.isEmpty)
    }

    func testRelatedUUIDAndSidecarGrouping() {
        let groups = MediaCatalog.group([
            file("1", "IMG_0001.HEIC", related: "R"), file("2", "IMG_0001.MOV", related: "R"),
            file("3", "IMG_0005.HEIC", sidecars: ["4"]), file("4", "IMG_O0005.AAE"),
        ])
        XCTAssertEqual(groups.count, 2)
        XCTAssertTrue(groups.allSatisfy { $0.deleteBlockedReasons.isEmpty })
    }

    func testStemOnlyRelationBlocksDeletion() {
        let groups = MediaCatalog.group([file("1", "IMG_0001.HEIC"), file("2", "IMG_0001.MOV"), file("3", "IMG_0002.JPG")])
        XCTAssertEqual(groups.count, 3, "파일명만 같은 사진과 영상을 임의로 합치지 않는다")
        let blocked = groups.filter { !$0.deleteBlockedReasons.isEmpty }
        XCTAssertEqual(Set(blocked.flatMap { $0.members.map(\.handle) }), ["1", "2"])
    }

    func testEditedStemNormalization() {
        XCTAssertEqual(MediaCatalog.normalizedStem("IMG_E0042.JPG"), "IMG_0042")
        XCTAssertEqual(MediaCatalog.normalizedStem("img_o0042.aae"), "IMG_0042")
        XCTAssertEqual(MediaCatalog.normalizedStem("IMG_EXTRA.JPG"), "IMG_EXTRA")
        XCTAssertEqual(MediaCatalog.normalizedStem("SASYO2694.AAE"), "SASY2694")
        XCTAssertEqual(MediaCatalog.normalizedStem("SASY2694.MOV"), "SASY2694")
        XCTAssertEqual(MediaCatalog.normalizedStem("STYEA1697.DAT"), "STYE1697")
        XCTAssertEqual(MediaCatalog.normalizedStem("IMG_A0042.DAT"), "IMG_0042")
    }

    func testDigestFromDiskMatchesAndKeepsUnsyncedData() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("im-disk-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: url) }
        let data = Data((0..<5_000_001).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        try data.write(to: url) // not synced
        let digest = try IntegrityVerifier.digestFile(at: url, expectedBytes: 5_000_001, fromDisk: true)
        XCTAssertEqual(digest.sha256, SHA256Hasher.hex(of: data))
        XCTAssertEqual(try IntegrityVerifier.digestFile(at: url), digest)
        let fd = open(url.path, O_RDONLY)
        defer { close(fd) }
        XCTAssertTrue(Posix.dropCachedPages(fd: fd, size: Int64(data.count)))
    }

    func testUnknownSizeBlocksDeletion() {
        let groups = MediaCatalog.group([file("1", "A.JPG", size: nil)])
        XCTAssertFalse(groups[0].deleteBlockedReasons.isEmpty)
    }

    func testIdenticalIdentityGroupsAreDisambiguatedAndBlocked() {
        let a = SourceFile(handle: "1", name: "X.JPG", folderPath: ["D"], size: 5, creationDate: Date(timeIntervalSince1970: 1), ptpObjectHandle: 1)
        var b = a
        b.handle = "2"
        b.ptpObjectHandle = 2
        let groups = MediaCatalog.group([a, b])
        XCTAssertEqual(Set(groups.map(\.id)).count, 2)
        XCTAssertTrue(groups.allSatisfy { !$0.deleteBlockedReasons.isEmpty })
    }

    func testSafeComponent() {
        XCTAssertEqual(TransferPlanner.safeComponent("a/b:c.jpg"), "a_b_c.jpg")
        XCTAssertEqual(TransferPlanner.safeComponent(".."), "_.")
        XCTAssertEqual(TransferPlanner.safeComponent(""), "unnamed")
        XCTAssertEqual(TransferPlanner.safeComponent(".hidden"), "_hidden")
        let long = String(repeating: "가", count: 120) + ".HEIC"
        let s = TransferPlanner.safeComponent(long)
        XCTAssertLessThanOrEqual(s.utf8.count, 200)
        XCTAssertTrue(s.hasSuffix(".HEIC"))
    }

    func testPlanIsDeterministicAcrossSessions() {
        let dev = DeviceInfo(rawID: "X", name: "n")
        let f1 = [file("s1#1", "IMG_0001.HEIC", group: "A"), file("s1#2", "IMG_0001.MOV", group: "A")]
        let f2 = [file("s2#9", "IMG_0001.MOV", group: "A"), file("s2#8", "IMG_0001.HEIC", group: "A")]
        let p1 = TransferPlanner.makePlan(device: dev, files: f1, timeZone: TimeZone(identifier: "UTC")!)
        let p2 = TransferPlanner.makePlan(device: dev, files: f2, timeZone: TimeZone(identifier: "UTC")!)
        XCTAssertEqual(Set(p1.files.map(\.recordID)), Set(p2.files.map(\.recordID)))
        XCTAssertEqual(p1.planHash, p2.planHash)
        XCTAssertTrue(p1.files.allSatisfy { $0.relativePath.hasPrefix("media/\(dev.deviceKey)/1970/01/IMG_0001-") })
    }

    func testUnknownDateFolder() {
        XCTAssertEqual(TransferPlanner.dateFolder(nil, timeZone: .current), ["unknown-date"])
    }
}

final class FileSystemTests: XCTestCase {
    var dir: URL!

    override func setUp() {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("im-fs-\(UUID().uuidString)")
        try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    func testDigestSizeMismatchAndSymlink() throws {
        let f = dir.appendingPathComponent("a.bin")
        try Data([1, 2, 3]).write(to: f)
        XCTAssertEqual(try IntegrityVerifier.digestFile(at: f, expectedBytes: 3).bytes, 3)
        XCTAssertThrowsError(try IntegrityVerifier.digestFile(at: f, expectedBytes: 4)) {
            XCTAssertEqual($0 as? VerificationError, .sizeMismatch(expected: 4, actual: 3))
        }
        XCTAssertThrowsError(try IntegrityVerifier.digestFile(at: f, expectedBytes: 0))
        let link = dir.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: f)
        XCTAssertThrowsError(try IntegrityVerifier.digestFile(at: link)) {
            XCTAssertEqual($0 as? VerificationError, .notRegularFile(link.path))
        }
    }

    func testMoveNoClobber() throws {
        let a = dir.appendingPathComponent("a"), b = dir.appendingPathComponent("b"), c = dir.appendingPathComponent("c")
        try Data("A".utf8).write(to: a)
        try Data("B".utf8).write(to: b)
        XCTAssertThrowsError(try Posix.moveNoClobber(from: a, to: b)) {
            XCTAssertEqual($0 as? FSError, .destinationExists(b.path))
        }
        XCTAssertEqual(try Data(contentsOf: b), Data("B".utf8))
        try Posix.moveNoClobber(from: a, to: c)
        XCTAssertEqual(try Data(contentsOf: c), Data("A".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: a.path))
    }

    func testPathSafety() throws {
        XCTAssertThrowsError(try Posix.resolveInside(root: dir, relative: "../x"))
        XCTAssertThrowsError(try Posix.resolveInside(root: dir, relative: "/etc/passwd"))
        XCTAssertThrowsError(try Posix.resolveInside(root: dir, relative: "a//b"))
        XCTAssertNoThrow(try Posix.resolveInside(root: dir, relative: "media/a/b.jpg"))
        // 심볼릭 링크 디렉터리를 통과하지 않는다.
        let outside = dir.appendingPathComponent("outside")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: dir.appendingPathComponent("media"), withDestinationURL: outside)
        XCTAssertThrowsError(try Posix.makeDirectories(root: dir, ["media", "x"]))
    }

    func testFileLockExclusive() throws {
        let url = dir.appendingPathComponent("lock")
        let l1 = try FileLock(url: url, exclusive: true)
        XCTAssertThrowsError(try FileLock(url: url, exclusive: true))
        withExtendedLifetime(l1) {}
    }

    func testVolumeCheckDetectsChange() throws {
        let id = try VolumeGuard.identify(dir)
        XCTAssertNoThrow(try VolumeGuard.check(dir, expected: id))
        var other = id
        other.deviceID &+= 1
        XCTAssertThrowsError(try VolumeGuard.check(dir, expected: other))
        var uuid = id
        uuid.volumeUUID = "SOME-OTHER-UUID"
        XCTAssertThrowsError(try VolumeGuard.check(dir, expected: uuid))
        XCTAssertThrowsError(try VolumeGuard.check(dir.appendingPathComponent("gone"), expected: id))
    }

    func testVolumesPathRequiresMountedVolume() {
        XCTAssertThrowsError(try VolumeGuard.prepareRoot("/Volumes/NoSuchDisk-\(UUID().uuidString)/iPhone", create: true)) {
            XCTAssertEqual(($0 as? MediaError)?.exitCode, .destination)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: "/Volumes/NoSuchDisk"))
    }

    func testFat32Limit() {
        XCTAssertEqual(VolumeGuard.maxFileSize(fileSystem: "msdos"), 4 * 1024 * 1024 * 1024 - 1)
        XCTAssertNil(VolumeGuard.maxFileSize(fileSystem: "apfs"))
    }

    func testManifestReplaysLogAfterCrash() throws {
        let dev = DeviceInfo(rawID: "X", name: "n")
        let plan = TransferPlanner.makePlan(device: dev, files: [
            SourceFile(handle: "h1", name: "A.JPG", size: 3, creationDate: Date(timeIntervalSince1970: 0)),
        ], timeZone: TimeZone(identifier: "UTC")!)
        let m = RunManifest(schemaVersion: 1, runID: "run-1", command: "copy", createdAt: Date(), updatedAt: Date(),
                            device: dev, destRoot: dir.path, volume: try VolumeGuard.identify(dir), timeZoneID: "UTC",
                            planHash: plan.planHash,
                            records: plan.files.map { MediaRecord(planned: $0, deviceKey: dev.deviceKey, session: "s") },
                            groups: [], approvals: [], lastEventSeq: 0)
        let store = try ManifestStore.create(root: dir, manifest: m)
        store.checkpointInterval = 1000 // 스냅샷 없이 로그에만 남는 상황
        var r = store.manifest.records[0]
        r.state = .deleteRequested
        try store.update(r)
        // 끊긴 마지막 줄 시뮬레이션
        let log = dir.appendingPathComponent(".iphone-media/logs/run-1.jsonl")
        let h = try FileHandle(forWritingTo: log)
        h.seekToEndOfFile()
        h.write(Data("{\"seq\":99,\"kind\":\"rec".utf8))
        try h.close()

        let reopened = try ManifestStore.open(root: dir, runID: "run-1")
        XCTAssertEqual(reopened.manifest.records[0].state, .deleteRequested)
        XCTAssertThrowsError(try ManifestStore.open(root: dir, runID: "../evil"))
    }
}

final class FilterTests: XCTestCase {
    func groups() -> [MediaGroup] {
        (1...5).map { i in
            MediaGroup(id: "g\(i)", members: [SourceFile(handle: "\(i)", name: "IMG_\(i).JPG", folderPath: ["DCIM", i <= 3 ? "A" : "B"],
                                                         size: Int64(i) * 1_000_000_000, creationDate: Date(timeIntervalSince1970: Double(i) * 86400))],
                       date: Date(timeIntervalSince1970: Double(i) * 86400), deleteBlockedReasons: [])
        }
    }

    func testMaxSizeTakesOldestContiguous() {
        XCTAssertEqual(GroupFilter(maxBytes: 6_500_000_000).apply(groups()).map(\.id), ["g1", "g2", "g3"])
        XCTAssertEqual(GroupFilter(maxBytes: 500_000_000).apply(groups()).map(\.id), [])
    }

    func testCombinedFilters() {
        XCTAssertEqual(GroupFilter(folder: "B").apply(groups()).map(\.id), ["g4", "g5"])
        XCTAssertEqual(GroupFilter(since: Date(timeIntervalSince1970: 2 * 86400), limit: 2).apply(groups()).map(\.id), ["g2", "g3"])
        XCTAssertEqual(GroupFilter(before: Date(timeIntervalSince1970: 3 * 86400)).apply(groups()).map(\.id), ["g1", "g2"])
    }

    func testScreenRecordingAndExtensionFilters() {
        XCTAssertTrue(GroupFilter.looksLikeScreenRecording("LYXC9058.MP4"))
        XCTAssertTrue(GroupFilter.looksLikeScreenRecording("dtiu5400.mp4"))
        XCTAssertFalse(GroupFilter.looksLikeScreenRecording("IMG_1531.MOV"))
        XCTAssertFalse(GroupFilter.looksLikeScreenRecording("IMG_1234.MP4"))
        XCTAssertFalse(GroupFilter.looksLikeScreenRecording("ABCD12345.MP4"))
        let d = Date(timeIntervalSince1970: 0)
        func g(_ id: String, _ names: [String]) -> MediaGroup {
            MediaGroup(id: id, members: names.enumerated().map { SourceFile(handle: "\(id)\($0.offset)", name: $0.element, size: 1, creationDate: d) },
                       date: d, deleteBlockedReasons: [])
        }
        let gs = [g("rec", ["LYXC9058.MP4"]), g("live", ["IMG_1.HEIC", "IMG_1.MOV"]), g("png", ["IMG_2.PNG"]), g("cam", ["IMG_3.MP4"])]
        XCTAssertEqual(GroupFilter(screenRecordingsOnly: true).apply(gs).map(\.id), ["rec"])
        var f = GroupFilter(); f.extensions = ["mov", "mp4"]
        XCTAssertEqual(f.apply(gs).map(\.id), ["rec", "live", "cam"])
    }

    func testSmallestFirst() {
        // g1..g5 크기 1..5GB, 날짜 오름차순
        var f = GroupFilter(maxBytes: 6_500_000_000)
        f.smallestFirst = true
        XCTAssertEqual(f.apply(groups().reversed()).map(\.id), ["g1", "g2", "g3"])
        var big = groups()
        big[0].members[0].size = 9_000_000_000 // 가장 오래된 그룹이 큼
        XCTAssertEqual(GroupFilter(maxBytes: 6_500_000_000).apply(big).map(\.id), [], "기본(오래된 순)은 큰 그룹에서 멈춤")
        XCTAssertEqual(f.apply(big).map(\.id), ["g2", "g3"], "작은 것부터는 큰 그룹을 건너뛰지 않고 뒤로 보냄")
        var lim = GroupFilter(limit: 2); lim.smallestFirst = true
        XCTAssertEqual(lim.apply(big).map(\.id), ["g2", "g3"])
    }

    func testParseSize() {
        XCTAssertEqual(GroupFilter.parseSize("50GB"), 50_000_000_000)
        XCTAssertEqual(GroupFilter.parseSize("1.5tb"), 1_500_000_000_000)
        XCTAssertEqual(GroupFilter.parseSize("500M"), 500_000_000)
        XCTAssertNil(GroupFilter.parseSize("abc"))
        XCTAssertNil(GroupFilter.parseSize("-5GB"))
    }
}

final class PTPTests: XCTestCase {
    func testCommandEncoding() {
        let d = PTP.getAllObjectHandles()
        XCTAssertEqual([UInt8](d), [24, 0, 0, 0, 1, 0, 0x07, 0x10, 0, 0, 0, 0,
                                    0xff, 0xff, 0xff, 0xff, 0, 0, 0, 0, 0, 0, 0, 0])
    }

    func testParseHandlesWithAndWithoutHeader() throws {
        let payload: [UInt8] = [3, 0, 0, 0, 1, 0, 0, 0, 2, 0, 0, 0, 0xff, 0xff, 0, 0]
        XCTAssertEqual(try PTP.parseHandles(Data(payload)), [1, 2, 0xffff])
        var withHeader: [UInt8] = [UInt8(12 + payload.count), 0, 0, 0, 2, 0, 0x07, 0x10, 5, 0, 0, 0]
        withHeader += payload
        XCTAssertEqual(try PTP.parseHandles(Data(withHeader)), [1, 2, 0xffff])
        XCTAssertEqual(try PTP.parseHandles(Data([0, 0, 0, 0])), [])
    }

    func testParseRejectsMalformed() {
        XCTAssertThrowsError(try PTP.parseHandles(Data([1, 0])))
        XCTAssertThrowsError(try PTP.parseHandles(Data([2, 0, 0, 0, 1, 0, 0, 0])))
    }

    func testResponseCode() {
        XCTAssertEqual(PTP.responseCode(Data([12, 0, 0, 0, 3, 0, 0x01, 0x20, 0, 0, 0, 0])), PTP.responseOK)
        XCTAssertNil(PTP.responseCode(Data([1, 2])))
        XCTAssertNil(PTP.responseCode(nil))
    }
}

final class ReconcileTests: XCTestCase {
    func objectInfo(storage: UInt32 = 0x10001, format: UInt16, size: UInt32, parent: UInt32, name: String, header: Bool) -> Data {
        var d = Data()
        PTP.append32(&d, storage); PTP.append16(&d, format); PTP.append16(&d, 0); PTP.append32(&d, size)
        PTP.append16(&d, 0); PTP.append32(&d, 0); PTP.append32(&d, 0); PTP.append32(&d, 0)
        PTP.append32(&d, 0); PTP.append32(&d, 0); PTP.append32(&d, 0)
        PTP.append32(&d, parent); PTP.append16(&d, 0); PTP.append32(&d, 0); PTP.append32(&d, 0)
        let units = Array(name.utf16) + [0]
        d.append(UInt8(units.count)); for u in units { PTP.append16(&d, u) }
        d.append(0); d.append(0); d.append(0); d.append(0) // capture/mod date/keywords 빈 문자열
        if header {
            var h = Data(); PTP.append32(&h, UInt32(12 + d.count)); PTP.append16(&h, 2); PTP.append16(&h, 0x1008); PTP.append32(&h, 7)
            return h + d
        }
        return d
    }

    func testParseObjectInfo() throws {
        for header in [false, true] {
            let i = try PTP.parseObjectInfo(objectInfo(format: 0x3801, size: 1234, parent: 5, name: "IMG_0001.HEIC", header: header))
            XCTAssertEqual(i.filename, "IMG_0001.HEIC")
            XCTAssertEqual(i.parent, 5)
            XCTAssertEqual(i.knownSize, 1234)
            XCTAssertFalse(i.isFolder)
        }
        XCTAssertNil(try PTP.parseObjectInfo(objectInfo(format: 0x300d, size: 0xFFFF_FFFF, parent: 0, name: "BIG.MP4", header: false)).knownSize)
        XCTAssertThrowsError(try PTP.parseObjectInfo(Data([1, 2, 3])))
    }

    func testReconcile() {
        let infos: [UInt32: PTPObjectInfo] = [
            1: PTPObjectInfo(storageID: 1, format: 0x3001, compressedSize: 0, parent: 0, filename: "DCIM"),
            2: PTPObjectInfo(storageID: 1, format: 0x3001, compressedSize: 0, parent: 1, filename: "100APPLE"),
            3: PTPObjectInfo(storageID: 1, format: 0x3801, compressedSize: 10, parent: 2, filename: "IMG_1.HEIC"),
            4: PTPObjectInfo(storageID: 1, format: 0x300d, compressedSize: 20, parent: 2, filename: "IMG_1.MOV"),
            5: PTPObjectInfo(storageID: 1, format: 0x300d, compressedSize: 0xFFFF_FFFF, parent: 2, filename: "BIG.MP4"),
        ]
        let (files, unresolved) = CatalogReconciler.deviceFiles(infos)
        XCTAssertEqual(Set(files.map(\.path)), ["DCIM/100APPLE/IMG_1.HEIC", "DCIM/100APPLE/IMG_1.MOV", "DCIM/100APPLE/BIG.MP4"])
        XCTAssertTrue(unresolved.isEmpty)
        // MOV를 아직 받지 못한 상태 → 누락으로 잡힌다(개수가 맞아도)
        let partial: [String: Int64?] = ["DCIM/100APPLE/IMG_1.HEIC": 10, "DCIM/100APPLE/BIG.MP4": 5_000_000_000, "DCIM/100APPLE/EXTRA.JPG": 1]
        let r = CatalogReconciler.reconcile(device: files, received: partial)
        XCTAssertEqual(r.missing, ["DCIM/100APPLE/IMG_1.MOV"])
        let full: [String: Int64?] = ["DCIM/100APPLE/IMG_1.HEIC": 10, "DCIM/100APPLE/IMG_1.MOV": 21, "DCIM/100APPLE/BIG.MP4": 5_000_000_000]
        XCTAssertEqual(CatalogReconciler.reconcile(device: files, received: full).sizeMismatch, ["DCIM/100APPLE/IMG_1.MOV"])
        let orphan: [UInt32: PTPObjectInfo] = [9: PTPObjectInfo(storageID: 1, format: 0x3801, compressedSize: 1, parent: 77, filename: "X.JPG")]
        XCTAssertEqual(CatalogReconciler.deviceFiles(orphan).unresolved, ["X.JPG"])
    }
}
