import Foundation
import MediaCore

enum Arguments {
    static let commands: Set<String> = ["devices", "ptp-info", "list", "plan", "copy", "verify", "move", "delete", "resume"]

    static let usage = """
    iphone-media — back up photos and videos from a USB-connected iPhone to a Mac or
                   external drive, and delete from the iPhone only items that passed verification

    ────────────────────────────────────────────────────────────────────────
    BEFORE YOU START
    ────────────────────────────────────────────────────────────────────────
      1. Connect the iPhone with a data-capable USB cable.
      2. Unlock the iPhone and accept 'Trust This Computer'.
      3. While working, set iPhone Settings > Display & Brightness > Auto-Lock to 'Never'.
         (iOS blocks USB access when the phone locks. Restore it afterwards.)
      4. Close Photos or Image Capture if they open automatically.
      Requirements: macOS 14 or later. No external programs or packages needed.

    ────────────────────────────────────────────────────────────────────────
    COMMANDS
    ────────────────────────────────────────────────────────────────────────
      devices
          Lists connected iPhones/cameras and their device keys. Pass the device key (or its
          first 4+ characters, or the device name) to --device in later commands. The last
          4 characters of the device key are the value for --auto-delete.
          e.g. iphone-media devices

      ptp-info [--device <ID>]
          Read-only diagnostics. Asks the device which PTP operations it supports
          (GetDeviceInfo), times GetObjectHandles and a sample of GetObjectInfo calls, and
          tries one bulk GetObjectPropList request. Copies and deletes nothing.
          e.g. iphone-media ptp-info --device 4705

      list [--device <ID>] [selection options]
          Shows the files exposed over USB, grouped by related files (Live Photo, RAW+JPEG,
          edit AAE, etc.). Groups whose relationships are unclear and that therefore cannot be
          deleted are marked [deletion blocked: reason]. Read-only. The file count may differ
          from the number of items in the Photos app.
          e.g. iphone-media list --device 4705 --screen-recordings

      plan [--device <ID>] --dest <path> [selection options]
          Shows the number of files to copy, estimated size, free space at the destination,
          file system, number of paths that already exist, and groups whose deletion would be
          blocked. Writes and deletes nothing.
          e.g. iphone-media plan --device 4705 --dest ~/Pictures/iphone-backup --max-size 20GB

      copy [--device <ID>] --dest <path> [selection options]
          Copies the selected files only (originals stay on the iPhone). Each file is
          downloaded to a staging folder, checked by size and SHA-256, synced, moved into
          place without overwriting, then re-hashed (V2). Prints a Run ID at the end
          (used by verify/delete/resume).
          e.g. iphone-media copy --device 4705 --dest /Volumes/Archive/iPhone

      move --device <ID> --dest <path> [selection options] [deletion options]
          Copies, then deletes from the iPhone the groups that passed verification.
          Default: copy everything → no deletion if anything failed → typed confirmation →
          delete group by group.
          --each: copy → verify → delete each group immediately (requires --auto-delete).
          --dry-run: shows only the plan and deletion candidates; downloads and deletes nothing.
          e.g. iphone-media move --device 4705 --dest ~/Pictures/iphone-backup --max-size 5GB --dry-run
               iphone-media move --device 4705 --dest ~/Pictures/iphone-backup --max-size 5GB
               iphone-media move --device 4705 --dest ~/Pictures/iphone-backup \\
                   --screen-recordings --smallest-first --max-size 10GB \\
                   --each --auto-delete E395

      delete --device <ID> --dest <path> --run <RUN_ID> [--dry-run] [deletion options]
          Deletes from the iPhone only the items backed up by an earlier copy/move run (Run ID).
          The run record is matched again against the current iPhone catalog; items that
          cannot be matched are never deleted.
          e.g. iphone-media delete --device 4705 --dest ~/Pictures/iphone-backup \\
                   --run 20261217-213216-b299 --dry-run

      verify --dest <path> --run <RUN_ID>
          Re-hashes the backed-up files and checks them against the run record. No iPhone
          needed. Returns exit code 5 on any mismatch or missing file.
          e.g. iphone-media verify --dest ~/Pictures/iphone-backup --run 20261217-213216-b299

      resume --dest <path> --run <RUN_ID> [--device <ID>]
          Continues an interrupted copy (never deletes). Earlier deletions whose outcome is
          unknown are not retried automatically.
          e.g. iphone-media resume --dest ~/Pictures/iphone-backup --run 20261217-213216-b299

      Run IDs: ls <dest>/.iphone-media/manifests/   (file name without .json)

    ────────────────────────────────────────────────────────────────────────
    COMMON OPTIONS
    ────────────────────────────────────────────────────────────────────────
      --device <ID>             Full device key, its first 4+ characters, or the device name.
                                Optional for list/plan/copy if only one device is connected.
                                Required for move/delete.
      --dest <path>             Storage root. For /Volumes/<disk>/… paths the disk must really
                                be mounted (if it is not, nothing is written to the system disk).
                                Keep it outside any working folder (e.g. ~/Pictures/…, an
                                external drive).
      --run <RUN_ID>            Run ID printed by copy/move (for verify/delete/resume).
      --json                    Write results as JSON to stdout (progress goes to stderr).
      --catalog-timeout <s>     Maximum time for receiving and reconciling the iPhone catalog
                                (default 900). If reconciliation does not finish in time, that
                                run deletes nothing.
      --discovery-timeout <s>   Device discovery time (default 30).
      --session-timeout <s>     Session open time (default 60).
      -h, --help                Show this help.
      -v, --version             Print the version (e.g. iphone-media 0.3.0 (build 5)).

    ────────────────────────────────────────────────────────────────────────
    SELECTION OPTIONS (list / plan / copy / move — by group of related files, combinable)
    ────────────────────────────────────────────────────────────────────────
      --max-size <size>         Cumulative size limit, e.g. 500MB, 20GB, 1.5TB (1GB = 10^9 bytes).
                                Stops at the first group that would exceed it (groups of
                                unknown size are excluded).
      --since <YYYY-MM-DD>      From midnight of this date (inclusive), Mac local time.
      --before <YYYY-MM-DD>     Before midnight of this date (exclusive).
                                With a date range, files without a date are excluded.
      --folder <name>           iPhone folder, e.g. 202612_a or DCIM/202612_a
      --ext <ext,...>           Groups containing a file with one of these extensions,
                                e.g. mp4, mov,mp4, heic,jpg
      --screen-recordings       Only files that look like screen recordings (guessed from the
                                name pattern ABCD1234.MP4). Check the selection with list first.
      --limit <N>               At most N groups.
      --smallest-first          Pick and process the smallest groups first instead of the oldest.
                                With --max-size, this fits the most files into the same size.
      The default order is oldest group first.

    ────────────────────────────────────────────────────────────────────────
    DELETION OPTIONS (move / delete)
    ────────────────────────────────────────────────────────────────────────
      --dry-run                 Show deletion candidates and block reasons only
                                (move also downloads nothing).
      --auto-delete <4 chars>   Delete without the typed confirmation. The value is the last
                                4 characters of the device key (e.g. E395); if it does not
                                match the connected device, nothing is deleted.
                                Without it, you must type 'DELETE <file count> <4 chars>'.
      --each                    (move only, requires --auto-delete) Delete each group right
                                away, freeing iPhone space immediately. Stops everything at
                                the first failure or mismatch.
      --full-verify             Re-read the whole iPhone original and compare SHA-256 (default).
      --prefer-fingerprint      Accept matching Apple fingerprints. If unavailable or different,
                                re-read the whole original and compare SHA-256.
      --trust-transfer          Skip reading the original. Transfer checks and a local re-hash
                                cannot detect an original with the same name and size but
                                different content. Choose only one verification option.

    ────────────────────────────────────────────────────────────────────────
    ALWAYS CHECKED BEFORE DELETING (any failure skips that group or the whole run)
    ────────────────────────────────────────────────────────────────────────
      • iPhone catalog completeness: every file the iPhone reports over PTP (folder, name,
        size) is checked, file by file, against the received catalog. move runs this check
        first and copies/deletes only after it passes; if it fails, move stops without
        copying anything (use copy to back up without deleting). delete stops as well.
        (The iPhone is queried once per file: about 4 minutes for ~18,700 objects.)
        Small companion files (e.g. an edit .AAE or a .DAT) that the iPhone lists but ImageCaptureCore
        does not deliver are copied directly over PTP, always first and whatever selection
        options are used; they and files related to them by
        name stay on the iPhone. A missing photo or video fails the check.
        If it is unknown which photo or video such a file belongs to, nothing is deleted
        unless that file is backed up in the same run.
      • Backup re-hash (read from the disk, not memory) matches the record, and the device did not store the file under a
        different name or format
      • Right before deleting, the group's members in the iPhone's latest catalog match the
        plan (a late-arriving MOV/AAE blocks the group)
      • Same iPhone, still connected, unlocked, delete capability present, same destination disk
      • If a group is only partly deleted or the outcome is unknown, all further deletions
        stop and nothing is retried automatically

    ────────────────────────────────────────────────────────────────────────
    STORAGE LAYOUT
    ────────────────────────────────────────────────────────────────────────
      <dest>/media/<device-key>/<YYYY>/<MM>/<group-id>/<original file name>
      <dest>/.iphone-media/manifests/<RUN_ID>.json   run record (per-file state, hash, verification method)
      <dest>/.iphone-media/logs/<RUN_ID>.jsonl       state-change log
      <dest>/.iphone-media/quarantine/                failed temporary files (kept, not deleted)
      ~/.iphone-media/log.txt                         operation log of every run: screen output plus
                                                      device, catalog, transfer, hash and delete
                                                      details (rotated to log.1.txt at 50 MB)
      Running the same command again never overwrites existing backups; identical files are
      left as they are.

    ────────────────────────────────────────────────────────────────────────
    CAUTIONS
    ────────────────────────────────────────────────────────────────────────
      • If iCloud Photos is on, deletions propagate to iCloud and your other devices.
      • Deletion is permanent: items deleted over USB do not go to Recently Deleted.
      • After each deletion the tool checks the iPhone object list. Missing unrelated
        objects or uncertain results stop further deletion. No delete is retried automatically.
      • Originals stored only in iCloud, Hidden/Locked albums, and albums, favorites or edit
        history are not exposed over USB and may not be backed up.
      • Keep a second backup of important photos on another storage device.
      • If you see "Please unlock", turn the iPhone screen off and on and unlock it
        (waits up to 180 seconds). If the device is still not found, reconnect the cable.

    ────────────────────────────────────────────────────────────────────────
    EXIT CODES
    ────────────────────────────────────────────────────────────────────────
      0 success   2 invalid arguments   3 device/permission/locked   4 catalog
      5 copy/verification failed   6 destination disk/record error
      7 deletion failed/blocked/unknown   130 interrupted by user (Ctrl+C)
    """

