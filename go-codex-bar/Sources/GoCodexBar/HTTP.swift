import Foundation

extension URLSession {
    /// For account APIs: keeps no cookies or cache, so nothing from one account's requests rides along with
    /// another account's.
    static let withoutCookies: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: configuration)
    }()
}

enum OAuthErrorBody {
    /// The error code of an OAuth error reply: `{"error": "code"}`, `{"error": {"code"|"type": "code"}}`, or
    /// `{"code": "code"}`, lowercased.
    static func code(from data: Data) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let code: String? = if let error = object["error"] as? [String: Any] {
            (error["code"] as? String) ?? (error["type"] as? String)
        } else {
            (object["error"] as? String) ?? (object["code"] as? String)
        }
        return code?.lowercased()
    }
}

enum FormBody {
    /// An `application/x-www-form-urlencoded` body. Values are fully escaped, so `+`, `/` and `=` in tokens survive.
    static func encode(_ pairs: [(String, String)]) -> Data {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        let body = pairs.map { key, value in
            let encoded = value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
            return "\(key)=\(encoded)"
        }.joined(separator: "&")
        return Data(body.utf8)
    }
}
