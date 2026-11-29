import Foundation
import AVFoundation
import Vision
import CoreGraphics
import ImageIO
import Accelerate

// MARK: - Redaction
//
// Samples frames out of a clip, runs Vision text recognition on each, matches the
// recognised text against the sensitive-data patterns below, and turns the hits into
// time-windowed boxes in canvas-normalised coordinates. Engine renders those as
// `drawbox` filters in the same pass that scales and compresses the clip.
//
// Two rules run through all of it. Cover too much rather than too little - a stray
// black box costs nothing and a leaked card number costs a great deal. And never let
// one bad OCR character be the difference between covered and leaked, which is why
// digit runs are matched through a confusion map and accepted on shape and context
// when the Luhn check fails.

enum RedactKind: String, CaseIterable, Identifiable {
    case card, expiry, cvv, phone, email, name, address, custom
    var id: String { rawValue }

    var label: String {
        switch self {
        case .card:    return "Card #"
        case .expiry:  return "Expiry"
        case .cvv:     return "CVV"
        case .phone:   return "Phone"
        case .email:   return "Email"
        case .name:    return "Name"
        case .address: return "Address"
        case .custom:  return "Text"
        }
    }

    static func parse(_ s: String) -> RedactKind? {
        switch s.lowercased() {
        case "card", "cards", "cc", "pan", "iban":                      return .card
        case "exp", "expiry", "expiration", "expires":                  return .expiry
        case "cvv", "cvc", "csc", "cid", "security":                    return .cvv
        case "phone", "phones", "tel", "telephone", "mobile":           return .phone
        case "email", "emails", "e-mail", "mail":                       return .email
        case "name", "names", "person", "cardholder", "people":         return .name
        case "address", "addresses", "addr", "street":                  return .address
        case "custom", "text", "literal", "word":                       return .custom
        default:                                                        return nil
        }
    }
}

struct RedactOptions {
    var kinds: Set<RedactKind> = Set(RedactKind.allCases)
    /// Frames inspected per second of video. Higher catches briefer appearances.
    ///
    /// Four rather than two, and both recognition levels by default, because the check
    /// at the end reads the finished file that way - and a first pass weaker than the
    /// check is a first pass that leaves the check something to find every time. Two
    /// rounds of repair rebuilding most of the file costs far more than reading it
    /// properly once, and still ends with the checker reporting leaks.
    var sampleFPS: Double = 4
    /// Extra seconds of cover added either side of a detection window.
    var hold: Double = 0.4
    /// Fraction of the canvas added around every box.
    var pad: Double = 0.008
    /// Hold every region from the moment it is first seen to the end of the clip.
    /// The honest answer for a screen recording, where a field that appeared once is
    /// usually still there behind a menu or a scroll that OCR cannot read.
    var sticky: Bool = false
    /// Hold a region matched from the always-cover list to the end of the clip, even
    /// when nothing else is held.
    ///
    /// A string on that list is one its owner has said must never be in a video, and
    /// the way it gets out is a scroll: text moves a little between two sampled
    /// frames, so the box sits where the name used to be while the name itself is a
    /// line higher. Holding each sighting means the positions a scrolling line passes
    /// through are already covered by the time it passes through them, which is the
    /// only answer to that short of reading every frame.
    var stickyLiterals: Bool = false
    /// Reuse the previous reading for a frame that is pixel-identical to one already
    /// read. Screen recordings are mostly still, so this is most of the scan time.
    var skipStatic: Bool = true
    /// Exact strings to cover wherever they are read, whatever they are.
    ///
    /// The patterns guess at what looks sensitive; this does not have to. When someone
    /// says "the last four digits of my card are 8543", that is the whole problem
    /// specified exactly, and it is matched through the same OCR confusion map as the
    /// digit patterns so a stray misread does not let it through.
    var literals: [String] = []
    /// Read every frame twice, once at each of Vision's recognition levels. The fast
    /// one misses most of what the accurate one finds, but not all of it - measured on
    /// one clip it alone turned up a card number the accurate pass had missed - so for
    /// checking a finished file, where a miss is a leak that already shipped, both run
    /// and whatever either saw counts.
    var thorough: Bool = true
}

/// Normalised 0...1, top-left origin, plus the time window the box must cover.
struct RedactBox {
    var x, y, w, h: Double
    var start, end: Double
    var kinds: Set<RedactKind>
}

enum Redactor {

    // MARK: Patterns

    private static func re(_ p: String) -> NSRegularExpression {
        try! NSRegularExpression(pattern: p, options: [.caseInsensitive])
    }

    private static func range(_ s: NSString) -> NSRange { NSRange(location: 0, length: s.length) }

    private static func digitCount(_ s: String) -> Int { s.filter(\.isNumber).count }

