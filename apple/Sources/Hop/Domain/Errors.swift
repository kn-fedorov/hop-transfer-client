import Foundation

func describe(_ error: Error) -> String {
    if let e = error as? HopError { return errorMessage(error: e) }
    return error.localizedDescription
}

extension Error {
    /// The server went away, as opposed to refusing something.
    var isConnectionLost: Bool {
        if case .Connection = self as? HopError { return true }
        return false
    }
}
