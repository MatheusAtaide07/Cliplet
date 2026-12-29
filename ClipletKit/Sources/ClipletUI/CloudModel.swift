import ClipletCloud
import ClipletKit
import Observation
import SwiftUI

/// The connection to the user's Supabase project, for the screens: its state, and when to sync.
@MainActor
@Observable
public final class CloudModel {
    public private(set) var status = Cloud.Status()
    public private(set) var isSyncing = false
    /// What went wrong in the last sync, or nil if it worked.
    public private(set) var problem: String?
    public private(set) var autoUpload = false

    /// Pause between syncs while the app is open, like on Linux.
    private static let poll = Duration.seconds(30)

    @ObservationIgnored private let cloud: Cloud
    @ObservationIgnored private let store: Store
    @ObservationIgnored private let reload: @MainActor () -> Void
    @ObservationIgnored public private(set) var isActive = true
    @ObservationIgnored private var soon: Task<Void, Never>?
    @ObservationIgnored private var timer: Task<Void, Never>?
    @ObservationIgnored private var running: Task<Void, Error>?

    init(store: Store, reload: @escaping @MainActor () -> Void) {
        self.store = store
        self.reload = reload
        let changes = Coalescer(reload)
        cloud = Cloud(store: store) { Task { @MainActor in changes.fire() } }
    }

    func start() {
        Task {
            await refresh()
            activate()
        }
    }

    private func refresh() async {
        do {
            // In its own task: restarting the timer cancels its caller, and the database then
            // throws CancellationError.
            status = try await Task { try await cloud.status() }.value
            autoUpload = try store.autoUpload()
        } catch {
            problem = error.localizedDescription
        }
        reload()
    }

    // MARK: - When to sync

    /// The app is in front (on the Mac: running): sync now, then regularly.
    public func activate() {
        isActive = true
        guard status.isConnected else { return }
        timer?.cancel()
        timer = Task { [weak self] in
            while !Task.isCancelled {
                try? await self?.syncNow()
                try? await Task.sleep(for: Self.poll)
            }
        }
    }

    /// The app goes to the background. A running sync may finish; no new one starts.
    public func deactivate() {
        isActive = false
        soon?.cancel()
        timer?.cancel()
    }

    public func waitUntilIdle() async { _ = try? await running?.value }

    /// Syncs in a moment: several changes in a row become one sync.
    public func syncSoon() {
        guard status.isConnected, isActive else { return }
        soon?.cancel()
        soon = Task {
            try? await Task.sleep(for: .seconds(1))
            if !Task.isCancelled { try? await syncNow() }
        }
    }

    /// Syncs and waits for it. The work isn't tied to the caller, so leaving a screen or a newer
    /// `syncSoon` doesn't cut it short. `retryFailed`: also entries that failed before.
    public func syncNow(retryFailed: Bool = false) async throws {
        guard status.isConnected else { throw CloudError.notConnected }
        let task = Task { _ = try await cloud.sync(retryFailed: retryFailed) }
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
            if isActive, !(error is CancellationError) { problem = error.localizedDescription }
            await refresh()
            throw error
        }
        await refresh()
    }

    // MARK: - Settings

    /// Checks the project and its key, saves them, and starts syncing.
    public func connect(url: String, key: String) async throws {
        try await cloud.connect(CloudConfig(url: url, key: key))
        problem = nil
        await refresh()
        activate()
    }

    /// For a QR code. It holds the secret key: only show it to who may have that.
    func connectionCode() async throws -> String { try await cloud.connectionCode() }

    public func disconnect() async throws {
        timer?.cancel()
        soon?.cancel()
        try await cloud.disconnect()
        problem = nil
        await refresh()
    }

    public func setAutoUpload(_ on: Bool) {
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
