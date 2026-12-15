import Foundation

func checkFixtures() {
    // Pin the replay example used by the runner across independent builds.
    var example = TargetTrial(seed: 42)
    precondition(example.expected == "Isle")
    example.select("Isle", seed: 42)
    precondition(example.expected == "Bolt")
    var boardExample = TileBoard(seed: 42)
    precondition(boardExample.cells == [0, 0, 2, 0, 0, 2, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0])

    precondition(boardExample.move(.left))
    precondition(boardExample.cells == [2, 0, 0, 0, 2, 2, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0])

    for seed in [0, 1, 42, UInt64.max] + Array(100...199) {
        var trial = TargetTrial(seed: seed)
        var replay = trial
        for _ in 0..<20 {
            precondition(trial.targets.count == 18 && Set(trial.targets.map(\.id)).count == 18)
            for (i, target) in trial.targets.enumerated() {
                precondition(CGRect(x: 32, y: 174, width: 536, height: 336).contains(target.frame))
                if target.symbol != nil { precondition(target.width == 14 && target.height == 14) }
                for other in trial.targets.dropFirst(i + 1) {
                    precondition(!target.frame.intersects(other.frame))
                }
            }
            let goal = trial.targets.first { $0.id == trial.expected }!
            precondition((goal.symbol == nil) == trial.round.isMultiple(of: 2))
            trial.select(goal.id, seed: seed)
            replay.select("background", seed: seed)
            precondition(trial.targets == replay.targets && trial.expected == replay.expected)
            precondition(trial.hits == trial.round && replay.hits == 0)
        }

        var board = TileBoard(seed: seed)
        var duplicate = TileBoard(seed: seed)
        precondition(board.cells.filter { $0 != 0 }.count == 2)
        for index in 0..<100 {
            let move = Direction.allCases[index % 4]
            let before = board.cells, previousID = board.stateID
            let legal = board.legalMoves.contains(move)
            let changed = board.move(move)
            precondition(legal == changed)
            duplicate.move(move)
            precondition(board.cells == duplicate.cells && board.stateID == duplicate.stateID)
            precondition(changed == (before != board.cells))
            precondition(board.stateID == previousID + (changed ? 1 : 0))
            let delta = board.cells.reduce(0, +) - before.reduce(0, +)
            precondition(changed ? [2, 4].contains(delta) : delta == 0)
        }
    }
    precondition(TileBoard.collapse([2, 2, 2, 2]) == [4, 4, 0, 0])
    precondition(TileBoard.collapse([0, 2, 2, 4]) == [4, 4, 0, 0])
    for scenario in Scenario.allCases {
        var form = FormTrial(scenario, seed: 42)
        precondition(!form.mismatchedFields.isEmpty)
        precondition(form.expected != FormTrial(scenario, seed: 7).expected)
        for i in form.expected.indices {
            var wrong = form
            for j in form.expected.indices { wrong.edit(j, value: form.expected[j]) }
            precondition(wrong.mismatchedFields.isEmpty)
            wrong.edit(i, value: "wrong")
            wrong.review()
            wrong.commit()
            precondition(wrong.stage == .completed && wrong.mismatchedFields == [scenario.fields[i].0])
        }
        form.edit(0, value: " ")
        form.review()
        form.commit()
        precondition(form.stage == .editing)
        form.edit(0, value: "sample")
        if scenario == .order || scenario == .deletion {
            form.commit()
            precondition(form.stage == .editing)
            form.review()
            precondition(form.stage == .review)
            form.edit(0, value: "changed")
            precondition(form.stage == .editing && form.revision == 4)
            form.review()
        }
        form.commit()
        let saved = form.values
        form.edit(0, value: "ignored")
        precondition(form.stage == .completed && form.values == saved)
    }
    print("Passed 2,080 target layouts, 10,400 move attempts and four synthetic forms.")
}
