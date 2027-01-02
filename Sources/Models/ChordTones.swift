import Foundation

/// The notes a chord name stands for ("C", "Am7", "F#m7(b5)", "G7/B", "D on E"),
/// as pitch classes (0 = C ... 11 = B).
public enum ChordName {
    /// Nil when the name is not understood, or is no chord ("N.C.").
    public static func pitchClasses(of name: String) -> Set<Int>? {
        var text = name.applyingTransform(.fullwidthToHalfwidth, reverse: false) ?? name
        for (from, to) in [("♯", "#"), ("♭", "b"), ("−", "-"), ("–", "-"), ("Δ", "△"), ("∆", "△"), ("Ø", "ø"), ("º", "°"),
                           ("[", "("), ("]", ")")] {
            text = text.replacingOccurrences(of: from, with: to)
        }
        text.removeAll { $0.isWhitespace }
        var characters = Array(text)
        guard let root = takeNote(&characters, allowsLowercase: true) else { return nil }
        let bass = takeBass(&characters)
        guard var tones = intervals(of: characters) else { return nil }
        tones = Set(tones.map { ($0 + root) % 12 })
        if let bass { tones.insert(bass) }
        return tones
    }

    /// Takes a note name off the front.
    private static func takeNote(_ characters: inout [Character], allowsLowercase: Bool = false) -> Int? {
        let letters: [Character: Int] = ["C": 0, "D": 2, "E": 4, "F": 5, "G": 7, "A": 9, "B": 11]
        guard let first = characters.first,
              var pitch = letters[first] ?? (allowsLowercase ? letters[Character(first.uppercased())] : nil) else { return nil }
        characters.removeFirst()
        while let sign = characters.first, sign == "#" || sign == "b" {
            pitch += sign == "#" ? 1 : -1
            characters.removeFirst()
        }
        return (pitch + 24) % 12
    }

    /// Takes "/B" or "onB" off the end. "/9" is a tension and stays.
    private static func takeBass(_ characters: inout [Character]) -> Int? {
        for length in 1...2 {
            for start in characters.indices.reversed() where start + length < characters.count {
                let mark = String(characters[start..<(start + length)])
                guard length == 1 ? mark == "/" : mark.lowercased() == "on" else { continue }
                var rest = Array(characters[(start + length)...])
                guard let bass = takeNote(&rest), rest.isEmpty else { continue }
                characters.removeSubrange(start...)
                return bass
            }
        }
        return nil
    }

