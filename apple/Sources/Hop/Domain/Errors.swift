import Foundation

func describe(_ error: Error) -> String {
    if let e = error as? HopError { return errorMessage(error: e) }
    return error.localizedDescription
}

extension Error {
    /// Something can't go on without asking the user, which the transfer list does.
    var isAboutAccess: Bool {
        if case .Access = self as? HopError { return true }
        return false
    }

    /// The server went away, as opposed to refusing something.
    var isConnectionLost: Bool {
        if case .Connection = self as? HopError { return true }
        return false
    }
}
