import Foundation
import InventoryCore

func run() throws {
    var roots = Roots.current
    var args = Array(CommandLine.arguments.dropFirst())[...]
    let help = """
    project-audit [--codex PATH] [--documents PATH] [--support PATH] [--folder PATH] [--no-sizes]
    Reads local metadata. Writes a redacted JSON report to standard output.
    Supply absolute local paths. Repeat --folder for additional project roots.
    """
    while let flag = args.popFirst() {
        switch flag {
        case "--help", "-h": print(help); return
        case "--no-sizes": roots.measure = false
        case "--codex", "--documents", "--support", "--folder":
            guard let path = args.popFirst(), path.hasPrefix("/") else { throw CLIError.arguments }
            let url = URL(fileURLWithPath: path).standardizedFileURL
            switch flag {
            case "--codex": roots.codex = url
            case "--documents": roots.documents = url
            case "--support": roots.support = url
            default: roots.additional.append(url)
            }
        default: throw CLIError.arguments
        }
    }
    let inventory = Auditor.scan(roots)
    FileHandle.standardOutput.write(try inventory.redactedReport())
    FileHandle.standardOutput.write(Data([10]))
}
enum CLIError: Error { case arguments }
do { try run() }
catch { FileHandle.standardError.write(Data("Unable to complete audit. Check arguments with --help.\n".utf8)); exit(1) }