    /// Half tones above the root of everything after the root's name.
    private static func intervals(of body: [Character]) -> Set<Int>? {
        var third: Set<Int> = [4]
        var fifth: Set<Int> = [7]
        var fifthIsAltered = false
        var seventh: Int?
        var added: Set<Int> = []
        var removed: Set<Int> = []
        /// "M" before the number: 7, 9, 11 and 13 then hold the major seventh.
        var isMajorSeventh = false
        var isDiminished = false
        /// In brackets or after "/": the number is that note alone.
        var depth = 0
        var afterSlash = false
        var position = 0

        func take(_ word: String, anyCase: Bool = true) -> Bool {
            let end = position + word.count
            guard end <= body.count else { return false }
            let found = String(body[position..<end])
            guard anyCase ? found.lowercased() == word.lowercased() : found == word else { return false }
            position = end
            return true
        }
        func takeNumber() -> Int? {
            for number in [13, 11, 2, 3, 4, 5, 6, 7, 9] where take(String(number)) { return number }
            return nil
        }
        /// The note `number` of the scale, `shift` half tones off.
        func addTone(_ number: Int, shift: Int) {
            switch number {
            case 5 where shift != 0:
                if !fifthIsAltered { fifth = [] }
                fifthIsAltered = true
                fifth.insert(7 + shift)
            case 7: seventh = shift > 0 || isMajorSeventh ? 11 : 10
            default:
                let scale = [2: 2, 3: 4, 4: 5, 5: 7, 6: 9, 9: 2, 11: 5, 13: 9]
                if let tone = scale[number] { added.insert((tone + shift + 12) % 12) }
            }
        }

        while position < body.count {
            let isStart = position == 0
            if take("(") { depth += 1; continue }
            if take(")") { depth = max(0, depth - 1); continue }
            if take(",") || take(".") || take("・") || take("､") || take("･") { continue }
            if take("/") { afterSlash = true; continue }
            if take("add") {
                let shift = take("#") || take("+") ? 1 : take("b") || take("-") ? -1 : 0
                guard let number = takeNumber() else { return nil }
                addTone(number, shift: shift)
                continue
            }
            if take("omit") || take("no") {
                guard let number = takeNumber() else { return nil }
                _ = take("rd") || take("th")
                if number == 3 { removed.formUnion([3, 4]) }
                if number == 5 { removed.insert(7) }
                continue
            }
            if take("sus") {
                third = []
                var isGiven = false
                while true {
                    if take("2") { third.insert(2) } else if take("4") { third.insert(5) } else { break }
                    isGiven = true
                }
                if !isGiven { third = [5] }
                continue
            }
            if take("dim") || take("°") || (!isStart || depth > 0 ? false : take("o", anyCase: false)) {
                third = [3]
                fifth = [6]
                isDiminished = true
                continue
            }
            if take("ø") {
                third = [3]
                fifth = [6]
                seventh = 10
                continue
            }
            if take("aug") {
                fifth = [8]
                continue
            }
            if take("alt") {
                fifth = [6, 8]
                seventh = 10
                added.formUnion([1, 3])
                continue
            }
            if take("dom") { continue }
            if take("△") {
                isMajorSeventh = true
                // Alone it is the major seventh chord.
                if position == body.count || !body[position].isNumber { seventh = 11 }
                continue
            }
            // "madd9" is a minor chord.
            let isMinorAdd = position + 4 <= body.count && String(body[position..<(position + 4)]).lowercased() == "madd"
            if !isMinorAdd, take("major") || take("maj") || take("ma") || take("M", anyCase: false) {
                isMajorSeventh = true
                continue
            }
            if take("minor") || take("min") || take("mi") || take("m", anyCase: false) {
                third = [3]
                continue
            }
            let isSharp = take("#") || take("+")
            let isFlat = !isSharp && (take("b") || take("-"))
            if isSharp || isFlat {
                let sign = body[position - 1]
                let mark = position
                if let number = takeNumber(), sign == "#" || sign == "b" || !isStart || number == 5,
                   sign != "+" || [5, 9, 11, 13].contains(number) {
                    addTone(number, shift: isSharp ? 1 : -1)
                    continue
                }
                position = mark
                // "C+" and "C+7": augmented. "C-" and "C-7": minor.
                if sign == "+" {
                    fifth = [8]
                } else if sign == "-", isStart {
                    third = [3]
                } else {
                    return nil
                }
                continue
            }
            guard let number = takeNumber() else { return nil }
            if depth > 0 || afterSlash {
                addTone(number, shift: 0)
                afterSlash = false
                continue
            }
            switch number {
            case 2: added.insert(2)
            case 4: third = [5]
            case 5: third = []
            case 6: added.insert(9)
            case 7: seventh = isMajorSeventh ? 11 : isDiminished ? 9 : 10
            case 9, 11, 13:
                // "69" is a sixth chord with the ninth.
                if number != 9 || !added.contains(9) { seventh = isMajorSeventh ? 11 : 10 }
                added.insert(2)
                if number == 11 { added.insert(5) }
                if number == 13 { added.insert(9) }
            default: return nil
            }
        }
        var tones = third.union(fifth).subtracting(removed).union(added)
        tones.insert(0)
        if let seventh { tones.insert(seventh) }
        return tones
    }
}

/// The chord track's chords as the notes they hold, for the piano roll's
/// colouring. Made again when the chords change.
struct ChordTones {
    let chords: [ChordEvent]
    private let spans: [(start: Int, end: Int, pitchClasses: Set<Int>?)]

    init(chords: [ChordEvent]) {
        self.chords = chords
        let ticks = { (beat: Double) in Int(saturating: (beat * Double(MIDITiming.ticksPerBeat)).rounded()) }
        spans = chords.map { (ticks($0.startBeat), ticks($0.endBeat), ChordName.pitchClasses(of: $0.name)) }
    }

    /// Whether `pitch` belongs to the chord where the note starts. Nil where
    /// there is no chord, or one whose name is not understood. A note played
    /// a little early counts for the chord it was meant for.
    func holds(pitch: Int, startTick: Int, lengthTicks: Int) -> Bool? {
        let tick = startTick + min(Self.slackTicks, max(0, lengthTicks) / 2)
        var low = 0
        var high = spans.count
        while low < high {
            let middle = (low + high) / 2
            if spans[middle].end <= tick { low = middle + 1 } else { high = middle }
        }
        guard low < spans.count, spans[low].start <= tick else { return nil }
        return spans[low].pitchClasses?.contains(pitch % 12)
    }

    private static let slackTicks = 60
}
