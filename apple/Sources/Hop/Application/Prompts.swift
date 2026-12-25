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

/// A move that would lose who may open a file, unless the user stops it.
struct AccessPrompt: Identifiable {
    var id = UUID()
    let transferID: UInt64
    let file: String
    let message: String
    let answer: (Bool) -> Void
}

/// Questions waiting for the user's answer, shown one at a time in the order they came.
@MainActor
@Observable
final class Prompts {
    private var hostKeys: [HostKeyPrompt] = []
    private var conflicts: [ConflictPrompt] = []
    private var accesses: [AccessPrompt] = []
    var hostKey: HostKeyPrompt? { hostKeys.first }
    var conflict: ConflictPrompt? { conflicts.first }
    var access: AccessPrompt? { accesses.first }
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

    /// Asks whether to go on with a move that loses an access list.
    func ask(aboutAccessTo file: String, message: String, transfer: UInt64, answer: @escaping (Bool) -> Void) {
        let id = UUID()
        accesses.append(AccessPrompt(id: id, transferID: transfer, file: file, message: message) { [weak self] goOn in
            guard let self, accesses.contains(where: { $0.id == id }) else { return }
            accesses.removeAll { $0.id == id }
            answer(goOn)
        })
    }

    /// Answers no to everything.
    func withdrawAll() {
        while let prompt = hostKeys.first { prompt.answer(false) }
        while let prompt = conflicts.first { prompt.answer(ConflictReply(action: .skip, applyToAll: false)) }
        while let prompt = accesses.first { prompt.answer(false) }
    }

    /// Takes back the questions of a transfer that has ended.
    func withdraw(transfer id: UInt64) {
        for prompt in conflicts where prompt.conflict.transferId == id {
            prompt.answer(ConflictReply(action: .skip, applyToAll: false))
        }
        for prompt in accesses where prompt.transferID == id { prompt.answer(false) }
    }
}
