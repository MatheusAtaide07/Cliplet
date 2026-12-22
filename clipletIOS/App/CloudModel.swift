import ClipletCloud
import ClipletKit
import Observation
import SwiftUI

/// The connection to the user's space, for the screens: its state, and when to sync.
@MainActor
@Observable
final class CloudModel {
    private(set) var status = CloudSpace.Status()
    private(set) var isSyncing = false
    /// What went wrong in the last sync, or nil if it worked.
    private(set) var problem: String?
    /// Another device removed this one: only leaving the space makes sense now.
    private(set) var wasRemoved = false
    private(set) var autoUpload = false

    let space: CloudSpace
    @ObservationIgnored private let store: Store
    @ObservationIgnored private let reload: @MainActor () -> Void
    @ObservationIgnored private var isActive = true
    @ObservationIgnored private var soon: Task<Void, Never>?
    @ObservationIgnored private var listener: Task<Void, Never>?
    @ObservationIgnored private var timer: Task<Void, Never>?
    @ObservationIgnored private var running: Task<Void, Error>?

    init(store: Store, reload: @escaping @MainActor () -> Void) {
        self.store = store
        self.reload = reload
        let changes = Coalescer(reload)
        space = CloudSpace(store: store, device: .current) { Task { @MainActor in changes.fire() } }
    }

    func start() {
        Task {
            do { try await space.start() } catch { problem = error.localizedDescription }
            await refresh()
            activate()
        }
    }

    func refresh() async {
        do {
            status = try await space.status()
            autoUpload = try store.autoUpload()
        } catch {
            problem = error.localizedDescription
        }
        reload()
    }

    // MARK: - When to sync

    /// The app is in front: sync now, then whenever another device changes something. The timer
    /// covers a Realtime connection that can't be made.
    func activate() {
        isActive = true
        guard status.isConnected, !wasRemoved else { return }
        listener?.cancel()
        listener = Task { [weak self, space] in
            guard let changes = try? await space.remoteChanges() else { return }
            for await _ in changes { self?.syncSoon() }
        }
        timer?.cancel()
        timer = Task { [weak self] in
            while !Task.isCancelled {
                try? await self?.syncNow()
                try? await Task.sleep(for: .seconds(300))
            }
        }
    }

    /// The app goes to the background. A running sync may finish; no new one starts.
    func deactivate() {
        isActive = false
        for task in [soon, listener, timer] { task?.cancel() }
    }

    func waitUntilIdle() async { _ = try? await running?.value }

    /// Syncs in a moment: several changes in a row become one sync.
    func syncSoon() {
        guard status.isConnected, !wasRemoved, isActive else { return }
        soon?.cancel()
        soon = Task {
            try? await Task.sleep(for: .seconds(1))
            if !Task.isCancelled { try? await syncNow() }
        }
    }

    /// Syncs and waits for it. The work isn't tied to the caller, so leaving a screen or a newer
    /// `syncSoon` doesn't cut it short.
    func syncNow() async throws {
        guard status.isConnected else { throw CloudError.notConnected }
        let task = Task { try await space.sync() }
        running = task
        isSyncing = true
        defer {
            if running == task {
                isSyncing = false
                running = nil
            }
        }
        do {
            try await task.value
            problem = nil
        } catch {
            // Suspending the database interrupts a sync on purpose.
            if isActive, !(error is CancellationError) {
                problem = error.localizedDescription
                wasRemoved = (error as? CloudError) == .notAuthorized
                if wasRemoved { deactivateListeners() }
            }
            await refresh()
            throw error
        }
        await refresh()
    }

    private func deactivateListeners() {
        listener?.cancel()
        timer?.cancel()
    }

    // MARK: - Joining and leaving

    /// Runs one of the ways to join, then does the first sync.
    func join(_ how: (CloudSpace) async throws -> Void) async throws {
        try await how(space)
        wasRemoved = false
        problem = nil
        await refresh()
        activate()
    }

    /// Returns false when the server couldn't be told that this device left.
    func leave() async throws -> Bool {
        deactivateListeners()
        let told = try await space.disconnect()
        wasRemoved = false
        problem = nil
        await refresh()
        return told
    }

    func confirmRecoveryCodeSaved() async {
        do { try await space.confirmRecoveryCodeSaved() } catch { problem = error.localizedDescription }
        await refresh()
    }

    func setAutoUpload(_ on: Bool) {
        do { try store.setAutoUpload(on) } catch { problem = error.localizedDescription }
        autoUpload = (try? store.autoUpload()) ?? false
    }
}

/// Turns a burst of changes during a sync into a few reloads of the list.
@MainActor
private final class Coalescer {
    private let action: @MainActor () -> Void
    private var waiting = false

    init(_ action: @escaping @MainActor () -> Void) { self.action = action }

    func fire() {
        guard !waiting else { return }
        waiting = true
        Task {
            try? await Task.sleep(for: .milliseconds(250))
            waiting = false
            action()
        }
    }
}
