import Darwin
import Foundation
import Security
#if SWIFT_PACKAGE
import CredentialVault
#endif

// Codex invokes the command directly with a pipe for stdout. Accept an opaque ID only.
let arguments = CommandLine.arguments
var stdoutInfo = stat()
guard arguments.count == 4, arguments[1] == "credential", arguments[2] == "--id",
      let id = UUID(uuidString: arguments[3]),
      arguments[3] == id.uuidString.lowercased(),
      fstat(STDOUT_FILENO, &stdoutInfo) == 0,
      stdoutInfo.st_mode & S_IFMT == S_IFIFO else { exit(64) }

guard SecKeychainSetUserInteractionAllowed(false) == errSecSuccess,
      let keyData = try? RouteCredentialVault.read(.codexKey, account: id.uuidString.lowercased()),
      let key = String(data: keyData, encoding: .utf8), RouteCredentialVault.validKey(key) else {
    FileHandle.standardError.write(Data("BeeBridge credential is unavailable.\n".utf8))
    exit(1)
}

// Only the stdout protocol carries credential bytes. Handle a closed reader without an exception log.
_ = signal(SIGPIPE, SIG_IGN)
do {
    try FileHandle.standardOutput.write(contentsOf: keyData + Data([10]))
} catch {
    exit(1)
}
