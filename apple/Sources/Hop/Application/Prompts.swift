import Foundation
import Observation

/// A host key the user is being asked to trust.
struct HostKeyPrompt: Identifiable {
    let id = UUID()
    let key: HostKeyInfo
    let answer: (Bool) -> Void
    /// Passes the answer to the one connection that asked.
    fileprivate let settle: (Bool) -> Void

    init(key: HostKeyInfo, answer: @escaping (Bool) -> Void, settle: @escaping (Bool) -> Void = { _ in }) {
        self.key = key
        self.answer = answer
        self.settle = settle
    }
}

/// A clash the user is asked about: "index.html" already exists.
struct ConflictPrompt: Identifiable {
    var id = UUID()
    let conflict: TransferConflict
    let host: String
    let answer: (ConflictReply) -> Void
}

/// Questions waiting for the user's answer, shown one at a time in the order they came.
@MainActor
@Observable
final class Prompts {
    private var hostKeys: [HostKeyPrompt] = []
    private var conflicts: [ConflictPrompt] = []
    var hostKey: HostKeyPrompt? { hostKeys.first }
    var conflict: ConflictPrompt? { conflicts.first }
    /// Set while the app waits for an answer to "Quit while transfers are running?".
    var confirmQuit = false

    func askToTrust(_ key: HostKeyInfo) async -> Bool {
        await withCheckedContinuation { continuation in
            hostKeys.append(HostKeyPrompt(key: key) { [weak self] ok in
                // Several connections may ask about the same server; one answer does for all.
                guard let self else { return }
                let same = hostKeys.filter { $0.key == key }
                hostKeys.removeAll { $0.key == key }
                for prompt in same { prompt.settle(ok) }
            } settle: { continuation.resume(returning: $0) })
        }
    }

    /// Shows "already exists"; `answer` is called once the user has chosen.
    func ask(about conflict: TransferConflict, host: String, answer: @escaping (ConflictReply) -> Void) {
        let id = UUID()
        conflicts.append(ConflictPrompt(id: id, conflict: conflict, host: host) { [weak self] reply in
            guard let self, conflicts.contains(where: { $0.id == id }) else { return }
            conflicts.removeAll { $0.id == id }
            answer(reply)
        })
    }

    /// Answers no to everything.
    func withdrawAll() {
        while let prompt = hostKeys.first { prompt.answer(false) }
        while let prompt = conflicts.first { prompt.answer(ConflictReply(action: .skip, applyToAll: false)) }
    }

    /// Takes back the questions of a transfer that has ended.
    func withdraw(transfer id: UInt64) {
        for prompt in conflicts where prompt.conflict.transferId == id {
            prompt.answer(ConflictReply(action: .skip, applyToAll: false))
        }
    }
}
