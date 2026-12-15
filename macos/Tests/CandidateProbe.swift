import Foundation

// Exercise the production transport independently of fixture image size.
@main
struct CandidateProbe {
    static func main() throws {
        let candidate = try Candidate(path: CommandLine.arguments[1])
        defer { candidate.close() }
        let payload = String(repeating: "A", count: 4 * 1024 * 1024)
        let start = DispatchTime.now().uptimeNanoseconds
        do {
            guard case .arrow(.left) = try candidate.request(["png": payload]) else {
                throw SessionError.invalid
            }
            print("reply")
        } catch SessionError.transport {
            print(Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9)
        }
    }
}
