import Foundation

public struct PlannedFile: Codable, Equatable, Sendable {
    public var recordID: String
    public var handle: String
    public var groupID: String
    public var sourceName: String
    public var relativePath: String
    public var expectedBytes: Int64?
    public var identityKey: String
    public var fingerprint: String?
}

public struct PlannedGroup: Codable, Equatable, Sendable {
    public var id: String
    public var recordIDs: [String]
    public var deleteBlockedReasons: [String]
}

public struct TransferPlan: Codable, Sendable {
    public var device: DeviceInfo
    public var timeZoneID: String
    public var files: [PlannedFile]
    public var groups: [PlannedGroup]
    public var planHash: String

    public var totalKnownBytes: Int64 { files.compactMap(\.expectedBytes).reduce(0, +) }
    public var unknownSizeCount: Int { files.filter { $0.expectedBytes == nil }.count }
    public var largestFile: Int64 { files.compactMap(\.expectedBytes).max() ?? 0 }
}

/// 일부만 가져오기 위한 그룹 단위 선택 조건. 관련 파일 그룹은 쪼개지 않는다.
public struct GroupFilter: Sendable, Equatable {
    /// 이 시각 이후(포함) 촬영된 그룹
    public var since: Date?
    /// 이 시각 이전(미포함) 촬영된 그룹
    public var before: Date?
    /// 폴더 이름(예: 202612_a) 또는 경로(예: DCIM/202612_a)
    public var folder: String?
    /// 조건을 만족하는 그룹 중 오래된 것부터 N개
    public var limit: Int?
    /// 오래된 그룹부터 누적 용량이 이 값을 넘기 직전까지
    public var maxBytes: Int64?
    /// 이 확장자(소문자, 점 없이) 중 하나를 가진 파일이 있는 그룹
    public var extensions: Set<String>?
    /// 화면 녹화로 보이는 파일(영문 대문자 4자+숫자 4자리.MP4)로만 이루어진 그룹
    public var screenRecordingsOnly = false
    /// true면 오래된 순서 대신 작은 그룹부터 고르고 처리한다.
    public var smallestFirst = false

    public init(since: Date? = nil, before: Date? = nil, folder: String? = nil, limit: Int? = nil, maxBytes: Int64? = nil,
                screenRecordingsOnly: Bool = false) {
        self.screenRecordingsOnly = screenRecordingsOnly
        self.since = since
        self.before = before
        self.folder = folder
        self.limit = limit
        self.maxBytes = maxBytes
    }

    public var isEmpty: Bool {
        since == nil && before == nil && folder == nil && limit == nil && maxBytes == nil
            && extensions == nil && !screenRecordingsOnly && !smallestFirst
    }

    static func totalSize(_ g: MediaGroup) -> Int64? {
        var total: Int64 = 0
        for m in g.members {
            guard let s = m.size else { return nil }
            total += s
        }
        return total
    }

    /// iPhone 화면 녹화가 USB로 노출될 때의 이름 형식(예: LYXC9058.MP4). 이름 규칙에 따른 추정이다.
    public static func looksLikeScreenRecording(_ name: String) -> Bool {
        let u = Array(name.uppercased())
        guard u.count == 12, String(u[8...]) == ".MP4" else { return false }
        return u[0..<4].allSatisfy { $0 >= "A" && $0 <= "Z" } && u[4..<8].allSatisfy { $0 >= "0" && $0 <= "9" }
    }

    /// "50GB", "500MB", "1.5TB", "1024"(바이트) 형식. 1GB = 10^9 바이트(Finder 표기와 동일).
    public static func parseSize(_ text: String) -> Int64? {
        let t = text.trimmingCharacters(in: .whitespaces).uppercased()
        let units: [(String, Double)] = [("TB", 1e12), ("GB", 1e9), ("MB", 1e6), ("KB", 1e3), ("T", 1e12), ("G", 1e9), ("M", 1e6), ("K", 1e3), ("B", 1)]
        for (suffix, mult) in units where t.hasSuffix(suffix) {
            guard let v = Double(t.dropLast(suffix.count).trimmingCharacters(in: .whitespaces)), v > 0 else { return nil }
            return Int64(v * mult)
        }
        guard let v = Int64(t), v > 0 else { return nil }
        return v
    }

