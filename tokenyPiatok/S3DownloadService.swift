import Foundation

struct S3DownloadService {

    static func getDownloadURL(key: String) async throws -> URL {
        let url = URL(string: "https://signalingserver-f98f.onrender.com/download-url")!

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        let body = ["key": key]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, _) = try await URLSession.shared.data(for: request)

        let json = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        let urlString = json["downloadUrl"] as! String

        guard let downloadURL = URL(string: urlString) else {
            throw URLError(.badURL)
        }

        return downloadURL
    }
}