    /// 12-19 digits, optionally broken by a single space, hyphen, dash or thin space.
    /// Length, shape and Luhn are checked afterwards; the regex is deliberately loose.
    private static let cardRE = re(#"(?<!\d)\d(?:[ \-–—  ]?\d){11,18}(?!\d)"#)

    /// `•••• 4242`, `**** **** **** 4242`, `ending in 4242`. The last four alone are not
    /// a card, but they are printed next to one often enough to be worth covering.
    private static let maskedCardRE = re(#"(?:[*xX#•·●∙]\s*){3,}\s*\d{3,4}(?!\d)"#)
    private static let endingInRE = re(#"\b(?:ending|ends|last\s*4)\s*(?:in|with)?\s*[:#]?\s*\d{4}(?!\d)"#)

    private static let cardLabel =
        #"\b(?:card\s*(?:number|num|no\.?|#|details)|credit\s*card|debit\s*card|card\s*on\s*file|account\s*(?:number|no\.?|#)|acct\.?\s*(?:no\.?|#)|pan|iban|routing(?:\s*number)?)\b"#
    private static let cardLabelRE = re(cardLabel)

    /// Bank account numbers travel as IBANs outside the US. Validated with mod-97, so
    /// the loose shape costs nothing in false positives.
    private static let ibanRE = re(#"\b[A-Z]{2}\s?\d{2}(?:\s?[A-Za-z0-9]){10,30}\b"#)

    private static let phoneREs = [
        re(#"(?<![\d\-])(?:\+?\d{1,3}[ .\-]?)?(?:\(\d{3}\)|\d{3})[ .\-]?\d{3}[ .\-]?\d{4}(?!\d)"#),
        re(#"(?<!\d)\+\d{1,3}[\d .\-()]{6,14}\d(?!\d)"#),
    ]

    /// MM/YY, MM-YYYY, "exp 09/28". Two-digit years only from 00-49 upstream of the
    /// century check would reject valid cards, so any year is accepted.
    private static let expiryRE = re(#"(?<![\d/])(?:0?[1-9]|1[0-2])\s?[/\-]\s?(?:\d{4}|\d{2})(?![\d/])"#)

    /// Only ever matched next to a label - three loose digits on their own are
    /// everywhere, and blacking all of them out would ruin the video. The token is
    /// `c[vc]{1,2}` rather than a literal "cvv" because OCR routinely reads the two
    /// V's as one, and a missed security code is worse than a stray black box.
    private static let cvvLabel =
        #"\b(?:c[vc]{1,2}\s?\d?|csc|cid|sec(?:urity)?\s*(?:code|no\.?|#)|card\s*code|verification\s*(?:code|value))\b"#

    private static let cvvRE = re(cvvLabel + #"\s*[:#]?\s*(\d{3,4})(?!\d)"#)

    /// Addresses are matched on their own; an email is matched anywhere. OCR sometimes
    /// puts a space either side of the @, so one is tolerated.
    private static let emailRE =
        re(#"[A-Za-z0-9._%+\-]{1,64}\s?@\s?[A-Za-z0-9.\-]{1,200}\.[A-Za-z]{2,24}\b"#)

    private static let phoneLabel = #"\b(?:phone|telephone|tel|mobile|cell|fax|contact\s*(?:no\.?|number|#))\b"#
    private static let nameLabel =
        #"\b(?:(?:full|first|last|given|family|legal|middle)\s*name|name|cardholder|card\s*holder|account\s*holder|recipient|attn\.?|attention|ship\s*to|bill\s*to|sold\s*to)\b"#
    private static let addressLabel =
        #"\b(?:(?:shipping|billing|delivery|mailing|home|work|street)\s*address|address|addr\.?|ship\s*to|bill\s*to|deliver\s*to)\b"#

    /// Anything digit-shaped next to a phone-ish label, for the formats the phone
    /// regexes above do not know.
    private static let digitRunRE = re(#"(?<!\d)\d[\d \-\.\(\)–]{4,20}\d(?!\d)"#)

    /// A person's name cannot be recognised on its own, only beside a label that says
    /// one follows. Stops before the next field's label so "name: x email: y" does not
    /// swallow the whole line as a name - the email is covered as an email.
    private static let nameValueRE =
        re(#"\p{L}[\p{L}'’\-\.]{0,20}(?:\s+(?!(?:email|e-?mail|phone|tel|mobile|cell|fax|address|card|exp|cvv|edit|change|remove|default)\b)\p{L}[\p{L}'’\-\.]{0,20}){0,3}"#)

    /// Everything on the line, trimmed. Used for the line beside an "Address" label,
    /// where every part of it is identifying.
    private static let lineValueRE = re(#"\S.*\S|\S"#)

    /// Form furniture that sits next to the same labels as the real values.
    private static let uiWords: Set<String> = [
        "edit","change","remove","add","save","cancel","update","default","details",
        "method","summary","total","subtotal","shipping","billing","address","name",
        "phone","email","optional","required","continue","back","next","apply","none",
    ]

    private static func isUIWord(_ s: String) -> Bool {
        let t = s.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines
                                        .union(.punctuationCharacters)).lowercased()
        return t.count < 2 || uiWords.contains(t)
    }

    /// A security code is only ever identifiable from its label, and in a real form the
    /// label is a separate element - beside the field or above it. Same for an expiry
    /// split into month and year controls, where neither half contains a slash, and for
    /// a name or an address, which have no shape of their own at all.
    private struct LabelRule {
        let label: NSRegularExpression
        let value: NSRegularExpression
        let kind: RedactKind
        let check: (String) -> Bool
    }

    private static let labelRules: [LabelRule] = [
        LabelRule(label: re(cvvLabel),
                  value: re(#"(?<!\d)\d{3,4}(?!\d)"#),
                  kind: .cvv, check: { _ in true }),
        LabelRule(label: re(#"\b(?:exp(?:iry|ires|iration)?|valid\s*thru|good\s*thru|mm\s*/\s*yy)\b"#),
                  value: re(#"(?<!\d)(?:0?[1-9]|1[0-2])\s*[/\-]?\s*\d{2,4}(?!\d)"#),
                  kind: .expiry, check: { _ in true }),
        LabelRule(label: cardLabelRE,
                  value: cardRE,
                  kind: .card, check: { cardPlausible($0, labelled: true) }),
        LabelRule(label: re(phoneLabel),
                  value: digitRunRE,
                  kind: .phone, check: { (7...15).contains(digitCount($0)) }),
        LabelRule(label: re(nameLabel),
                  value: nameValueRE,
                  kind: .name, check: { !isUIWord($0) }),
        LabelRule(label: re(addressLabel),
                  value: lineValueRE,
                  kind: .address,
                  check: { !isUIWord($0) && ($0.contains(" ") || digitCount($0) >= 3) }),
    ]

    private static let states = ["AL","AK","AZ","AR","CA","CO","CT","DE","FL","GA","HI","ID","IL",
                                 "IN","IA","KS","KY","LA","ME","MD","MA","MI","MN","MS","MO","MT",
                                 "NE","NV","NH","NJ","NM","NY","NC","ND","OH","OK","OR","PA","RI",
                                 "SC","SD","TN","TX","UT","VT","VA","WA","WV","WI","WY","DC","PR",
                                 "VI","GU","AS","MP"].joined(separator: "|")

    private static let addressREs: [NSRegularExpression] = [
        // 1600 Pennsylvania Ave NW  /  221B Baker Street  /  12 Market Sq
        re(#"(?<!\d)\d{1,6}[A-Za-z]?\b(?:\s+[A-Za-z0-9'\.\-]{1,20}){1,5}\s+\b(?:st|street|ave|avenue|rd|road|blvd|boulevard|ln|lane|dr|drive|ct|court|pl|place|way|ter|terrace|cir|circle|hwy|highway|pkwy|parkway|sq|square|trl|trail|loop|pike|row|alley|crescent|close|mews)\b\.?"#),
        // Springfield, IL 62704  /  San Jose CA 95113-1234
        re("\\b[A-Z][A-Za-z\\.'\\-]+(?:\\s+[A-Z][A-Za-z\\.'\\-]+){0,3},?\\s+(?:\(states))\\.?\\s+\\d{5}(?:-\\d{4})?\\b"),
        re(#"\bP\.?\s?O\.?\s?Box\s*#?\s*\d+\b"#),
        // Apt 4B / Suite 300 / Unit 12, anchored: as a whole line it is an address
        // element, mid-sentence it is just "floor 3" or "room 101".
        re(#"^\s*(?:apt|apartment|suite|ste|unit|rm|room|floor|fl)\.?\s*#?\s*[A-Za-z0-9\-]{1,6}\s*$"#),
        // SW1A 1AA / EC1A 1BB, and the Canadian K1A 0B1. Both are specific enough to
        // match on their own, which the US five-digit zip is not.
        re(#"\b[A-Z]{1,2}\d[A-Z\d]?\s?\d[A-Z]{2}\b"#),
        re(#"\b[A-Z]\d[A-Z]\s?\d[A-Z]\d\b"#),
    ]

    /// The classic OCR confusions, applied only before digit-run matching (card and
    /// phone), where length, shape and Luhn keep the false-positive rate down.
    private static let confusions: [Character: Character] =
        ["O": "0", "o": "0", "Q": "0", "D": "0", "I": "1", "l": "1", "|": "1",
         "S": "5", "s": "5", "B": "8", "b": "6", "G": "6", "g": "9",
         "Z": "2", "z": "2", "T": "7"]

    private static func digitize(_ s: String) -> String {
        String(s.map { confusions[$0] ?? $0 })   // 1:1, so UTF-16 offsets stay valid
    }

    /// Characters that could be read as a digit. A line without enough of them cannot
    /// hold a card or a phone number, and skipping it skips the expensive matching.
    private static func digitish(_ s: String) -> Int {
        s.reduce(0) { $0 + (($1.isNumber || confusions[$1] != nil) ? 1 : 0) }
    }

    private static func luhn(_ digits: String) -> Bool {
        var sum = 0, alt = false
        for ch in digits.reversed() {
            guard let d = ch.wholeNumberValue else { return false }
            var v = d
            if alt { v *= 2; if v > 9 { v -= 9 } }
            sum += v
            alt.toggle()
        }
        return sum % 10 == 0
    }

    /// Visa, Mastercard (both ranges), Amex, Diners, Discover, JCB, UnionPay.
    private static let iinRE = re(#"^(?:4|5[1-5]|2[2-7]|3[47]|30[0-5]|3[689]|6011|64[4-9]|65|62|35)"#)

    /// Four-four-four-four and the Amex four-six-five, as they are printed in a form.
    private static let groupedRE = re(#"^\d{4}\D\d{4}\D\d{4}\D\d{1,7}$|^\d{4}\D\d{6}\D\d{5}$"#)

    /// Luhn alone is too brittle to be the only gate: OCR turning one 8 into a B that
    /// the confusion map misses fails the checksum, and the number goes out in the
    /// clear. So a run that fails Luhn is still covered when it looks like a card by
    /// shape, or when the frame says a card is on screen.
    private static func cardPlausible(_ text: String, labelled: Bool) -> Bool {
        let d = text.filter(\.isNumber)
        guard (13...19).contains(d.count) else { return false }
        if luhn(d) { return true }
        let ds = d as NSString
        let iin = iinRE.firstMatch(in: d, range: range(ds)) != nil
        let ns = text as NSString
        let grouped = groupedRE.firstMatch(in: text, range: range(ns)) != nil
        if labelled && (grouped || iin) { return true }
        return grouped && iin
    }

    private static func ibanValid(_ s: String) -> Bool {
        let t = s.uppercased().filter { $0.isLetter || $0.isNumber }
        guard (15...34).contains(t.count) else { return false }
        var rem = 0
        for ch in t.dropFirst(4) + t.prefix(4) {
            let v: Int
            if ch.isNumber, let d = ch.wholeNumberValue { v = d }
            else if ch.isLetter, let a = ch.asciiValue, a >= 65, a <= 90 { v = Int(a - 65) + 10 }
            else { return false }
            rem = (rem * (v > 9 ? 100 : 10) + v) % 97
        }
        return rem == 1
    }

    // MARK: One frame

    private struct Line {
        var text: String
        var rect: CGRect                 // normalised, top-left origin
        var obs: VNRecognizedText
    }

    private struct Hit {
        var rect: CGRect
        var kind: RedactKind
    }

    /// One string that is covered wherever it is read, compiled once per scan.
    ///
    /// Matching it literally is not enough. A name wraps across two spaces, and a
    /// phone number is printed four different ways on four different screens -
    /// `415-555-0142`, `(415) 555-0142`, `+1 415.555.0142` - all of which are the
    /// same number and the same leak. So a literal is matched with its spacing
    /// relaxed, and one that is mostly digits is matched again on the digits alone,
    /// whatever is printed between them.
    struct Literal {
        let raw: String
        let re: NSRegularExpression?
        /// Non-empty when this is a number rather than a word.
        let digits: String
    }

    static func prepare(_ literals: [String]) -> [Literal] {
        literals.compactMap { want -> Literal? in
            let t = want.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !t.isEmpty else { return nil }
            // Whitespace in the wanted string matches any run of whitespace in the
            // line, because OCR spaces words however it likes.
            let pattern = t.split(whereSeparator: \.isWhitespace)
                .map { NSRegularExpression.escapedPattern(for: String($0)) }
                .joined(separator: #"\s+"#)
            let d = t.filter(\.isNumber)
            return Literal(raw: t,
                           re: try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
                           digits: d.count >= 7 && d.count * 2 >= t.count ? d : "")
        }
    }

    /// The wanted digits wherever they are printed, however they are punctuated.
    ///
    /// Separators are ignored entirely, so the only thing that has to survive OCR is
    /// the digits themselves - and those have already been through the confusion map
    /// by the time this sees them. A match is rejected when the digits are spread far
    /// wider than the number could be printed, which is what stops an area code at one
    /// end of a line joining a subscriber number at the other.
    private static func digitRunHits(_ line: Line, _ text: String, _ want: String) -> [Hit] {
        var seq: [Character] = []
        var at: [Int] = []                     // UTF-16 offset of each digit
        var off = 0
        for u in text.unicodeScalars {
            if u.value >= 48, u.value <= 57 { seq.append(Character(u)); at.append(off) }
            off += UTF16.width(u)
        }
        let w = Array(want)
        guard seq.count >= w.count, !w.isEmpty else { return [] }

        var out: [Hit] = []
        var k = 0
        while k + w.count <= seq.count {
            guard Array(seq[k..<(k + w.count)]) == w else { k += 1; continue }
            let from = at[k], to = at[k + w.count - 1] + 1
            // Printed as one number, not gathered from across the line.
            if to - from <= w.count * 3 + 6 {
                out.append(Hit(rect: box(line, NSRange(location: from, length: to - from)),
                               kind: .custom))
            }
            k += w.count
        }
        return out
    }

    private struct Detection {
        var rect: CGRect
        var kind: RedactKind
        var time: Double
    }

    /// Vision is normalised bottom-left; everything downstream is top-left.
    private static func flip(_ r: CGRect) -> CGRect {
        CGRect(x: r.minX, y: 1 - r.maxY, width: r.width, height: r.height)
    }

    private static func box(_ line: Line, _ ns: NSRange) -> CGRect {
        guard let r = Range(ns, in: line.text),
              let bb = try? line.obs.boundingBox(for: r) else { return line.rect }
        return flip(bb.boundingBox)
    }

    /// Set VIDSMUSH_DEBUG_HITS=1 to see every match and the rule that made it. It
    /// prints the sensitive text itself, so it is opt-in and goes to stderr rather
    /// than into the run log.
    private static let traceHits = ProcessInfo.processInfo.environment["VIDSMUSH_DEBUG_HITS"] != nil

    private static func trace(_ kind: RedactKind, _ rule: String, _ text: String) {
        guard traceHits else { return }
        FileHandle.standardError.write(Data("    [\(kind.rawValue)/\(rule)] \(text)\n".utf8))
    }

    private static func xOverlap(_ a: CGRect, _ b: CGRect) -> Double {
        let w = min(a.maxX, b.maxX) - max(a.minX, b.minX)
        return w <= 0 ? 0 : w / min(a.width, b.width)
    }

    /// `digitsOnly` is for Vision's second and third readings of a line, where the
    /// alternative is only trusted for patterns that validate themselves.
    private static func lineHits(_ line: Line, _ kinds: Set<RedactKind>,
                                 literals: [Literal],
                                 cardLabelInFrame: Bool, digitsOnly: Bool) -> [Hit] {
        var out: [Hit] = []
        let raw = line.text
        let rawNS = raw as NSString
        let full = range(rawNS)
        let digitLike = digitish(raw)

        var dig = ""
        var digNS = rawNS
        if digitLike >= 7 {
            dig = digitize(raw)
            digNS = dig as NSString
        }

        for want in literals {
            if let re = want.re {
                for m in re.matches(in: raw, range: full) {
                    trace(.custom, "text", rawNS.substring(with: m.range))
                    out.append(Hit(rect: box(line, m.range), kind: .custom))
                }
                // The same string as OCR might have mangled it - 8543 read as B543.
                // digitize is 1:1, so a range found in it means the same characters
                // of the original line.
                if !dig.isEmpty, dig != raw {
                    for m in re.matches(in: dig, range: full) {
                        trace(.custom, "text/ocr", digNS.substring(with: m.range))
                        out.append(Hit(rect: box(line, m.range), kind: .custom))
                    }
                }
            }
            if !want.digits.isEmpty, digitLike >= want.digits.count {
                for hit in digitRunHits(line, dig.isEmpty ? raw : dig, want.digits) {
                    trace(.custom, "digits", want.digits)
                    out.append(hit)
                }
            }
        }

        if kinds.contains(.card) {
            let labelled = cardLabelInFrame
                || cardLabelRE.firstMatch(in: raw, range: full) != nil
            if digitLike >= 12 {
                for m in cardRE.matches(in: dig, range: full)
                where cardPlausible(digNS.substring(with: m.range), labelled: labelled) {
                    trace(.card, "digits", digNS.substring(with: m.range))
                    out.append(Hit(rect: box(line, m.range), kind: .card))
                }
            }
            for m in maskedCardRE.matches(in: raw, range: full) {
                trace(.card, "masked", rawNS.substring(with: m.range))
                out.append(Hit(rect: box(line, m.range), kind: .card))
            }
            for m in endingInRE.matches(in: raw, range: full) {
                trace(.card, "last4", rawNS.substring(with: m.range))
                out.append(Hit(rect: box(line, m.range), kind: .card))
            }
            for m in ibanRE.matches(in: raw, range: full)
            where ibanValid(rawNS.substring(with: m.range)) {
                trace(.card, "iban", rawNS.substring(with: m.range))
                out.append(Hit(rect: box(line, m.range), kind: .card))
            }
        }
        if kinds.contains(.phone), digitLike >= 7 {
            for p in phoneREs {
                for m in p.matches(in: dig, range: full) {
                    guard (10...15).contains(digitCount(digNS.substring(with: m.range))) else { continue }
                    trace(.phone, "pattern", digNS.substring(with: m.range))
                    out.append(Hit(rect: box(line, m.range), kind: .phone))
                }
            }
        }
        if kinds.contains(.expiry), digitLike >= 3 {
            for m in expiryRE.matches(in: raw, range: full) {
                trace(.expiry, "pattern", rawNS.substring(with: m.range))
                out.append(Hit(rect: box(line, m.range), kind: .expiry))
            }
        }
        if kinds.contains(.cvv), digitLike >= 3 {
            for m in cvvRE.matches(in: raw, range: full) where m.numberOfRanges > 1 {
                trace(.cvv, "labelled", rawNS.substring(with: m.range))
                out.append(Hit(rect: box(line, m.range(at: 1)), kind: .cvv))
            }
        }

        guard !digitsOnly else { return out }

        if kinds.contains(.email) {
            for m in emailRE.matches(in: raw, range: full) {
                trace(.email, "pattern", rawNS.substring(with: m.range))
                out.append(Hit(rect: box(line, m.range), kind: .email))
            }
        }
        if kinds.contains(.address) {
            // Whole line, not just the match: an address line is sensitive end to
            // end, and trailing directionals and unit numbers ("Ave NW", "Apt 4B")
            // are endless to enumerate but trivial to leave hanging outside a box.
            for (n, p) in addressREs.enumerated() where p.firstMatch(in: raw, range: full) != nil {
                trace(.address, "shape\(n)", raw)
                out.append(Hit(rect: line.rect, kind: .address))
                break
            }
        }
        return out
    }

    private static func hits(_ lines: [Line], _ alternates: [Line],
                             _ kinds: Set<RedactKind>, _ literals: [Literal]) -> [Hit] {
        let cardLabelInFrame = kinds.contains(.card) && lines.contains {
            cardLabelRE.firstMatch(in: $0.text, range: range($0.text as NSString)) != nil
        }

        var out: [Hit] = []
        for line in lines {
            out += lineHits(line, kinds, literals: literals,
                            cardLabelInFrame: cardLabelInFrame, digitsOnly: false)
        }
        // Vision's lower-confidence readings of the same line, for the patterns that
        // can prove themselves. A card number is worth catching in the second guess.
        for line in alternates {
            out += lineHits(line, kinds, literals: literals,
                            cardLabelInFrame: cardLabelInFrame, digitsOnly: true)
        }

        // Only a street line recognised by its own shape anchors a block. Extending
        // down from a hit that was itself found by sitting near an "Address" label
        // chains one guess onto another and walks off across the screen.
        let shaped = out
        if kinds.contains(.card) || kinds.contains(.phone) {
            out += rowJoinHits(lines, kinds, cardLabelInFrame: cardLabelInFrame)
        }
        out += labelPairHits(lines, kinds)
        if kinds.contains(.address) || kinds.contains(.name) {
            out += addressBlockHits(lines, shaped, kinds)
        }
        return out
    }

    /// Pairs a label with the value next to it or below it. Over-reaching here costs an
    /// extra black box; under-reaching leaks a security code, so the search is generous.
    private static func labelPairHits(_ lines: [Line], _ kinds: Set<RedactKind>) -> [Hit] {
        var out: [Hit] = []
        for rule in labelRules where kinds.contains(rule.kind) {
            for l in lines {
                let ln = l.text as NSString
                guard let lm = rule.label.firstMatch(in: l.text, range: range(ln)) else { continue }
                let labelEnd = lm.range.location + lm.range.length

                // "Name" on a line of its own is a form label. The same word inside
                // "May I share your name, email and billing address with them?" is
                // prose, and treating it as a label blacks out whatever happens to
                // sit nearby. A real label is the whole of a short line, or is
                // followed straight away by a colon.
                let after = ln.substring(from: labelEnd).trimmingCharacters(in: .whitespaces)
                let colon = after.hasPrefix(":") || after.hasPrefix("#")
                let trimmed = l.text.trimmingCharacters(in: .whitespaces)
                let standalone = trimmed.count <= Int(Double(lm.range.length) * 1.6) + 2
                guard standalone || colon else { continue }
                // A colon points at what follows it on this line and nothing else.
                let sameLineOnly = colon && !standalone

                var cands: [(Double, Line)] = []
                for v in lines {
                    // Nothing more than a few line-heights away can be this label's
                    // value, and skipping the rest keeps this off the N-squared path.
                    guard abs(v.rect.midY - l.rect.midY) < 0.12 else { continue }
                    let hMax = max(l.rect.height, v.rect.height)
                    let isSelf = v.rect == l.rect
                    if sameLineOnly && !isSelf { continue }
                    // A gap measured in line-heights rather than in screen widths:
                    // the value next to a label is a few characters away, not in the
                    // next pane over.
                    let beside = abs(v.rect.midY - l.rect.midY) < hMax * 0.7
                        && v.rect.minX > l.rect.maxX - hMax * 0.2
                        && v.rect.minX - l.rect.maxX < hMax * 10
                    let beneath = v.rect.minY > l.rect.minY + l.rect.height * 0.3
                        && v.rect.minY - l.rect.maxY < hMax * 2.2
                        && xOverlap(v.rect, l.rect) > 0.2
                    guard isSelf || beside || beneath else { continue }
                    cands.append((hypot(v.rect.midX - l.rect.midX, v.rect.midY - l.rect.midY), v))
                }

                for (_, v) in cands.sorted(by: { $0.0 < $1.0 }).prefix(3) {
                    let vn = v.text as NSString
                    let onLabelLine = v.rect == l.rect
                    for m in rule.value.matches(in: v.text, range: range(vn)) {
                        // On the label's own line the value follows the label - without
                        // this the name rule boxes the word "Name" and little else.
                        if onLabelLine && m.range.location < labelEnd { continue }
                        guard rule.check(vn.substring(with: m.range)) else { continue }
                        trace(rule.kind, "label '\(ln.substring(with: lm.range))'", vn.substring(with: m.range))
                        out.append(Hit(rect: box(v, m.range), kind: rule.kind))
                        // "name: john smith email: ..." - the second field on the line
                        // belongs to its own label, not to this one.
                        if sameLineOnly { break }
                    }
                }
            }
        }
        return out
    }

    /// Checkout forms split a card number across four separate fields, so no single
    /// recognised line ever holds 16 digits. Join each visual row and match again,
    /// keeping only matches that genuinely span more than one field.
    private static func rowJoinHits(_ lines: [Line], _ kinds: Set<RedactKind>,
                                    cardLabelInFrame: Bool) -> [Hit] {
        let sorted = lines.sorted { $0.rect.midY < $1.rect.midY }
        var rows: [[Line]] = []
        for l in sorted {
            if let ref = rows.last?.first,
               abs(l.rect.midY - ref.rect.midY) < max(ref.rect.height, l.rect.height) * 0.6 {
                rows[rows.count - 1].append(l)
            } else {
                rows.append([l])
            }
        }

        var out: [Hit] = []
        for row in rows where row.count > 1 {
            let cells = row.sorted { $0.rect.minX < $1.rect.minX }
            var joined = ""
            var spans: [(NSRange, Int)] = []
            for (k, c) in cells.enumerated() {
                if !joined.isEmpty { joined += " " }
                let start = (joined as NSString).length
                joined += c.text
                spans.append((NSRange(location: start, length: (joined as NSString).length - start), k))
            }
            guard digitish(joined) >= 10 else { continue }
            let dig = digitize(joined)
            let digNS = dig as NSString
            let full = range(digNS)

            var patterns: [(NSRegularExpression, RedactKind)] = []
            if kinds.contains(.card) { patterns.append((cardRE, .card)) }
            if kinds.contains(.phone) { phoneREs.forEach { patterns.append(($0, .phone)) } }

            for (p, kind) in patterns {
                for m in p.matches(in: dig, range: full) {
                    let touched = spans.filter { NSIntersectionRange($0.0, m.range).length > 0 }.map(\.1)
                    guard touched.count > 1 else { continue }       // single-cell hits already covered
                    let text = digNS.substring(with: m.range)
                    if kind == .card {
                        guard cardPlausible(text, labelled: cardLabelInFrame) else { continue }
                    } else {
                        guard (10...15).contains(digitCount(text)) else { continue }
                    }
                    // Only join fields that sit next to each other, never across the screen.
                    var gapOK = true
                    for (a, b) in zip(touched, touched.dropFirst()) {
                        if cells[b].rect.minX - cells[a].rect.maxX > 0.06 { gapOK = false; break }
                    }
                    guard gapOK else { continue }
                    let rect = touched.dropFirst().reduce(cells[touched[0]].rect) { $0.union(cells[$1].rect) }
                    trace(kind, "row-join", text)
                    out.append(Hit(rect: rect, kind: kind))
                }
            }
        }
        return out
    }

    /// A street line is almost never alone - the city/state/zip beneath it is just as
    /// identifying but matches nothing on its own, and the line above it is usually the
    /// recipient's name. Extend down up to two lines and up one.
    private static func addressBlockHits(_ lines: [Line], _ found: [Hit],
                                         _ kinds: Set<RedactKind>) -> [Hit] {
        let anchors = found.filter { $0.kind == .address }.map(\.rect)
        guard !anchors.isEmpty else { return [] }
        let byY = lines.sorted { $0.rect.minY < $1.rect.minY }

        var out: [Hit] = []
        for anchor in anchors {
            if kinds.contains(.address) {
                var bottom = anchor.maxY
                var added = 0
                for l in byY where added < 2 {
                    let r = l.rect
                    guard r.minY >= anchor.minY + anchor.height * 0.5 else { continue }
                    guard r.minY - bottom < max(anchor.height, r.height) * 1.1 else { continue }
                    guard xOverlap(r, anchor) > 0.35 else { continue }
                    trace(.address, "block-below", l.text)
                    out.append(Hit(rect: r, kind: .address))
                    bottom = r.maxY
                    added += 1
                }
            }
            // The line directly above a street line, when it carries no digits, is the
            // name the parcel is addressed to - "John Smith" over "3163 N Orchard St".
            if kinds.contains(.name) {
                for l in byY.reversed() {
                    let r = l.rect
                    guard r.maxY <= anchor.minY + anchor.height * 0.5 else { continue }
                    guard anchor.minY - r.maxY < max(anchor.height, r.height) * 1.1 else { continue }
                    guard xOverlap(r, anchor) > 0.35 else { continue }
                    guard digitCount(l.text) == 0, !isUIWord(l.text) else { break }
                    trace(.name, "above-street", l.text)
                    out.append(Hit(rect: r, kind: .name))
                    break
                }
            }
        }
        return out
    }

    // MARK: Static-frame cache
    //
    // A screen recording holds still for seconds at a time, and reading the same
    // unchanged pixels again is the bulk of a scan. Each sampled frame is scaled down
    // to a 128x128 grey thumbnail and compared with the last few; a match reuses their
    // reading rather than running OCR again. Measured on a re-encoded still capture,
    // frames of identical content differ by at most 1 grey level per cell while
    // changing a single digit of a card number moves its cell by 17, so the tolerance
    // has an order of magnitude of headroom either side. A miss costs time, never
    // coverage.

    private static let sigSide = 128
    private static let sigTolerance: Int = 4
    /// How many distinct recent frames to keep readings for. Comparing one 16 KB
    /// thumbnail takes microseconds and stops at the first cell that differs, so a
    /// screen that cycles between several states is still read once per state.
    private static let recentFrames = 16
    /// Read the whole screen again after this many part-reads, so a long run of them
    /// cannot accumulate a drift away from what is on screen.
    private static let resyncEvery = 24

    /// One frame's reading, shared by every frame identical to it.
    private final class FrameRead {
        let sig: [UInt8]?
        var hits: [Hit] = []
        init(sig: [UInt8]?) { self.sig = sig }
    }

    /// Scaled straight off the luma plane with vImage - no colour conversion, no
    /// CGImage, well under a millisecond.
    private static func signature(_ y: UnsafePointer<UInt8>, _ w: Int, _ h: Int) -> [UInt8]? {
        var src = vImage_Buffer(data: UnsafeMutableRawPointer(mutating: y),
                                height: vImagePixelCount(h), width: vImagePixelCount(w),
                                rowBytes: w)
        var buf = [UInt8](repeating: 0, count: sigSide * sigSide)
        let ok = buf.withUnsafeMutableBytes { raw -> Bool in
            guard let out = raw.baseAddress else { return false }
            var dst = vImage_Buffer(data: out, height: vImagePixelCount(sigSide),
                                    width: vImagePixelCount(sigSide), rowBytes: sigSide)
            return vImageScale_Planar8(&src, &dst, nil,
                                       vImage_Flags(kvImageHighQualityResampling)) == kvImageNoError
        }
        return ok ? buf : nil
    }

    private static func same(_ a: [UInt8], _ b: [UInt8]) -> Bool {
        guard a.count == b.count else { return false }
        for i in 0..<a.count where abs(Int(a[i]) - Int(b[i])) > sigTolerance { return false }
        return true
    }

    /// The band of rows that differ from the previous frame, in pixels, or nil when so
    /// much changed that reading the whole frame is the honest answer.
    ///
    /// A cursor moving or a caret blinking disturbs a handful of cells out of sixteen
    /// thousand, and re-reading the entire screen for that is most of what a scan
    /// spends its time on. The band keeps the full width - text runs horizontally and
    /// a label may sit to the left of what changed - and takes a generous vertical
    /// margin, so what comes back can still be matched against its own line.
    private static func changedBand(_ was: [UInt8], _ now: [UInt8], frameHeight h: Int) -> (Int, Int)? {
        guard was.count == now.count else { return nil }
        var top = sigSide, bottom = -1
        for row in 0..<sigSide {
            let o = row * sigSide
            var differs = false
            for col in 0..<sigSide where abs(Int(was[o + col]) - Int(now[o + col])) > sigTolerance {
                differs = true
                break
            }
            if differs {
                if row < top { top = row }
                bottom = row
            }
        }
        guard bottom >= 0 else { return nil }
        let margin = max(3, sigSide / 24)
        let first = max(0, top - margin), last = min(sigSide - 1, bottom + margin)
        // Past a certain size the crop saves nothing and risks splitting the layout.
        guard Double(last - first + 1) / Double(sigSide) < 0.5 else { return nil }

        var y0 = (Int(Double(first) / Double(sigSide) * Double(h))) & ~1
        var y1 = min(h, Int(Double(last + 1) / Double(sigSide) * Double(h) + 1) & ~1)
        if y1 - y0 < 64 {                       // too thin to hold a line of text
            y0 = max(0, (y0 - 32) & ~1)
            y1 = min(h, y0 + 96)
        }
        return y1 > y0 + 1 ? (y0, y1) : nil
    }

    /// Rows `y0..<y1` of a raw NV12 frame, as a buffer Vision can read.
    private static func band(_ frame: UnsafePointer<UInt8>, _ w: Int, _ h: Int,
                             _ y0: Int, _ y1: Int) -> CVPixelBuffer? {
        let bh = (y1 - y0) & ~1
        guard bh > 1 else { return nil }
        var made: CVPixelBuffer?
        let attrs = [kCVPixelBufferIOSurfacePropertiesKey as String: [:]] as CFDictionary
        guard CVPixelBufferCreate(nil, w, bh, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                  attrs, &made) == kCVReturnSuccess, let out = made else { return nil }
        CVPixelBufferLockBaseAddress(out, [])
        defer { CVPixelBufferUnlockBaseAddress(out, []) }
        guard let yDst = CVPixelBufferGetBaseAddressOfPlane(out, 0),
              let cDst = CVPixelBufferGetBaseAddressOfPlane(out, 1) else { return nil }
        let yRow = CVPixelBufferGetBytesPerRowOfPlane(out, 0)
        let cRow = CVPixelBufferGetBytesPerRowOfPlane(out, 1)
        for row in 0..<bh { memcpy(yDst + row * yRow, frame + (y0 + row) * w, w) }
        let chroma = frame + w * h
        for row in 0..<(bh / 2) { memcpy(cDst + row * cRow, chroma + (y0 / 2 + row) * w, w) }
        return out
    }

    /// Wraps one raw NV12 frame for Vision. Only the frames that actually get read
    /// are copied; the ones the thumbnail already matched never get this far.
    private static func wrap(_ frame: UnsafePointer<UInt8>, _ w: Int, _ h: Int) -> CVPixelBuffer? {
        var made: CVPixelBuffer?
        let attrs = [kCVPixelBufferIOSurfacePropertiesKey as String: [:]] as CFDictionary
        guard CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                  attrs, &made) == kCVReturnSuccess, let out = made else { return nil }
        CVPixelBufferLockBaseAddress(out, [])
        defer { CVPixelBufferUnlockBaseAddress(out, []) }
        guard let yDst = CVPixelBufferGetBaseAddressOfPlane(out, 0),
              let cDst = CVPixelBufferGetBaseAddressOfPlane(out, 1) else { return nil }
        let yRow = CVPixelBufferGetBytesPerRowOfPlane(out, 0)
        let cRow = CVPixelBufferGetBytesPerRowOfPlane(out, 1)
        for row in 0..<h { memcpy(yDst + row * yRow, frame + row * w, w) }
        let chroma = frame + w * h
        for row in 0..<(h / 2) { memcpy(cDst + row * cRow, chroma + row * w, w) }
        return out
    }

    private static func recognise(_ frame: CVPixelBuffer, kinds: Set<RedactKind>,
                                  literals: [Literal], thorough: Bool = false) -> [Hit] {
        var found = recognise(frame, kinds: kinds, literals: literals, level: .accurate)
        if thorough { found += recognise(frame, kinds: kinds, literals: literals, level: .fast) }
        return found
    }

    private static func recognise(_ frame: CVPixelBuffer, kinds: Set<RedactKind>,
                                  literals: [Literal],
                                  level: VNRequestTextRecognitionLevel) -> [Hit] {
        let req = VNRecognizeTextRequest()
        req.recognitionLevel = level
        req.usesLanguageCorrection = false        // autocorrect mangles digit strings
        req.recognitionLanguages = ["en-US"]
        req.minimumTextHeight = 0.008
        if #available(macOS 13.0, *) { req.revision = VNRecognizeTextRequestRevision3 }

        let handler = VNImageRequestHandler(cvPixelBuffer: frame, options: [:])
        guard (try? handler.perform([req])) != nil, let obs = req.results else { return [] }

        var lines: [Line] = []
        var alternates: [Line] = []
        lines.reserveCapacity(obs.count)
        for o in obs {
            let cands = o.topCandidates(3)
            guard let top = cands.first else { continue }
            let rect = flip(o.boundingBox)
            lines.append(Line(text: top.string, rect: rect, obs: top))
            for alt in cands.dropFirst() where alt.string != top.string {
                alternates.append(Line(text: alt.string, rect: rect, obs: alt))
            }
        }
        return hits(lines, alternates, kinds, literals)
    }

    // MARK: Scan a clip

    /// Longest side an inspected frame is scaled to. Retina screen recordings OCR a
    /// lot faster at 2560 and lose nothing legible at that size.
    /// Longest side an inspected frame is scaled to. Vision's cost turns out to track
    /// how much text is on screen rather than how many pixels it arrives in - 2560 and
    /// 1200 measured within 7% of each other - so this is set for legibility, not speed.
    private static let maxFrameSide = 2560.0

    /// Reads exactly `count` bytes, or returns false at end of stream.
    private static func readFully(_ fd: Int32, _ into: UnsafeMutablePointer<UInt8>, _ count: Int) -> Bool {
        var got = 0
        while got < count {
            let n = read(fd, into + got, count - got)
            if n <= 0 { return false }
            got += n
        }
        return true
    }

    /// Frames come from ffmpeg, already decimated to the sample rate and scaled.
    ///
    /// AVFoundation was the obvious choice and the wrong one: measured on a 17-minute
    /// 1920x1248 capture, AVAssetReader took about 200 seconds to walk the file while
    /// ffmpeg decoded the same frames in 8.7 at 851% CPU. ffmpeg threads the decode
    /// properly, drops the frames between sample points before they ever cross the
    /// pipe, and is already a hard dependency of this app. The pipe doubles as
    /// back-pressure - stop reading while recognition catches up and ffmpeg blocks.
    static func scan(_ url: URL, options: RedactOptions, duration: Double,
                     width: Int, height: Int, from: Double = 0, to: Double? = nil,
                     report: Bool = true,
                     log: (String) -> Void,
                     progress: @escaping (Double) -> Void) -> [RedactBox] {
        guard !options.kinds.isEmpty || !options.literals.isEmpty,
              duration > 0, width > 0, height > 0 else { return [] }
        let start = max(0, from)
        let span = max(0, (to ?? duration) - start)
        guard span > 0 else { return [] }
        guard let ffmpeg = Tool.find("ffmpeg") else { return [] }
        let began = Date()

        let shrink = min(1.0, maxFrameSide / Double(max(width, height)))
        let w = max(2, Int(Double(width) * shrink / 2) * 2)
        let h = max(2, Int(Double(height) * shrink / 2) * 2)
        let fps = max(0.1, options.sampleFPS)
        let step = 1.0 / fps
        let expected = max(1, Int(span * fps))
        let bytes = w * h * 3 / 2                      // NV12

        let task = Process()
        task.executableURL = URL(fileURLWithPath: ffmpeg)
        // ffmpeg applies rotation metadata itself, so what arrives is the right way up.
        task.arguments = ["-v", "error", "-nostdin",
                          "-ss", String(format: "%.3f", start), "-t", String(format: "%.3f", span),
                          "-i", url.path,
                          "-vf", "fps=\(fmtNum(fps)),scale=\(w):\(h)",
                          "-pix_fmt", "nv12", "-f", "rawvideo", "-"]
        let out = Pipe()
        task.standardOutput = out
        task.standardError = Pipe()
        do { try task.run() } catch {
            log("  ⚠️ \(url.lastPathComponent): could not start ffmpeg - nothing was inspected.")
            return []
        }
        let fd = out.fileHandleForReading.fileDescriptor

        // Recognition runs on this thread rather than on a pool. Vision serialises text
        // requests on the neural engine anyway - measured on a 17-minute capture, eight
        // lanes finished in exactly the time one lane would have taken - and reading in
        // order is what lets each frame be described as a change to the one before it.
        let kinds = options.kinds
        // Compiled once for the whole clip rather than per line of every frame.
        let wanted = prepare(options.literals)

        var plan: [(read: FrameRead, time: Double)] = []
        var recent: [FrameRead] = []
        var previous: (sig: [UInt8], read: FrameRead)? = nil
        var sampled = 0, skipped = 0, partial = 0, sinceFull = 0
        var buf = [UInt8](repeating: 0, count: bytes)

        buf.withUnsafeMutableBufferPointer { raw in
            guard let base = raw.baseAddress else { return }
            while readFully(fd, base, bytes) {
                let at = start + Double(sampled) * step
                sampled += 1

                let sig = options.skipStatic ? signature(base, w, h) : nil
                if let sig, let already = recent.first(where: { $0.sig.map { same($0, sig) } ?? false }) {
                    skipped += 1
                    plan.append((already, at))
                    previous = (sig, already)
                    continue
                }

                let read = FrameRead(sig: sig)
                if sig != nil {
                    recent.insert(read, at: 0)
                    if recent.count > recentFrames { recent.removeLast() }
                }
                plan.append((read, at))

                // A frame that differs from the last one only around the cursor is read
                // only there, and keeps the rest of the previous frame's reading. Every
                // so often the whole screen is read again regardless, so a long run of
                // these cannot drift away from what is actually on screen.
                var incremental = false
                if let sig, let prev = previous, sinceFull < resyncEvery,
                   let (y0, y1) = changedBand(prev.sig, sig, frameHeight: h),
                   let crop = band(base, w, h, y0, y1) {
                    let top = Double(y0) / Double(h)
                    let span = Double((y1 - y0) & ~1) / Double(h)
                    let found = recognise(crop, kinds: kinds, literals: wanted, thorough: options.thorough).map { hit -> Hit in
                        var r = hit.rect
                        r.origin.y = top + r.origin.y * span
                        r.size.height *= span
                        return Hit(rect: r, kind: hit.kind)
                    }
                    // Anything the previous frame saw outside the band is still there.
                    let kept = prev.read.hits.filter {
                        $0.rect.maxY <= top || $0.rect.minY >= top + span
                    }
                    read.hits = kept + found
                    incremental = true
                    partial += 1
                    sinceFull += 1
                }

                if !incremental {
                    if let frame = wrap(base, w, h) {
                        read.hits = recognise(frame, kinds: kinds, literals: wanted,
                                              thorough: options.thorough)
                    }
                    sinceFull = 0
                }
                if let sig { previous = (sig, read) } else { previous = nil }
                if sampled % 8 == 0 { progress(min(1, Double(sampled) / Double(expected))) }
            }
        }

        out.fileHandleForReading.closeFile()
        task.waitUntilExit()
        progress(1)
        let elapsed = Date().timeIntervalSince(began)

        var dets: [Detection] = []
        for (read, time) in plan {
            dets += read.hits.map { Detection(rect: $0.rect, kind: $0.kind, time: time) }
        }

        let boxes = consolidate(merge(dets, interval: step, duration: duration,
                                      options: options, until: to ?? duration),
                                log: log)
        let short = task.terminationStatus != 0 || sampled < expected * 9 / 10
        if report {
            describe(boxes, name: url.lastPathComponent,
                     detail: "\(sampled) sampled frames"
                        + " (\(sampled - skipped - partial) read, \(partial) part-read, "
                        + "\(skipped) unchanged)" + String(format: " in %.1fs", elapsed),
                     log: log)
            if short {
                log("  ⚠️ only \(sampled) of about \(expected) frames arrived - part of the "
                    + "clip was not inspected, so part of it is not covered.")
            }
        } else {
            // One worker of several: the parent adds these up and does the talking.
            log("stat \(sampled) \(sampled - skipped - partial) \(partial) \(skipped)")
            if short {
                log("warn only \(sampled) of about \(expected) frames arrived between "
                    + String(format: "%.0fs and %.0fs", start, start + span)
                    + " - that stretch is not fully covered.")
            }
        }
        return boxes
    }

    // MARK: Merge detections into tracks

    private static func iou(_ a: CGRect, _ b: CGRect) -> Double {
        let i = a.intersection(b)
        guard !i.isNull, i.width > 0, i.height > 0 else { return 0 }
        let inter = i.width * i.height
        return inter / (a.width * a.height + b.width * b.height - inter)
    }

    private static func merge(_ dets: [Detection], interval: Double, duration: Double,
                              options: RedactOptions, until: Double? = nil) -> [RedactBox] {
        struct Track {
            var union: CGRect
            var last: CGRect
            var start: Double
            var end: Double
            var kinds: Set<RedactKind>
        }

        var tracks: [Track] = []
        // How long a region may go unrecognised and still count as the same thing.
        //
        // Recognition flickers: a line read on one frame is missed on the next two and
        // read again on the fourth, with the text sitting there the whole time. Ending
        // the track at the first miss lifts the box off it in between, which is exactly
        // where checking the finished file kept finding things - at 59s, 92s, 108s, in
        // the gaps rather than at the edges. Three seconds covers the flicker without
        // joining two genuinely separate appearances.
        let gap = max(interval * 2.5, 3.0)

        for d in dets.sorted(by: { $0.time < $1.time }) {
            var hit: Int? = nil
            for (i, tr) in tracks.enumerated() {
                guard d.time - tr.end <= gap, iou(tr.last, d.rect) >= 0.25 else { continue }
                // A box that drifts (scrolling text) must not grow to swallow the frame.
                let u = tr.union.union(d.rect)
                guard u.width * u.height <= d.rect.width * d.rect.height * 3 else { continue }
                hit = i
                break
            }
            if let i = hit {
                tracks[i].union = tracks[i].union.union(d.rect)
                tracks[i].last = d.rect
                tracks[i].end = max(tracks[i].end, d.time)
                tracks[i].kinds.insert(d.kind)
            } else {
                tracks.append(Track(union: d.rect, last: d.rect,
                                    start: d.time, end: d.time, kinds: [d.kind]))
            }
        }

        return tracks.map { tr in
            let ex = options.pad
            let ey = options.pad + tr.union.height * 0.15
            let x = max(0, tr.union.minX - ex)
            let y = max(0, tr.union.minY - ey)
            // a detection at t may already have been on screen since the previous
            // unsampled frame, and may persist past this one
            let start = max(0, tr.start - options.hold - interval)
            // `until` is this worker's stretch; `duration` is the whole clip. A
            // literal is held to the end of the clip, not to the end of the stretch
            // that happened to see it.
            let end: Double
            if options.sticky {
                end = until ?? duration
            } else if options.stickyLiterals && tr.kinds.contains(.custom) {
                end = duration
            } else {
                end = tr.end + options.hold + interval
            }
            return RedactBox(x: x, y: y,
                             w: min(1 - x, tr.union.width + ex * 2),
                             h: min(1 - y, tr.union.height + ey * 2),
                             start: start, end: end,
                             kinds: tr.kinds)
        }
    }

    // MARK: Passing findings between processes
    //
    // Vision serialises text recognition inside a process but not between them:
    // measured on two 90-second slices, running both at once cost the slower of them
    // 6% over having the machine to itself. So a long clip is scanned by several
    // copies of this binary, each taking one stretch of it, and these two turn a
    // worker's findings into something that survives a pipe.

    static func write(_ boxes: [RedactBox]) -> String {
        boxes.map { b in
            let kinds = RedactKind.allCases.filter { b.kinds.contains($0) }.map(\.rawValue)
            return "box \(b.x) \(b.y) \(b.w) \(b.h) \(b.start) \(b.end) "
                + kinds.joined(separator: ",")
        }.joined(separator: "\n")
    }

    static func boxes(from text: String) -> [RedactBox] {
        text.split(separator: "\n").compactMap { line -> RedactBox? in
            let f = line.split(separator: " ")
            guard f.count >= 8, f[0] == "box",
                  let x = Double(f[1]), let y = Double(f[2]),
                  let w = Double(f[3]), let h = Double(f[4]),
                  let s = Double(f[5]), let e = Double(f[6]) else { return nil }
            let kinds = f[7].split(separator: ",").compactMap { RedactKind(rawValue: String($0)) }
            return RedactBox(x: x, y: y, w: w, h: h, start: s, end: e, kinds: Set(kinds))
        }
    }

    /// Public so the parent process can fold its workers' findings together.
    static func combine(_ boxes: [RedactBox], log: (String) -> Void) -> [RedactBox] {
        consolidate(boxes, log: log)
    }

    // MARK: Output

    /// Folds together regions that are in the same place at the same time.
    ///
    /// Two boxes in the same place at *different* times are two different things - a
    /// panel that showed an address at one point and something else later - and joining
    /// them leaves a box sitting over the screen for minutes after what it was hiding
    /// has gone. So the time windows have to meet: overlapping, or within a second of
    /// each other. Nothing merges across a gap.
    ///
    /// An earlier version merged on position alone to keep the filter chain short.
    /// That was the wrong trade and it was measured afterwards: on a 60-second encode,
    /// 935 boxes cost 2.5 s against a clean pass and 11 cost 0.3 s. A few hundred extra
    /// filters are affordable; a box covering half the video is not.
    private static let maxBoxes = 400

    private static func consolidate(_ boxes: [RedactBox], log: (String) -> Void) -> [RedactBox] {
        guard boxes.count > 1 else { return boxes }

        func rect(_ b: RedactBox) -> CGRect { CGRect(x: b.x, y: b.y, width: b.w, height: b.h) }

        func fold(_ input: [RedactBox], overlap: Double, maxGap: Double) -> [RedactBox] {
            var out: [RedactBox] = []
            for b in input {
                var merged = false
                for i in out.indices {
                    guard iou(rect(out[i]), rect(b)) >= overlap else { continue }
                    // Negative when the windows overlap; a positive value is the gap
                    // between them, which has to be small.
                    guard max(b.start - out[i].end, out[i].start - b.end) <= maxGap else { continue }
                    let u = rect(out[i]).union(rect(b))
                    out[i].x = u.minX; out[i].y = u.minY; out[i].w = u.width; out[i].h = u.height
                    out[i].start = min(out[i].start, b.start)
                    out[i].end = max(out[i].end, b.end)
                    out[i].kinds.formUnion(b.kinds)
                    merged = true
                    break
                }
                if !merged { out.append(b) }
            }
            return out
        }

        var out = fold(boxes.sorted { $0.start < $1.start }, overlap: 0.6, maxGap: 1)
        // Only if the chain is genuinely enormous, and still never across a real gap.
        if out.count > maxBoxes { out = fold(out, overlap: 0.4, maxGap: 3) }
        if out.count != boxes.count {
            log("  folded \(boxes.count) overlapping region(s) into \(out.count)")
        }
        return out
    }

    /// The log line a person reads before deciding whether to share the file, and the
    /// list of what will be covered and when.
    static func describe(_ boxes: [RedactBox], name: String, detail: String,
                         log: (String) -> Void) {
        guard !boxes.isEmpty else {
            log("  \(name): nothing matched across \(detail)")
            return
        }
        log("  \(name): \(summary(boxes)) across \(detail)")
        for b in boxes.prefix(40) {
            let names = RedactKind.allCases.filter { b.kinds.contains($0) }.map(\.label)
            log(String(format: "    %@ %.1fs-%.1fs", names.joined(separator: "+"), b.start, b.end))
        }
        if boxes.count > 40 { log("    … \(boxes.count - 40) more") }
    }

    static func summary(_ boxes: [RedactBox]) -> String {
        let counts = RedactKind.allCases.compactMap { k -> String? in
            let n = boxes.filter { $0.kinds.contains(k) }.count
            return n == 0 ? nil : "\(n) \(k.label)"
        }
        return counts.isEmpty ? "none" : counts.joined(separator: ", ")
    }

    /// ffmpeg filter fragment, in pixels of the output canvas. The single quotes around
    /// `between` are what keep its commas from splitting the filter chain, and a box
    /// that covers the whole clip drops the expression altogether rather than have
    /// ffmpeg evaluate a condition that is always true.
    static func filterChain(_ boxes: [RedactBox], w: Int, h: Int, duration: Double = 0,
                            from: Double = 0, to: Double = .infinity) -> String {
        boxes.compactMap { b -> String? in
            // Re-encoding one segment of a clip: drop the boxes that have nothing to
            // do with it, and put the rest on that segment's clock, which starts at 0.
            guard b.end > from, b.start < to else { return nil }
            let b = RedactBox(x: b.x, y: b.y, w: b.w, h: b.h,
                              start: max(0, b.start - from),
                              end: min(b.end, to) - from,
                              kinds: b.kinds)
            let x = min(w - 2, max(0, Int((b.x * Double(w)).rounded(.down))))
            let y = min(h - 2, max(0, Int((b.y * Double(h)).rounded(.down))))
            let bw = max(2, min(w - x, Int((b.w * Double(w)).rounded(.up))))
            let bh = max(2, min(h - y, Int((b.h * Double(h)).rounded(.up))))
            let s = String(format: "%.2f", max(0, b.start))
            let e = String(format: "%.2f", b.end)
            let window = to.isFinite ? to - from : duration
            let always = b.start <= 0.001 && window > 0 && b.end >= window - 0.001
            let when = always ? "" : ":enable='between(t,\(s),\(e))'"
            return "drawbox=x=\(x):y=\(y):w=\(bw):h=\(bh):color=black:t=fill" + when
        }.joined(separator: ",")
    }
}
