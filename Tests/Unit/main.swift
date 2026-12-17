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
        print(String(format: "Unit checks passed in %.3f s", ProcessInfo.processInfo.systemUptime - start))
    }
}
