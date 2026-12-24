import Foundation
import Observation

/// The passcode lock: whether Hop is locked, and every way in and out of that.
/// The numbers (length, tries, wait) are the engine's `PasscodeRules`.
@MainActor
@Observable
final class AppLock {
    private(set) var isOn: Bool
    private(set) var isLocked: Bool
    /// Too many wrong tries: no passcode is taken for now. Touch ID still works.
    private(set) var isStopped = false
    /// A passcode is being checked.
    private(set) var checking = false
    /// Touch ID is waiting for a finger.
    private(set) var asking = false
    /// Shown under the passcode field while locked.
    private(set) var message: String?
    private(set) var autoLock: AutoLock
    private(set) var usesTouchID: Bool
    private(set) var hasTouchID: Bool

    /// Told each time Hop locks or unlocks.
    @ObservationIgnored var changed: (Bool) -> Void = { _ in }
    @ObservationIgnored private let store: PasscodeStore
    @ObservationIgnored private let fingerprint: Fingerprint
    @ObservationIgnored private let presence: Presence
    @ObservationIgnored private let preferences: Preferences
    @ObservationIgnored private var timer: Task<Void, Never>?
    @ObservationIgnored private var stopTimer: Task<Void, Never>?
    /// When the Mac was last used, as of when it went to sleep.
    @ObservationIgnored private var usedBeforeSleep: ContinuousClock.Instant?
    @ObservationIgnored private var lastAsked: ContinuousClock.Instant?
    /// When Hop was last opened with the passcode or a finger.
    @ObservationIgnored var opened = ContinuousClock.now

    var rules: PasscodeRules { store.rules }

    init(store: PasscodeStore, fingerprint: Fingerprint, presence: Presence, preferences: Preferences) {
        self.store = store
        self.fingerprint = fingerprint
        self.presence = presence
        self.preferences = preferences
        autoLock = preferences.autoLock
        usesTouchID = preferences.unlocksWithTouchID
        hasTouchID = false
        let isSet = Result { try store.isSet() }
        // Not knowing whether there is a passcode is no reason to open.
        let on = (try? isSet.get()) ?? true
        isOn = on
        isLocked = on
        if case .failure(let error) = isSet { message = describe(error) }
        if on {
            hasTouchID = fingerprint.isAvailable()
            if let wait = try? store.wait(), wait > 0 { stop(for: wait) }
        }
        presence.watch { [weak self] in self?.sleeps() } wakes: { [weak self] in self?.wakes() }
    }

    // MARK: Queries

    /// Whether the locked window offers Touch ID.
    var offersTouchID: Bool { usesTouchID && hasTouchID }

    /// What is wrong with a new passcode, before anything is checked against the old one.
    func problem(with new: String, confirm: String) -> PasscodeProblem? {
        if new.count < Int(rules.minLength) { return PasscodeProblem(field: .new, text: rules.tooShort) }
        if new != confirm { return PasscodeProblem(field: .confirm, text: "The passcodes don’t match.") }
        return nil
    }

    // MARK: Commands: locking

    func lock() {
        guard isOn, !isLocked else { return }
        timer?.cancel()
        message = isStopped ? rules.tooMany : nil
        hasTouchID = fingerprint.isAvailable()
        isLocked = true
        lastAsked = .now // locking isn't coming to the front
        changed(true)
    }

    func unlock(with code: String) async {
        guard isLocked, !checking, !isStopped else { return }
        guard !code.isEmpty else { message = "Enter your passcode."; return }
        if let wrong = await check(code) { if isLocked { message = wrong } } else { open() }
    }

    func unlockWithTouchID() async {
        guard isLocked, offersTouchID, !asking else { return }
        asking = true
        let right = await fingerprint.ask()
        asking = false
        lastAsked = .now
        if right { open() }
    }

    /// Asks for Touch ID when Hop comes to the front. Its own window leaving the screen
    /// also brings Hop to the front, and that mustn't ask again.
    func cameToFront() async {
        if let lastAsked, lastAsked.duration(to: .now) < .seconds(1) { return }
        await unlockWithTouchID()
    }

    /// Clears the message once the person types again.
    func typed() {
        if !isStopped { message = nil }
    }

