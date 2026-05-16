import Foundation
import UniformTypeIdentifiers

extension URL {
    var mimeType: String {
        if let type = UTType(filenameExtension: self.pathExtension),
           let mime = type.preferredMIMEType {
            return mime
        }
        return "application/octet-stream"
    }
}
