import Foundation

/// 관련 파일 그룹(Live Photo, RAW+JPEG, 편집본/AAE 등).
public struct MediaGroup: Codable, Equatable, Sendable {
    public var id: String
    public var members: [SourceFile]
    public var date: Date?
    /// 비어 있지 않으면 복사는 하되 삭제는 차단한다.
    public var deleteBlockedReasons: [String]
}

public enum MediaCatalog {
    /// 파일명 stem 정규화. 편집본(IMG_E0001)과 원본 보조(IMG_O0001)는 IMG_0001로 본다.
    /// 임의 접두어도 같은 규칙을 따른다(SASY2694.MOV의 보조 파일은 SASYO2694.AAE, STYE1697은 STYEA1697.DAT).
    /// 끼어든 글자는 종류를 가리지 않는다. 잘못 묶어도 삭제가 막힐 뿐이다.
    /// 이는 '보조 힌트'로만 사용하며 그룹 병합에는 쓰지 않는다.
    public static func normalizedStem(_ name: String) -> String {
        var stem = name
        if let dot = stem.lastIndex(of: "."), dot != stem.startIndex { stem = String(stem[..<dot]) }
        stem = stem.uppercased()
        if stem.hasPrefix("IMG_"), let mark = stem.dropFirst(4).first, mark >= "A" && mark <= "Z" {
            let rest = stem.dropFirst(5)
            if !rest.isEmpty && rest.allSatisfy(\.isNumber) { stem = "IMG_" + rest }
        } else {
            let c = Array(stem)
            if c.count == 9, c[0..<5].allSatisfy({ $0 >= "A" && $0 <= "Z" }),
               c[5...].allSatisfy({ $0 >= "0" && $0 <= "9" }) {
                stem = String(c[0..<4] + c[5...])
            }
        }
        return stem
    }

    /// API가 제공하는 연관 정보(sidecar, paired RAW, group/related UUID)로만 그룹을 만든다.
    /// 파일명 stem만 같은 별도 그룹은 병합하지 않고 양쪽 모두 삭제를 차단한다.
    public static func group(_ files: [SourceFile]) -> [MediaGroup] {
        var parent = Array(files.indices)
        func find(_ i: Int) -> Int {
            var i = i
            while parent[i] != i { parent[i] = parent[parent[i]]; i = parent[i] }
            return i
        }
        func union(_ a: Int, _ b: Int) {
            let ra = find(a), rb = find(b)
            if ra != rb { parent[max(ra, rb)] = min(ra, rb) }
        }

        var byHandle: [String: Int] = [:]
        for (i, f) in files.enumerated() { byHandle[f.handle] = i }

        var byToken: [String: Int] = [:]
        for (i, f) in files.enumerated() {
            for h in f.sidecarHandles + [f.pairedRawHandle].compactMap({ $0 }) {
                if let j = byHandle[h] { union(i, j) }
            }
            // groupUUID와 relatedUUID는 의미가 SDK/기기별로 다를 수 있어 넓게 묶는다.
            // 과도한 병합은 삭제를 더 보수적으로 만들 뿐이지만, 누락은 데이터 손실로 이어질 수 있다.
            for token in [f.groupUUID, f.relatedUUID].compactMap({ $0 }).filter({ !$0.isEmpty }) {
                if let j = byToken[token] { union(i, j) } else { byToken[token] = i }
            }
        }

        var components: [Int: [Int]] = [:]
        for i in files.indices { components[find(i), default: []].append(i) }

        // 같은 폴더·같은 stem인데 API상 다른 그룹 → 관계 불명확.
        var stemOwners: [String: Set<Int>] = [:]
        for (root, members) in components {
            for i in members {
                let key = files[i].folderPath.joined(separator: "/") + "/" + normalizedStem(files[i].name)
                stemOwners[key, default: []].insert(root)
            }
        }
        var ambiguousRoots: Set<Int> = []
        for owners in stemOwners.values where owners.count > 1 { ambiguousRoots.formUnion(owners) }

        var groups: [MediaGroup] = []
        for (root, memberIdx) in components {
            let members = memberIdx.map { files[$0] }.sorted { a, b in
                if a.isSidecarOnly != b.isSidecarOnly { return !a.isSidecarOnly }
                return a.name.localizedStandardCompare(b.name) == .orderedAscending
            }
            var reasons: [String] = []
            if ambiguousRoots.contains(root) {
                reasons.append("Relationship to other files with the same name (stem) cannot be confirmed via the API")
            }
            for m in members {
                if m.size == nil { reasons.append("\(m.name): size not reported by device") }
                if m.isDeviceOnly { reasons.append("\(m.name): not delivered by ImageCaptureCore (backed up over PTP only)") }
                if m.name.isEmpty { reasons.append("Contains an item with no name") }
            }
            let date = members.compactMap(\.creationDate).min()
            let primary = members.first?.name ?? "unnamed"
            let digest = SHA256Hasher.hex(of: members.map(\.identityKey).sorted().joined(separator: "\n"))
            var stem = primary
            if let dot = stem.lastIndex(of: "."), dot != stem.startIndex { stem = String(stem[..<dot]) }
            let id = TransferPlanner.safeComponent(stem) + "-" + digest.prefix(8)
            groups.append(MediaGroup(id: id, members: members, date: date, deleteBlockedReasons: reasons))
        }

        groups.sort { a, b in
            switch (a.date, b.date) {
            case let (x?, y?) where x != y: return x < y
            case (nil, _?): return false
            case (_?, nil): return true
            default:
                if a.id != b.id { return a.id < b.id }
                return (a.members.first?.ptpObjectHandle ?? 0) < (b.members.first?.ptpObjectHandle ?? 0)
            }
        }

        // 내용 식별 키가 완전히 같은 그룹(진짜 중복)은 순서대로 접미사를 붙여 구분한다.
        var counts: [String: Int] = [:]
        for g in groups { counts[g.id, default: 0] += 1 }
        var seen: [String: Int] = [:]
        for i in groups.indices where counts[groups[i].id]! > 1 {
            let base = groups[i].id
            let n = (seen[base] ?? 0) + 1
            seen[base] = n
            if n > 1 { groups[i].id = base + "-\(n)" }
            groups[i].deleteBlockedReasons.append("Another group has the same identifying information")
        }
        return groups
    }
}
