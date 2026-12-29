import Foundation

/// A bounded text scanner, not a browser or XML engine: no JS, CSS, entities,
/// images, stylesheets, links, or other resources are ever evaluated or loaded.
enum EvidenceHTML {
    private struct Frame { let name: String; let hidden, main: Bool }
    private static let voids: Set<String> = ["area","base","br","col","embed","hr","img","input","link","meta","param","source","track","wbr"]
    private static let raw: Set<String> = ["script","style","textarea","title","xmp","iframe","noscript"]
    private static let excluded: Set<String> = ["head","nav","footer","header","aside","form","button","select","dialog","svg","math",
        "audio","video","object","template","pre","code","table","blockquote","figure","canvas"]
    private static let blocks: Set<String> = ["p","div","main","article","section","header","footer","aside","ul","ol","li","table",
        "h1","h2","h3","h4","h5","h6"]
    private static let acceptedRobotTokens: Set<String> = ["all","index","follow","max-snippet:-1","max-image-preview:large",
        "max-image-preview:standard","max-video-preview:-1"]

    private static func isSpace(_ c: UInt8) -> Bool { c == 32 || (9...13).contains(c) }
    private static func isName(_ c: UInt8) -> Bool {
        (65...90).contains(c) || (97...122).contains(c) || (48...57).contains(c) || [45,58,95].contains(c)
    }
    private static func same(_ bytes: [UInt8], _ at: Int, _ needle: [UInt8]) -> Bool {
        guard at + needle.count <= bytes.count else { return false }
        for i in needle.indices {
            let c = bytes[at+i]
            if ((65...90).contains(c) ? c+32 : c) != needle[i] { return false }
        }
        return true
    }
    private static func next(_ bytes: [UInt8], from: Int, needle: [UInt8]) -> Int? {
        var i = from
        while i + needle.count <= bytes.count {
            if bytes[i] == needle[0], same(bytes, i, needle) { return i }
            i += 1
        }
        return nil
    }
    private static func attributes(_ bytes: [UInt8], from: Int, end: Int) -> [String: String]? {
        var i = from, result = [String: String]()
        let keep: Set<String> = ["name","content","itemprop","property","http-equiv","hidden","inert","aria-hidden",
                                  "data-nosnippet","style","id","class","role"]
        while i < end {
            while i < end && isSpace(bytes[i]) { i += 1 }
            if i == end || bytes[i] == 47 { break }
            let a = i
            while i < end && !isSpace(bytes[i]) && ![47,61].contains(bytes[i]) { i += 1 }
            guard i > a else { return nil }
            let key = String(decoding: bytes[a..<i], as: UTF8.self).lowercased()
            while i < end && isSpace(bytes[i]) { i += 1 }
            var value = ""
            if i < end && bytes[i] == 61 {
                i += 1
                while i < end && isSpace(bytes[i]) { i += 1 }
                if i == end { return nil }
                let quote = (bytes[i] == 34 || bytes[i] == 39) ? bytes[i] : 0
                if quote != 0 { i += 1 }
                let start = i
                while i < end && (quote == 0 ? !isSpace(bytes[i]) : bytes[i] != quote) { i += 1 }
                if keep.contains(key) { value = String(decoding: bytes[start..<i], as: UTF8.self).lowercased() }
                if quote != 0 { guard i < end else { return nil }; i += 1 }
            }
            if keep.contains(key) {
                if result[key] != nil { return nil }
                result[key] = value
            }
        }
        return result
    }
    private static func decode(_ data: [UInt8]) -> String {
        let text = String(decoding: data, as: UTF8.self)
        // No entity expansion beyond one character; no DTD or user-defined entity handling.
        let named: [String: String] = ["amp":"&","gt":" ","lt":" ","quot":"\"","apos":"'","nbsp":" ",
            "ndash":"–","mdash":"—","rsquo":"’","lsquo":"‘","ldquo":"“","rdquo":"”","laquo":"«","raquo":"»","hellip":"…"]
        var result = "", i = text.startIndex
        while i < text.endIndex {
            let c = text[i]
            if c == "&" {
                let fragment = text[text.index(after: i)...].prefix(14)
                if let stop = fragment.firstIndex(of: ";") {
                    let name = String(fragment[..<stop]).lowercased()
                    let number = name.hasPrefix("#x") ? UInt32(name.dropFirst(2), radix: 16) :
                        (name.hasPrefix("#") ? UInt32(name.dropFirst(), radix: 10) : nil)
                    if let n = number, let s = Unicode.Scalar(n) { result.unicodeScalars.append(s) }
                    else { result += named[name] ?? " " }
                    i = text.index(after: stop); continue
                }
            }
            result.append(c); i = text.index(after: i)
        }
        return result.unicodeScalars.reduce(into: "") { s, scalar in
            switch scalar.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator: s.append(" ")
            default:
                if scalar == "<" || scalar == ">" { s.append(" ") }
                else { s.unicodeScalars.append(scalar) }
            }
        }
    }
    private static func tokens(_ text: String) -> Set<String> {
        Set(text.lowercased().split { !$0.isLetter && !$0.isNumber }.filter { $0.count >= 3 }.map(String.init))
    }

    static func excerpt(_ data: Data, query: String, until: ContinuousClock.Instant? = nil) -> String? {
        guard data.count <= EvidenceResource.html.maximum, !data.isEmpty,
              let html = String(data: data, encoding: .utf8), !html.contains("\0") else { return nil }
        let lower = html.lowercased()
        guard !["<!entity","<![cdata[","paywall","cf-chl-","challenge-form","verify you are human","captcha required",
                "subscribe to unlock","data-lyrics-container","data-mw-score","<score-partwise","подтвердите, что вы не робот","доступ только по подписке"].contains(where: lower.contains),
              lower.range(of: #"["']isaccessibleforfree["']\s*:\s*["']?false"#, options: .regularExpression) == nil else { return nil }
        let bytes = [UInt8](data), queryWords = tokens(query)
        var stack = [Frame](), p: [UInt8]?, pMain = false, candidates = 0, bestScore = Int.min, best: String?
        func finish() {
            guard let paragraph = p else { return }
            p = nil
            guard candidates < 120 else { return }
            candidates += 1
            let words = decode(paragraph).split(whereSeparator: \.isWhitespace).prefix(220).map(String.init)
            guard words.count >= 4 else { return }
            var overlap = Set<String>(), firstMatch: Int?
            for (index, word) in words.enumerated() {
                let hits = tokens(word).intersection(queryWords)
                if !hits.isEmpty { overlap.formUnion(hits); if firstMatch == nil { firstMatch = index } }
            }
            // Prefer the article body, then relevant visible paragraphs; preserve source order on ties.
            let score = min(8, overlap.count) * 6 + (pMain ? 12 : 0)
            guard score > bestScore else { return }
            let start = min(max(0, (firstMatch ?? 0) - 5), max(0, words.count - 22))
            var kept = [String](), cost = 0
            for word in words.dropFirst(start).prefix(22) {
                guard cost + word.utf8.count + (kept.isEmpty ? 0 : 1) <= 300 else { break }
                cost += word.utf8.count + (kept.isEmpty ? 0 : 1)
                kept.append(word)
            }
            let text = kept.joined(separator: " ")
            guard kept.count >= 4, text.count >= 18 else { return }
            bestScore = score; best = text
        }
        func pop(_ name: String) {
            guard let index = stack.lastIndex(where: { $0.name == name }) else { return }
            if stack[index...].contains(where: { $0.name == "p" }) { finish() }
            stack.removeSubrange(index...)
        }
        let commentStart = Array("<!--".utf8), commentEnd = Array("-->".utf8)
        var i = 0, checkpoint = 0
        while i < bytes.count {
            if i >= checkpoint {
                if Task.isCancelled || until.map({ ContinuousClock.now >= $0 }) == true { return nil }
                checkpoint = i + 4096
            }
            if bytes[i] != 60 {
                let s = i
                while i < bytes.count && bytes[i] != 60 { i += 1 }
                if let count = p?.count, count < 4096, stack.last?.hidden == false {
                    p?.append(contentsOf: bytes[s..<min(i, s+4096-count)])
                }
                continue
            }
            if same(bytes, i, commentStart) {
                guard let end = next(bytes, from: i+4, needle: commentEnd) else { return nil }
                i = end+3; continue
            }
            var j = i+1, quote: UInt8 = 0
            while j < bytes.count && j-i < 8192 {
                let c = bytes[j]
                if quote != 0 { if c == quote { quote = 0 } }
                else if c == 34 || c == 39 { quote = c } else if c == 62 { break }
                j += 1
            }
            guard j < bytes.count, bytes[j] == 62, quote == 0 else { return nil }
            var k = i+1; i = j+1
            if k == j || bytes[k] == 33 || bytes[k] == 63 { continue }
            let closing = bytes[k] == 47
            if closing { k += 1 }
            let n = k; while k < j && isName(bytes[k]) { k += 1 }
            guard n < k else { continue }
            let name = String(decoding: bytes[n..<k], as: UTF8.self).lowercased()
            if closing { pop(name); continue }
            guard let at = attributes(bytes, from: k, end: j) else { return nil }
            if name == "meta" {
                let key = at["name"] ?? at["property"] ?? "", content = at["content"] ?? ""
                if ["robots","googlebot","aura-websearch","bingbot"].contains(key) {
                    let list = content.split { $0.isWhitespace || $0 == "," || $0 == ";" }.map(String.init)
                    if list.isEmpty || !list.allSatisfy(acceptedRobotTokens.contains) { return nil }
                }
                if key == "content-signal" || at["http-equiv"] == "refresh" ||
                    (at["itemprop"] == "isaccessibleforfree" && content != "true") { return nil }
            }
            if raw.contains(name) {
                let endTag = Array(("</" + name + ">").utf8)
                guard let end = next(bytes, from: i, needle: endTag) else { return nil }
                i = end + endTag.count; continue
            }
            if voids.contains(name) {
                if name == "br", let count = p?.count, count < 4096 { p?.append(32) }
                continue
            }
            if blocks.contains(name) && p != nil { pop("p") }
            guard stack.count < 128 else { return nil }
            let label = (at["class"] ?? "") + " " + (at["id"] ?? "")
            let hidden = stack.last?.hidden == true || excluded.contains(name) || at["hidden"] != nil ||
                at["inert"] != nil || at["data-nosnippet"] != nil || at["aria-hidden"] == "true" || at["style"] != nil ||
                ["navigation","complementary","banner","contentinfo","dialog"].contains(at["role"] ?? "") ||
                ["sidebar","cookie-banner","mw-edit","visually-hidden","sr-only","screen-reader"].contains(where: label.contains)
            let main = stack.last?.main == true || name == "main" || name == "article" || at["id"] == "mw-content-text"
            stack.append(.init(name: name, hidden: hidden, main: main))
            if name == "p" && !hidden { p = []; pMain = main }
        }
        finish()
        return best
    }
}
