import Foundation

extension Error {
    /// For the session's log. The domain and code can be looked up, and the message says what it means.
    var logDescription: String {
        let error = self as NSError
        return "\(error.domain) \(error.code): \(error.localizedDescription)"
    }
}
