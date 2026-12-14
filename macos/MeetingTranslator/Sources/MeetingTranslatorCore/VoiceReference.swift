import Darwin
import Foundation

public struct VoiceReference {
    private let root: URL
    public let directory: URL
    public var audio: URL { directory.appending(path: "ref.wav") }

    public init() throws {
        try self.init(root: InterpreterVoice.directory)
    }

    init(root: URL) throws {
        self.root = root
        directory = root.appending(path: ".recording-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }

    static func exists(at location: URL) -> Bool {
        ["ref.wav", "ref.txt"].allSatisfy { FileManager.default.isReadableFile(atPath: location.appending(path: $0).path) }
    }

    static func active(in root: URL) -> URL {
        let saved = root.appending(path: "Reference")
        return exists(at: saved) ? saved : root
    }

    public func prepare(transcript: String) throws {
        let line = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !line.isEmpty else { throw CocoaError(.fileWriteUnknown) }
        try line.write(to: directory.appending(path: "ref.txt"), atomically: true, encoding: .utf8)
    }

    public func save() throws {
        guard Self.exists(at: directory) else { throw CocoaError(.fileReadNoSuchFile) }
        let saved = root.appending(path: "Reference")
        if FileManager.default.fileExists(atPath: saved.path) {
            guard renamex_np(directory.path, saved.path, UInt32(RENAME_SWAP)) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            discard()
        } else {
            try FileManager.default.moveItem(at: directory, to: saved)
        }
    }

    public func discard() {
        try? FileManager.default.removeItem(at: directory)
    }
}
