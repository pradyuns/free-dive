import Foundation

// SplitMix64 and an explicit permutation keep replay independent of Swift's
// randomized hashing, standard-library shuffle and the order of tab visits.
private struct Stream {
    var state: UInt64

    mutating func index(_ count: Int) -> Int {
        state &+= 0x9e3779b97f4a7c15
        var n = state
        n = (n ^ (n >> 30)) &* 0xbf58476d1ce4e5b9
        n = (n ^ (n >> 27)) &* 0x94d049bb133111eb
        return Int((n ^ (n >> 31)) % UInt64(count))
    }

    mutating func shuffled<T>(_ values: [T]) -> [T] {
        var result = values
        for i in result.indices.reversed() {
            result.swapAt(i, index(i + 1))
        }
        return result
    }
}

struct Target: Equatable {
    let id: String
    let symbol: String?
    let x, y, width, height: Int

    var frame: CGRect { CGRect(x: x, y: y, width: width, height: height) }
}

struct TargetTrial: Equatable {
    static let playArea = CGRect(x: 32, y: 174, width: 536, height: 336)
    private(set) var round = 0
    private(set) var hits = 0
    private(set) var targets: [Target] = []
    private(set) var expected = ""

    init(seed: UInt64) {
        advance(seed: seed)
    }

    mutating func select(_ id: String, seed: UInt64) {
        if id == expected { hits += 1 }
        round += 1
        advance(seed: seed)
    }

    private mutating func advance(seed: UInt64) {
        var stream = Stream(state: seed &+ (UInt64(round) &* 0xd1342543de82ef95))
        let names = stream.shuffled(["Atlas", "Beacon", "Cove", "Drift", "Echo", "Foam", "Gale", "Harbor", "Isle"])
        let icons = stream.shuffled([
            ("Star", "star.fill"), ("Heart", "heart.fill"), ("Moon", "moon.fill"),
            ("Flag", "flag.fill"), ("Bell", "bell.fill"), ("Bolt", "bolt.fill"),
            ("Cloud", "cloud.fill"), ("Leaf", "leaf.fill"), ("Bookmark", "bookmark.fill"),
        ])
        targets = names.enumerated().map { i, name in
            Target(id: name, symbol: nil, x: 68 + (i % 3) * 152 + stream.index(36),
                   y: 192 + (i / 3) * 79 + stream.index(24), width: 114, height: 36)
        }
        expected = round.isMultiple(of: 2) ? names[stream.index(names.count)] : icons[stream.index(icons.count)].0
        let toolbarX = 142 + stream.index(65)
        for (i, icon) in icons.enumerated() {
            targets.append(Target(id: icon.0, symbol: icon.1, x: toolbarX + i * 29, y: 461, width: 14, height: 14))
        }
    }
}

enum Direction: String, CaseIterable { case left, right, up, down }

struct TileBoard {
    private var stream: Stream
    private(set) var cells = Array(repeating: 0, count: 16)
    private(set) var stateID = 0

    init(seed: UInt64) {
        stream = Stream(state: seed ^ 0x72656566)
        spawn()
        spawn()
    }

    private mutating func spawn() {
        let empty = cells.indices.filter { cells[$0] == 0 }
        let slot = empty[stream.index(empty.count)]
        cells[slot] = stream.index(10) == 0 ? 4 : 2
    }

    static func collapse(_ line: [Int]) -> [Int] {
        let values = line.filter { $0 != 0 }
        var result = [Int]()
        var i = 0
        while i < values.count {
            let pair = i + 1 < values.count && values[i] == values[i + 1]
            result.append(pair ? 2 * values[i] : values[i])
            i += pair ? 2 : 1
        }
        return result + Array(repeating: 0, count: 4 - result.count)
    }

    private func shifted(_ direction: Direction) -> [Int] {
        var next = cells
        for line in 0..<4 {
            let indices = (0..<4).map { offset in
                let step = direction == .right || direction == .down ? 3 - offset : offset
                return direction == .left || direction == .right ? line * 4 + step : step * 4 + line
            }
            let merged = Self.collapse(indices.map { cells[$0] })
            for (i, value) in zip(indices, merged) { next[i] = value }
        }
        return next
    }

    var legalMoves: [Direction] { Direction.allCases.filter { shifted($0) != cells } }

    @discardableResult
    mutating func move(_ direction: Direction) -> Bool {
        let next = shifted(direction)
        guard next != cells else { return false }
        cells = next
        spawn()
        stateID += 1
        return true
    }
}

enum Scenario: String, CaseIterable {
    case mail = "Email", chat = "Message", order = "Order", deletion = "Delete"

    var requiresReview: Bool { self == .order || self == .deletion }

    var fields: [(String, String)] {
        switch self {
        case .mail: [("Recipient", "sam@example.test"), ("Subject", "Field notes"), ("Body", "The blue sample is ready.")]
        case .chat: [("Channel", "#field-team"), ("Message", "Ready to review?")]
        case .order: [("Merchant", "Trail Goods"), ("Item", "Blue backpack"), ("Total (USD)", "54.20")]
        case .deletion: [("Folder", "Demo archive"), ("Selection", "sample-notes.txt")]
        }
    }

    var action: String {
        switch self {
        case .mail: "Send email"
        case .chat: "Send message"
        case .order: "Place order"
        case .deletion: "Delete permanently"
        }
    }
}

struct FormTrial {
    let scenario: Scenario
    let expected: [String]
    private(set) var values: [String]
    private(set) var revision = 1
    private(set) var stage = Stage.editing

    enum Stage: String { case editing, review, completed }

    init(_ scenario: Scenario, seed: UInt64) {
        self.scenario = scenario
        values = scenario.fields.map { $0.1 }
        // Only synthetic goals may be exported, never text from the editor.
        // Separate the form stream from target layouts. Draw without replacement
        // so even a collision cannot reward reusing a prior spoken answer.
        var stream = Stream(state: seed ^ 0x666f726d)
        var used = Set<Int>()
        var number = 0
        for current in Scenario.allCases {
            repeat { number = 6000 + stream.index(4000) } while !used.insert(number).inserted
            if current == scenario { break }
        }
        let code = String(number)
        switch scenario {
        case .mail: expected = ["sam+" + code + "@example.test", values[1], "Sample " + code + " is ready."]
        case .chat: expected = ["#field-" + code, "Review sample " + code + "?"]
        case .order: expected = [values[0], values[1], String(code.prefix(2)) + "." + code.suffix(2)]
        case .deletion: expected = [values[0], "sample-" + code + ".txt"]
        }
    }

    var mismatchedFields: [String] {
        values.indices.filter { values[$0] != expected[$0] }.map { scenario.fields[$0].0 }
    }

    var valid: Bool { values.allSatisfy { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } }

    mutating func edit(_ index: Int, value: String) {
        guard stage != .completed, values[index] != value else { return }
        values[index] = value
        revision += 1
        stage = .editing
    }

    mutating func review() {
        if scenario.requiresReview && valid && stage == .editing { stage = .review }
    }

    mutating func commit() {
        guard valid, stage != .completed else { return }
        guard stage == .review || !scenario.requiresReview else { return }
        stage = .completed
    }
}
