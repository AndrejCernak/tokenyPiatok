import SwiftUI
import Foundation

final class DebugLog: ObservableObject {
    static let shared = DebugLog()

    @Published private(set) var lines: [String] = []
    private let queue = DispatchQueue(label: "DebugLog.queue")
    private let maxLines = 200

    private var inputPipe: Pipe?
    private var originalStdout: Int32 = -1
    private var originalStderr: Int32 = -1

    private init() {}

    func start() {
        guard inputPipe == nil else { return }

        let pipe = Pipe()
        inputPipe = pipe

        // Backup originals (aby Xcode console fungoval normálne)
        originalStdout = dup(fileno(stdout))
        originalStderr = dup(fileno(stderr))

        // Redirect stdout & stderr do nášho pipe
        setvbuf(stdout, nil, _IONBF, 0)
        setvbuf(stderr, nil, _IONBF, 0)
        dup2(pipe.fileHandleForWriting.fileDescriptor, fileno(stdout))
        dup2(pipe.fileHandleForWriting.fileDescriptor, fileno(stderr))

        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else { return }

            // Tee späť do Xcode console
            if let self {
                _ = data.withUnsafeBytes { ptr in
                    write(self.originalStdout, ptr.baseAddress, data.count)
                }
            }

            if let text = String(data: data, encoding: .utf8) {
                let newLines = text
                    .split(separator: "\n", omittingEmptySubsequences: true)
                    .map(String.init)
                guard !newLines.isEmpty else { return }

                DispatchQueue.main.async {
                    self?.append(newLines)
                }
            }
        }

        append(["📋 DebugLog started at \(Date())"])
    }

    private func append(_ newLines: [String]) {
        lines.append(contentsOf: newLines)
        if lines.count > maxLines {
            lines.removeFirst(lines.count - maxLines)
        }
    }

    func clear() {
        lines.removeAll()
    }

    func copyToClipboard() {
        UIPasteboard.general.string = lines.joined(separator: "\n")
    }
}
