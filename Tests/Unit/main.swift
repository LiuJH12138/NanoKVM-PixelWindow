import Foundation

@main
enum UnitChecks {
    static func main() throws {
        let start = ProcessInfo.processInfo.systemUptime
        try InputSerialChecks.runAll()
        print("PASS InputSerialChecks")
        try CaptureGeometryChecks.runAll()
        print("PASS CaptureGeometryChecks")
        try BatchTransferChecks.runAll()
        print("PASS BatchTransferChecks")
        try ExperienceChecks.runAll()
        print("PASS ExperienceChecks")
        try ShortcutChecks.runAll()
        print("PASS ShortcutChecks")
        try FrameChecks.runAll()
        print("PASS FrameChecks")
        try MainActor.assumeIsolated { try PanelChecks.runAll() }
        print("PASS PanelChecks")
        try MainActor.assumeIsolated { try ScreenSessionChecks.runAll() }
        print("PASS ScreenSessionChecks")
        try AudioChecks.runAll()
        print("PASS AudioChecks")
        try AutomationChecks.runAll()
        print("PASS AutomationChecks")
        print(String(format: "Unit checks passed in %.3f s", ProcessInfo.processInfo.systemUptime - start))
    }
}
