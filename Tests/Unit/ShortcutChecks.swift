enum ShortcutChecks {
    private struct Failure: Error, CustomStringConvertible { let description: String }
    private static func expect(_ condition: Bool, _ name: String, line: Int = #line) throws {
        if !condition { throw Failure(description: "ShortcutChecks.swift:\(line) \(name)") }
    }

    static func runAll() throws {
        let zero = KeyboardReport()
        for (side, ctrl): (HIDModifiers, HIDModifiers) in [(.leftCommand, .leftControl), (.rightCommand, .rightControl)] {
            let held = KeyboardReport(modifiers: ctrl.rawValue)
            for mode in [KeyboardMappingMode.standard, .macFriendly] {
                for synthetic in [false, true] {
                    for lostUp in [false, true] {
                        var input = InputState()
                        input.mappingMode = mode
                        input.cmdVPastesRemote = true
                        if !synthetic { try expect(input.flagsChanged(side).isEmpty, "early Win") }
                        let down = input.keyDown(keyCode: 9, modifiers: side)
                        try expect(down == [held, KeyboardReport(modifiers: ctrl.rawValue, keys: [25])],
                                   "\(mode) remote paste \(down)")
                        if !lostUp {
                            try expect(input.keyUp(keyCode: 9) == [synthetic ? zero : held], "V release")
                        }
                        try expect(input.flagsChanged([]) == (synthetic && !lostUp ? [] : [zero]), "Cmd release")
                        try expect(input.keys.isEmpty && input.syntheticModifiers.isEmpty, "orphan V")
                        try expect(input.keyUp(keyCode: 9).isEmpty, "late keyUp")
                    }
                }
                for (code, usage): (UInt16, UInt8) in [(2, 7), (14, 8)] {
                    for lostUp in [false, true] {
                        var input = InputState()
                        input.mappingMode = mode
                        input.cmdVPastesRemote = true
                        let edit: UInt16 = mode == .standard ? 9 : 8
                        _ = input.flagsChanged(side)
                        _ = input.keyDown(keyCode: edit)
                        if !lostUp { try expect(input.keyUp(keyCode: edit) == [held], "unexpected Win tap") }
                        let next = input.keyDown(keyCode: code, modifiers: side)
                        try expect(next.last == KeyboardReport(modifiers: side.rawValue, keys: [usage]),
                                   "\(mode) C/V → D/E \(next)")
                        try expect(next.dropLast().allSatisfy { $0.keys.isEmpty }, "stale key in new chord")
                        try expect(input.flagsChanged([]) == [zero] && input.keyUp(keyCode: edit).isEmpty, "late edit")
                    }
                }
            }

            for mode in KeyboardMappingMode.allCases {
                var chord = InputState()
                chord.mappingMode = mode
                _ = chord.keyDown(keyCode: 0)
                _ = chord.flagsChanged(side)
                _ = chord.keyDown(keyCode: 8, modifiers: side)
                // AppKit consumed C's keyUp. Keep A, which predates the shortcut.
                try expect(chord.keyDown(keyCode: 123, modifiers: side).last?.keys == [4, 80],
                           "C survived Command+Left in \(mode)")
                try expect(chord.flagsChanged([]).last == KeyboardReport(keys: [4]) &&
                           chord.keyUp(keyCode: 8).isEmpty && chord.keyUp(keyCode: 0) == [zero], "stuck shortcut")
                var empty = InputState()
                empty.mappingMode = mode
                for flags in [side, side.union(.leftShift), side, []] {
                    try expect(empty.flagsChanged(flags).allSatisfy { $0.modifiers & 0x88 == 0 },
                               "empty Command+Shift leaked Win in \(mode)")
                }
            }
            var input = InputState()
            input.cmdVPastesRemote = true
            for other: HIDModifiers in [.leftShift, .rightOption, .leftControl] {
                input.reset()
                let chord = side.union(other)
                _ = input.flagsChanged(chord)
                try expect(input.keyDown(keyCode: 9, modifiers: chord).last == KeyboardReport(modifiers: chord.rawValue, keys: [25]),
                           "non-pure standard paste remapped")
            }
            input.reset()
            input.mappingMode = .macFriendly
            let shift = side.union(.rightShift)
            var reports = input.flagsChanged(side)
            reports += input.flagsChanged(shift)
            reports += input.keyDown(keyCode: 6, modifiers: shift)
            try expect(reports.allSatisfy { $0.modifiers & 0x88 == 0 } &&
                       reports.last == KeyboardReport(modifiers: ctrl.rawValue | 32, keys: [29]), "Win leaked into redo \(reports)")
            _ = input.keyUp(keyCode: 6)
            try expect(input.flagsChanged(side) == [held], "Shift release")
            try expect(input.flagsChanged(.command) == [KeyboardReport(modifiers: 17)], "dual command")
            let otherSide = HIDModifiers.command.subtracting(side)
            try expect(input.flagsChanged(otherSide) == [KeyboardReport(modifiers: otherSide.commandAsControl.rawValue)],
                       "Command handoff")
            try expect(input.flagsChanged([]) == [zero], "handoff release")

            _ = input.flagsChanged(side)
            _ = input.keyDown(keyCode: 8)
            _ = input.keyUp(keyCode: 8)
            try expect(input.beginMouseGesture(windowActive: true), "mouse down")
            let mouse = input.synchronizeMouseModifiers(side)
            try expect(mouse == [KeyboardReport(modifiers: side.rawValue)], "click inherited editing Ctrl \(mouse)")
            try expect(input.endMouseGesture() && input.finishMouseModifiers().isEmpty && input.flagsChanged([]) == [zero],
                       "mouse command release")
            for key: UInt16 in [8, 2, 14] {
                let report = input.keyDown(keyCode: key, modifiers: side)
                try expect(report.last?.modifiers == (key == 8 ? ctrl.rawValue : side.rawValue), "synthetic keyboard")
                try expect(input.keyUp(keyCode: key) == [zero] && input.flagsChanged([]).isEmpty, "synthetic release")
            }
            _ = input.keyDown(keyCode: 8, modifiers: side)
            try expect(input.keyDown(keyCode: 2).last == KeyboardReport(keys: [7]), "lost synthetic up contaminated D")
            input.reset()
            _ = input.keyDown(keyCode: 8, modifiers: side)
            try expect(input.keyDown(keyCode: 6, modifiers: side).last == KeyboardReport(modifiers: ctrl.rawValue, keys: [29]),
                       "consumed C keyUp polluted synthetic undo")
            try expect(input.keyUp(keyCode: 6) == [zero] && input.keyUp(keyCode: 8).isEmpty, "synthetic owner stuck")
            _ = input.keyDown(keyCode: 8, modifiers: side)
            _ = input.flagsChanged(.command)
            try expect(input.flagsChanged(otherSide) == [KeyboardReport(modifiers: otherSide.commandAsControl.rawValue, keys: [6])],
                       "synthetic Cmd did not yield to physical flags")
            try expect(input.flagsChanged([]) == [zero] && input.keys.isEmpty, "physical release")
            _ = input.flagsChanged(side)
            _ = input.keyDown(keyCode: 8)
            try expect(input.keyDown(keyCode: 6).last?.keys == [29], "consumed physical C keyUp polluted undo")
            try expect(input.flagsChanged([]) == [zero], "undo release")
            input.reset()
            _ = input.flagsChanged(side)
            try expect(input.flagsChanged([]) == [KeyboardReport(modifiers: side.rawValue), zero], "intentional Win tap")
        }
    }
}