    public func apply(_ groups: [MediaGroup]) -> [MediaGroup] {
        guard !isEmpty else { return groups }
        var out = groups.filter { g in
            if since != nil || before != nil {
                guard let d = g.date else { return false }
                if let since, d < since { return false }
                if let before, d >= before { return false }
            }
            if let folder {
                let f = folder.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                let match = g.members.contains { m in
                    let path = m.folderPath.joined(separator: "/")
                    return path == f || path.hasPrefix(f + "/") || m.folderPath.contains(f)
                }
                if !match { return false }
            }
            if let extensions {
                let match = g.members.contains { extensions.contains(($0.name as NSString).pathExtension.lowercased()) }
                if !match { return false }
            }
            if screenRecordingsOnly && !g.members.allSatisfy({ Self.looksLikeScreenRecording($0.name) }) { return false }
            return true
        }
        // 기본: 그룹은 날짜 오름차순(날짜 없음은 맨 뒤)이므로 오래된 것부터 고른다.
        // smallestFirst: 크기 오름차순(크기 미상은 맨 뒤), 같은 크기는 기존(날짜) 순서 유지.
        if smallestFirst {
            out = out.enumerated().sorted { a, b in
                switch (Self.totalSize(a.element), Self.totalSize(b.element)) {
                case let (x?, y?) where x != y: return x < y
                case (nil, _?): return false
                case (_?, nil): return true
                default: return a.offset < b.offset
                }
            }.map(\.element)
        }
        if let maxBytes {
            var total: Int64 = 0
            var picked: [MediaGroup] = []
            for g in out {
                let sizes = g.members.map(\.size)
                if sizes.contains(where: { $0 == nil }) { continue } // 크기 미상 그룹은 용량 기준 선택에서 제외
                let size = sizes.compactMap { $0 }.reduce(0, +)
                if total + size > maxBytes { break }                  // 날짜 범위가 끊기지 않도록 여기서 멈춤
                total += size
                picked.append(g)
            }
            out = picked
        }
        if let limit, out.count > limit { out = Array(out.prefix(limit)) }
        return out
    }
}

public enum TransferPlanner {
    /// 원래 파일명을 최대한 보존하면서 안전한 단일 경로 요소로 만든다.
    public static func safeComponent(_ name: String) -> String {
        var s = name.precomposedStringWithCanonicalMapping
        s = String(s.unicodeScalars.map { u -> Character in
            if u == "/" || u == ":" || u == "\\" || u.value < 0x20 || u.value == 0x7f { return "_" }
            return Character(u)
        })
        s = s.trimmingCharacters(in: .whitespaces)
        if s.hasPrefix(".") { s = "_" + s.dropFirst() }
        if s.isEmpty { s = "unnamed" }
        if s.utf8.count > 200 {
            var ext = ""
            if let dot = s.lastIndex(of: "."), s.distance(from: dot, to: s.endIndex) <= 10 {
                ext = String(s[dot...])
            }
            var base = String(s.dropLast(ext.count))
            while base.utf8.count + ext.utf8.count > 200 { base.removeLast() }
            s = base + ext
        }
        return s
    }

    public static func dateFolder(_ date: Date?, timeZone: TimeZone) -> [String] {
        guard let date else { return ["unknown-date"] }
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = timeZone
        let c = cal.dateComponents([.year, .month], from: date)
        guard let y = c.year, let m = c.month else { return ["unknown-date"] }
        return [String(format: "%04d", y), String(format: "%02d", m)]
    }

    public static func recordID(deviceKey: String, relativePath: String) -> String {
        String(SHA256Hasher.hex(of: deviceKey + "\n" + relativePath).prefix(20))
    }

    /// ImageCaptureCore가 전달하지 않은 파일은 선택 조건과 무관하게 맨 앞에 넣는다. 원본을 지울 때 iOS가
    /// 함께 지울 수 있으므로, 어떤 삭제보다 먼저 백업되어 있어야 한다.
    /// media/<device-key>/<YYYY>/<MM>/<group-id>/<파일명>
    public static func makePlan(device: DeviceInfo, files: [SourceFile], timeZone: TimeZone,
                                filter: GroupFilter = GroupFilter()) -> TransferPlan {
        let all = MediaCatalog.group(files)
        let direct = all.filter { $0.members.contains(where: \.isDeviceOnly) }
        let groups = direct + filter.apply(all.filter { !$0.members.contains(where: \.isDeviceOnly) })
        var planned: [PlannedFile] = []
        var plannedGroups: [PlannedGroup] = []
        for g in groups {
            let dir = ["media", device.deviceKey] + dateFolder(g.date, timeZone: timeZone) + [g.id]
            var usedNames: Set<String> = []
            var ids: [String] = []
            for m in g.members {
                var name = safeComponent(m.name)
                if usedNames.contains(name.lowercased()) {
                    var n = 2
                    let ext = (name as NSString).pathExtension
                    let base = (name as NSString).deletingPathExtension
                    while usedNames.contains(name.lowercased()) {
                        name = ext.isEmpty ? "\(base)-\(n)" : "\(base)-\(n).\(ext)"
                        n += 1
                    }
                }
                usedNames.insert(name.lowercased())
                let rel = (dir + [name]).joined(separator: "/")
                let rid = recordID(deviceKey: device.deviceKey, relativePath: rel)
                ids.append(rid)
                planned.append(PlannedFile(recordID: rid, handle: m.handle, groupID: g.id,
                                           sourceName: m.name, relativePath: rel,
                                           expectedBytes: m.size, identityKey: m.identityKey,
                                           fingerprint: m.fingerprint))
            }
            plannedGroups.append(PlannedGroup(id: g.id, recordIDs: ids, deleteBlockedReasons: g.deleteBlockedReasons))
        }
        let hashInput = planned.map {
            "\($0.recordID)|\($0.relativePath)|\($0.expectedBytes.map(String.init) ?? "-")|\($0.identityKey)"
        }.sorted().joined(separator: "\n")
        return TransferPlan(device: device, timeZoneID: timeZone.identifier, files: planned,
                            groups: plannedGroups, planHash: SHA256Hasher.hex(of: hashInput))
    }
}
