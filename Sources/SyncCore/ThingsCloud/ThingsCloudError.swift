import Foundation

public enum ThingsCloudError: Error, LocalizedError, Equatable {
    case invalidCredentials
    case http(Int, String)
    case invalidChange([String])
    case notFound(String)
    case decoding(String)
    case changedMeanwhile(String)

    public var errorDescription: String? {
        switch self {
        case .invalidCredentials:
            return "Things Cloud rejected the email or password."
        case let .http(status, body):
            let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
            return "Things Cloud returned HTTP \(status)" + (trimmed.isEmpty ? "." : ": \(trimmed.prefix(200))")
        case let .invalidChange(problems):
            return "Refusing to write data Things cannot decode:\n- " + problems.prefix(20).joined(separator: "\n- ")
        case let .notFound(what):
            return "Not found in Things: \(what)."
        case let .decoding(detail):
            return "Could not read the Things Cloud response: \(detail)"
        case let .changedMeanwhile(what):
            return "\(what) changed in Things during the sync; it is retried on the next pass."
        }
    }
}