    private func open() {
        guard isLocked else { return }
        fingerprint.cancel()
        message = nil
        isLocked = false
        opened = .now
        changed(false)
        watchForIdle()
    }

    // MARK: Commands: settings

    /// Each returns what is wrong, or nil when it is done.
    func turnOn(_ new: String, confirm: String) async -> PasscodeProblem? {
        guard !isOn else { return nil }
        if let problem = problem(with: new, confirm: confirm) { return problem }
        return await save(new)
    }

    func change(from current: String, to new: String, confirm: String) async -> PasscodeProblem? {
        if let wrong = await check(current) { return PasscodeProblem(field: .current, text: wrong) }
        if let problem = problem(with: new, confirm: confirm) { return problem }
        return await save(new)
    }

    func turnOff(_ current: String) async -> PasscodeProblem? {
        if let wrong = await check(current) { return PasscodeProblem(field: .current, text: wrong) }
        do { try store.remove() } catch { return PasscodeProblem(field: .current, text: describe(error)) }
        passcodeRemoved()
        return nil
    }

    func setAutoLock(_ after: AutoLock) {
        autoLock = after
        preferences.setAutoLock(after)
        watchForIdle()
    }

    func setUsesTouchID(_ on: Bool) {
        usesTouchID = on
        preferences.setUnlocksWithTouchID(on)
    }

    /// Looks again: a lid may have been opened or closed.
    func refreshTouchID() { hasTouchID = fingerprint.isAvailable() }

    /// The passcode is gone, so Hop opens and forgets how it used to lock.
    func passcodeRemoved() {
        stopTimer?.cancel()
        timer?.cancel()
        isStopped = false
        isOn = false
        setUsesTouchID(false)
        setAutoLock(.standard)
        open()
    }

    // MARK: Checking

    /// Tries a passcode; nil when it is right. Wrong ones count, wherever they are typed.
    private func check(_ code: String) async -> String? {
        guard !checking else { return "" }
        if isStopped { return rules.tooMany }
        checking = true
        defer { checking = false }
        let store = store
        do {
            switch try await Task.detached(operation: { try store.attempt(code) }).value {
            case .right: return nil
            case .wrong: return "Wrong passcode. Try again."
            case .wait(let seconds):
                stop(for: seconds)
                return rules.tooMany
            }
        } catch {
            return describe(error)
        }
    }

    private func save(_ code: String) async -> PasscodeProblem? {
        guard !checking else { return nil }
        checking = true
        defer { checking = false }
        let store = store
        do {
            try await Task.detached { try store.save(code) }.value
        } catch {
            return PasscodeProblem(field: .new, text: describe(error))
        }
        isOn = true
        opened = .now
        refreshTouchID()
        watchForIdle()
        return nil
    }

    private func stop(for seconds: UInt64) {
        isStopped = true
        message = rules.tooMany
        stopTimer?.cancel()
        stopTimer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard let self, !Task.isCancelled else { return }
            isStopped = false
            message = nil
        }
    }

    // MARK: Auto-Lock

    /// Sleeps until the Mac could have gone unused for long enough, then looks. No polling.
    private func watchForIdle() {
        timer?.cancel()
        guard isOn, !isLocked, autoLock != .off else { return }
        let left = TimeInterval(autoLock.rawValue) - idle()
        guard left > 0 else { lock(); return }
        timer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(left), tolerance: .zero)
            guard !Task.isCancelled else { return }
            self?.watchForIdle()
        }
    }

    /// A finger on the sensor may not count as using the Mac, but unlocking Hop does.
    private func idle() -> TimeInterval {
        min(presence.idle(), opened.duration(to: .now) / .seconds(1))
    }

    private func sleeps() { usedBeforeSleep = .now - .seconds(idle()) }

    /// Waking the Mac takes a key or the lid, which counts as using it. Time asleep still counts.
    private func wakes() {
        guard let used = usedBeforeSleep else { return }
        usedBeforeSleep = nil
        guard autoLock != .off else { return }
        if used.duration(to: .now) >= .seconds(autoLock.rawValue) { lock() } else { watchForIdle() }
    }
}