    enum ParseResult {
        case help
        case version
        case options(CommandOptions)
    }

    /// 실행 파일에 포함된 Info.plist(__TEXT,__info_plist)에서 버전을 읽는다. 버전의 원본은 Info.plist 하나뿐이다.
    static var versionString: String {
        let info = Bundle.main.infoDictionary ?? [:]
        let short = info["CFBundleShortVersionString"] as? String
        let build = info["CFBundleVersion"] as? String
        guard let short else { return "iphone-media (no version information: build without embedded Info.plist)" }
        return "iphone-media \(short)" + (build.map { " (build \($0))" } ?? "")
    }

    static func parse(_ args: [String]) throws -> ParseResult {
        guard let first = args.first else { return .help }
        if first == "-h" || first == "--help" || first == "help" { return .help }
        if first == "--version" || first == "-v" || first == "version" { return .version }
        guard commands.contains(first) else { throw MediaError.usage("Unknown command: \(first)") }
        var o = CommandOptions(command: first)
        var i = 1
        func value(_ flag: String) throws -> String {
            i += 1
            guard i < args.count, !args[i].hasPrefix("--") else { throw MediaError.usage("\(flag) requires a value") }
            return args[i]
        }
        func seconds(_ flag: String) throws -> TimeInterval {
            let v = try value(flag)
            guard let s = TimeInterval(v), s > 0 else { throw MediaError.usage("Invalid value for \(flag): \(v)") }
            return s
        }
        func day(_ flag: String) throws -> Date {
            let v = try value(flag)
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX")
            f.timeZone = TimeZone.current
            f.dateFormat = "yyyy-MM-dd"
            f.isLenient = false
            guard let d = f.date(from: v) else { throw MediaError.usage("\(flag) date must be in YYYY-MM-DD format: \(v)") }
            return d
        }
        while i < args.count {
            let a = args[i]
            switch a {
            case "--device": o.device = try value(a)
            case "--dest": o.dest = try value(a)
            case "--run": o.runID = try value(a)
            case "--json": o.json = true
            case "--dry-run": o.dryRun = true
            case "--max-size":
                let v = try value(a)
                guard let n = GroupFilter.parseSize(v) else { throw MediaError.usage("Invalid value for --max-size: \(v) (e.g. 50GB)") }
                o.filter.maxBytes = n
            case "--since": o.filter.since = try day(a)
            case "--before": o.filter.before = try day(a)
            case "--folder": o.filter.folder = try value(a)
            case "--limit":
                let v = try value(a)
                guard let n = Int(v), n > 0 else { throw MediaError.usage("Invalid value for --limit: \(v)") }
                o.filter.limit = n
            case "--ext":
                let exts = Set(try value(a).lowercased().split(separator: ",")
                    .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: ". ")) }.filter { !$0.isEmpty })
                guard !exts.isEmpty else { throw MediaError.usage("--ext value is empty") }
                o.filter.extensions = exts
            case "--screen-recordings": o.filter.screenRecordingsOnly = true
            case "--smallest-first": o.filter.smallestFirst = true
            case "--catalog-timeout": o.catalogTimeout = try seconds(a)
            case "--discovery-timeout": o.discoveryTimeout = try seconds(a)
            case "--session-timeout": o.sessionTimeout = try seconds(a)
            case "-h", "--help": return .help
            case "--version": return .version
            case "--each": o.each = true
            case "--full-verify": o.fullVerify = true
            case "--prefer-fingerprint": o.preferFingerprint = true
            case "--trust-transfer": o.trustTransfer = true
            case "--auto-delete":
                let v = try value(a)
                guard v.count == 4, v.allSatisfy({ $0.isHexDigit }) else {
                    throw MediaError.usage("--auto-delete takes the last 4 characters of the device key (e.g. device key 470560b9e395 → E395)")
                }
                o.autoDeleteDeviceID = v.uppercased()
            case "--yes", "-y":
                throw MediaError.usage("--yes is not supported. For automatic deletion use --auto-delete <last 4 characters of device key>.")
            default: throw MediaError.usage("Unknown option: \(a)")
            }
            i += 1
        }
        try validate(o)
        return .options(o)
    }

    static func validate(_ o: CommandOptions) throws {
        let needsDest: Set<String> = ["plan", "copy", "verify", "move", "delete", "resume"]
        let needsRun: Set<String> = ["verify", "delete", "resume"]
        if needsDest.contains(o.command) && o.dest == nil { throw MediaError.usage("\(o.command) requires --dest") }
        if needsRun.contains(o.command) && o.runID == nil { throw MediaError.usage("\(o.command) requires --run") }
        if ["move", "delete"].contains(o.command) && o.device == nil {
            throw MediaError.usage("\(o.command) requires --device (deletion never auto-selects the first device)")
        }
        if o.dryRun && !["move", "delete", "copy"].contains(o.command) {
            throw MediaError.usage("--dry-run can only be used with copy/move/delete")
        }
        if o.each && (o.command != "move" || o.autoDeleteDeviceID == nil || o.dryRun) {
            throw MediaError.usage("--each can only be used with move together with --auto-delete (not with --dry-run)")
        }
        if o.preferFingerprint && !["move", "delete"].contains(o.command) {
            throw MediaError.usage("--prefer-fingerprint can only be used with move/delete")
        }
        if [o.fullVerify, o.preferFingerprint, o.trustTransfer].filter({ $0 }).count > 1 {
            throw MediaError.usage("Choose only one of --full-verify, --prefer-fingerprint or --trust-transfer")
        }
        if o.trustTransfer && !["move", "delete"].contains(o.command) {
            throw MediaError.usage("--trust-transfer can only be used with move/delete")
        }
        if o.fullVerify && !["move", "delete"].contains(o.command) {
            throw MediaError.usage("--full-verify can only be used with move/delete")
        }
        if o.autoDeleteDeviceID != nil && !["move", "delete"].contains(o.command) {
            throw MediaError.usage("--auto-delete can only be used with move/delete")
        }
        if o.command == "copy" && o.dryRun {
            throw MediaError.usage("For a copy dry run, use the 'plan' command")
        }
    }
}
