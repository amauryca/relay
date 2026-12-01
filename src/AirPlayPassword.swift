import Foundation
import Darwin

struct AirPlayPassword {
    let file: URL

    func load() throws -> String {
        // Publish only a complete file, including when two app copies start together.
        let candidate = String(Int.random(in: 10_000_000...99_999_999))
        let temporary = file.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
        let descriptor = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard descriptor >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        defer { try? FileManager.default.removeItem(at: temporary) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        try handle.write(contentsOf: Data("pw \(candidate)\n".utf8))
        try handle.close()
        if link(temporary.path, file.path) != 0 && errno != EEXIST {
            throw POSIXError(.init(rawValue: errno) ?? .EIO)
        }
        let config = try String(contentsOf: file, encoding: .utf8)
        let value = String(config.dropFirst(3).prefix(8))
        guard config == "pw \(value)\n", value.utf8.count == 8,
              value.utf8.allSatisfy({ (48...57).contains($0) }) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return value
    }
}
