import CryptoKit
import Foundation

public func sha(_ d: Data) -> String {
    SHA256.hash(data: d).map { String(format: "%02x", $0) }.joined()
}

/// Edits one member of a JSON document in place, leaving every other byte alone.
/// Re-serialising would reorder keys and drop comments in files the user owns.
struct JSONSurgery {
    private(set) var b: [UInt8]
    init(_ data: Data) { b = Array(data) }
    var data: Data { Data(b) }

    private struct Member { var key: Range<Int>; var value: Range<Int>; var prevComma: Int?; var nextComma: Int? }

    func value(at path: [String]) -> Data? {
        locate(path).map { Data(b[$0.value]) }
    }

    /// raw == nil removes the member. Returns false when the parent object does not exist.
    mutating func set(_ raw: Data?, at path: [String]) -> Bool {
        if let m = locate(path) {
            if let raw {
                b.replaceSubrange(m.value, with: raw)
            } else if let c = m.nextComma {
                b.removeSubrange(m.key.lowerBound..<skipSpace(c + 1))
            } else {
                b.removeSubrange((m.prevComma ?? m.key.lowerBound)..<m.value.upperBound)
            }
            return true
        }
        guard let raw else { return true }
        let open: Int
        if path.count == 1 { open = skipSpace(0) }
        else if let parent = locate(Array(path.dropLast())) { open = parent.value.lowerBound }
        else { return false }
        guard open < b.count, b[open] == UInt8(ascii: "{"),
              let key = try? JSONSerialization.data(withJSONObject: path.last!, options: [.fragmentsAllowed, .withoutEscapingSlashes])
        else { return false }
        let empty = b[min(skipSpace(open + 1), b.count - 1)] == UInt8(ascii: "}")
        b.insert(contentsOf: Array("\n  ".utf8) + key + Array(": ".utf8) + raw + Array((empty ? "\n" : ",").utf8), at: open + 1)
        return true
    }

    private func locate(_ path: [String]) -> Member? {
        var at = skipSpace(0)
        var found: Member?
        for key in path {
            guard let m = member(key, objectAt: at) else { return nil }
            found = m
            at = m.value.lowerBound
        }
        return found
    }

    private func member(_ name: String, objectAt start: Int) -> Member? {
        guard start < b.count, b[start] == UInt8(ascii: "{") else { return nil }
        var i = skipSpace(start + 1), prev: Int?
        while i < b.count, b[i] == UInt8(ascii: "\"") {
            let keyEnd = skipValue(i)
            let colon = skipSpace(keyEnd)
            guard colon < b.count, b[colon] == UInt8(ascii: ":") else { return nil }
            let vs = skipSpace(colon + 1), ve = skipValue(vs)
            let after = skipSpace(ve)
            let comma = after < b.count && b[after] == UInt8(ascii: ",") ? after : nil
            let key = try? JSONSerialization.jsonObject(with: Data(b[i..<keyEnd]), options: .fragmentsAllowed) as? String
            if key == name { return Member(key: i..<keyEnd, value: vs..<ve, prevComma: prev, nextComma: comma) }
            guard let comma else { return nil }
            prev = comma
            i = skipSpace(comma + 1)
        }
        return nil
    }

    private func skipSpace(_ from: Int) -> Int {
        var i = from
        while i < b.count {
            switch b[i] {
            case 32, 9, 10, 13, 0xEF, 0xBB, 0xBF: i += 1
            case UInt8(ascii: "/") where i + 1 < b.count && b[i + 1] == UInt8(ascii: "/"):
                while i < b.count, b[i] != 10 { i += 1 }
            case UInt8(ascii: "/") where i + 1 < b.count && b[i + 1] == UInt8(ascii: "*"):
                i += 2
                while i + 1 < b.count, !(b[i] == UInt8(ascii: "*") && b[i + 1] == UInt8(ascii: "/")) { i += 1 }
                i = min(i + 2, b.count)
            default: return i
            }
        }
        return i
    }

    private func skipValue(_ from: Int) -> Int {
        var i = from, depth = 0
        while i < b.count {
            switch b[i] {
            case UInt8(ascii: "\""):
                i += 1
                while i < b.count, b[i] != UInt8(ascii: "\"") { i += b[i] == UInt8(ascii: "\\") ? 2 : 1 }
                i = min(i + 1, b.count)
                if depth == 0 { return i }
            case UInt8(ascii: "{"), UInt8(ascii: "["): depth += 1; i += 1
            case UInt8(ascii: "}"), UInt8(ascii: "]"):
                if depth == 0 { return i }
                depth -= 1; i += 1
                if depth == 0 { return i }
            case UInt8(ascii: "/") where depth > 0 && skipSpace(i) > i: i = skipSpace(i)
            case UInt8(ascii: ","), 32, 9, 10, 13:
                if depth == 0 { return i }
                i += 1
            default: i += 1
            }
        }
        return i
    }
}
