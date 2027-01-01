import Foundation
import os
import PickrCore
import PickrPersistence

/// The result of committing a review or a whole-moment action.
public nonisolated enum CommitResult: Equatable, Sendable {
    case committed(deleted: Int, freed: ByteEstimate)
    case keptAside
    case cancelled
    case failed(LibraryError)
}

/// The exact photos covered by a Delete All gesture, including any extra confirmation.
public struct WholeDeleteRequest: Hashable, Sendable {
    public let moment: Moment
    fileprivate let targets: [PhotoID]
    fileprivate let protectFavorites: Bool
    public var count: Int { targets.count }
    public var keepsFavorites: Bool { count < moment.count }
}

/// The ONLY mutation path for deletes, Kept and stats.
///
/// The safety rails of §2.5 live here (the rest are in the PhotoKit `Deleter`):
/// - Protected photos (favorites, rated) are never part of Delete Moment while "Protect
///   favorites" is on; they survive as `reviewed` Kept items. A photo that became a
///   favorite since indexing is caught by re-reading the records just before the delete.
/// - One PhotoKit request per commit. A cancel is silent and changes nothing.
/// - Failures leave stats and Kept untouched. Only a verified selection can be retried.
/// - Stats count only what PhotoKit confirmed (`DeletionReceipt.deleted`).
/// - After a delete the keepers go to Kept as `reviewed`, so they never come back as
///   leftovers, and the moment leaves the list at once.
/// - Kept pruning runs only with full access and only for photos confirmed gone.
public final class Curator {
    /// Whole-moment deletes of this many photos or more ask for confirmation first.
    public nonisolated static let bulkConfirmationThreshold = 20

    private let client: any PhotoLibraryClient
    private let library: LibraryModel
    private let kept: KeptModel
    private let settings: SettingsModel
    private let toasts: ToastCenter
    private let now: @Sendable () -> Date

    private static let log = Logger(subsystem: "com.juha.Culler", category: "Curator")

    init(
        client: any PhotoLibraryClient,
        library: LibraryModel,
        kept: KeptModel,
        settings: SettingsModel,
        toasts: ToastCenter,
        now: @escaping @Sendable () -> Date
    ) {
        self.client = client
        self.library = library
        self.kept = kept
        self.settings = settings
        self.toasts = toasts
        self.now = now
    }

    // MARK: - Whole-moment rules

    /// The photos Delete Moment would delete; protection-aware.
    public func deletableIDs(wholeMoment m: Moment) -> [PhotoID] {
        guard settings.protectFavorites else { return m.photoIDs }
        return m.photos.filter { !$0.isProtected }.map(\.id)
    }

    public func wholeDeleteRequest(for m: Moment) -> WholeDeleteRequest {
        WholeDeleteRequest(moment: m, targets: deletableIDs(wholeMoment: m), protectFavorites: settings.protectFavorites)
    }

    /// `false` when every photo is protected: Delete Moment is disabled, with the footnote
    /// "All photos in this moment are favorites."
    public func canDeleteWhole(_ m: Moment) -> Bool {
        !deletableIDs(wholeMoment: m).isEmpty
    }

    /// `true` when Delete Moment must show the bulk `confirmationDialog` before the PhotoKit
    /// dialog: `bulkConfirmationThreshold` or more deletable photos.
    public func needsBulkConfirmation(wholeMoment m: Moment) -> Bool {
        deletableIDs(wholeMoment: m).count >= Self.bulkConfirmationThreshold
    }

    // MARK: - Commits

    /// Partial delete or keep all.
    ///
    /// - Undecided (nothing kept): does nothing and returns `.cancelled`.
    /// - All kept: keeps the moment aside, like `keepAside(_:)`.
    /// - Otherwise deletes the unkept photos in one PhotoKit request. Protected photos the
    ///   user un-kept are deleted: that is an explicit choice.
    public func commit(_ m: Moment, selection: Selection) async -> CommitResult {
        await commit(m, selection: selection, retry: nil)
    }

    /// Deletes every deletable photo (`deletableIDs(wholeMoment:)`) in one PhotoKit request.
    /// Ask for confirmation first when `needsBulkConfirmation(wholeMoment:)` is `true`.
    public func deleteWhole(_ m: Moment) async -> CommitResult {
        await deleteWhole(confirming: wholeDeleteRequest(for: m))
    }

    public func deleteWhole(confirming request: WholeDeleteRequest) async -> CommitResult {
        await deleteWhole(confirming: request, retry: nil)
    }

    /// Try Again can only narrow the last request sent to PhotoKit.
    typealias Retry = @MainActor (_ attempted: Set<PhotoID>) async -> Void

    func commit(
        _ m: Moment,
        selection: Selection,
        previous: Set<PhotoID>? = nil,
        retry: Retry?
    ) async -> CommitResult {
        switch selection.outcome(in: m) {
        case .undecided:
            return .cancelled
        case .keepAll:
            keepAside(m)
            return .keptAside
        case let .partial(_, delete):
            let protect = settings.protectFavorites
            let retry: Retry = retry ?? { [weak self] attempted in
                guard let self, self.settings.protectFavorites == protect else { return }
                _ = await self.commit(m, selection: selection, previous: attempted, retry: nil)
            }
            return await checkedDelete(delete, in: m, protect: protect, previous: previous, retry: retry)
        }
    }

    func deleteWhole(
        confirming request: WholeDeleteRequest,
        previous: Set<PhotoID>? = nil,
        retry: Retry?
    ) async -> CommitResult {
        let retry: Retry = retry ?? { [weak self] attempted in
            _ = await self?.deleteWhole(confirming: request, previous: attempted, retry: nil)
        }
        return await checkedDelete(
            request.targets, in: request.moment, protect: request.protectFavorites, previous: previous, retry: retry
        )
    }

    private func checkedDelete(
        _ proposed: [PhotoID],
        in m: Moment,
        protect: Bool,
        previous: Set<PhotoID>?,
        retry: @escaping Retry
    ) async -> CommitResult {
        guard settings.protectFavorites == protect, library.moment(m.id) == m else {
            toasts.show(ToastMessages.momentChanged)
            return .cancelled
        }
        var targets = previous.map { proposed.filter($0.contains) } ?? proposed
        guard !targets.isEmpty else { return .cancelled }
        var missing = Set<PhotoID>()
        let protection: DeletionProtection = protect
            ? .protect(except: m.protectedIDs.intersection(targets))
            : .off
        if protect {
            // Recheck even the photos spared on earlier attempts so a missing photo
            // never becomes a keeper. Only the last attempted IDs can still be deleted.
            let current = await client.currentRecords(proposed)
            let access = current.isEmpty ? await client.access() : nil
            guard settings.protectFavorites == protect, library.moment(m.id) == m else {
                toasts.show(ToastMessages.momentChanged)
                return .cancelled
            }
            if access == .denied || access == .notDetermined {
                // No target was verified. Restoring access requires a fresh review.
                toasts.show(ToastMessages.deleteFailed(.notAuthorized))
                await library.refresh()
                return .failed(.notAuthorized)
            }
            missing = Set(proposed).subtracting(current.map(\.id))
            let verified = Set(current.filter(protection.allows).map(\.id))
            targets.removeAll { !verified.contains($0) }
            if targets.isEmpty, !current.isEmpty {
                return await selectionChanged()
            }
        }
        let attempted = Set(targets)
        let survivors = m.photoIDs.filter { !attempted.contains($0) && !missing.contains($0) }
        return await performDelete(targets, protection: protection, missing: missing, survivors: survivors, of: m) {
            await retry(attempted)
        }
    }

    private func selectionChanged() async -> CommitResult {
        toasts.show(ToastMessages.momentChanged)
        await library.refresh()
        return .cancelled
    }

    /// Sends the whole moment to Kept. Undo brings it back.
    public func keepAside(_ m: Moment) {
        let added = kept.insert(m.photoIDs, kind: .keptAside, since: now())
        library.dismissMoment(m.id)
        guard !added.isEmpty else { return }
        let addedIDs = added.map(\.id)
        toasts.show(ToastMessages.keptAside) { [weak self] in
            self?.kept.remove(addedIDs)
        }
    }

    /// Takes photos out of Kept so they can appear in moments again. Undo puts them back.
    public func restore(_ ids: [PhotoID]) {
        let removed = kept.remove(ids)
        guard !removed.isEmpty else { return }
        toasts.show(ToastMessages.shownAgain) { [weak self] in
            self?.kept.reinsert(removed)
        }
    }

    /// Restores every live Kept photo, the ones Restore All counted. Kept items whose photo
    /// isn't in the index (hidden, deleted, outside a limited selection) stay. No undo; the
    /// view confirms first.
    public func restoreAll() {
        let live = kept.liveIDs(in: library.index)
        let removed = kept.remove(live)
        guard !removed.isEmpty else { return }
        toasts.show(ToastMessages.allShownAgain)
    }

    // MARK: - Deletion

    private func performDelete(
        _ targets: [PhotoID],
        protection: DeletionProtection,
        missing: Set<PhotoID>,
        survivors: [PhotoID],
        of m: Moment,
        retry: @escaping ToastCenter.Action
    ) async -> CommitResult {
        let receipt: DeletionReceipt
        do {
            receipt = targets.isEmpty
                ? DeletionReceipt(deleted: [], missing: [])
                : try await client.delete(targets, protection: protection)
        } catch .selectionChanged {
            return await selectionChanged()
        } catch .cancelled {
            return .cancelled
        } catch .nothingToDelete {
            receipt = DeletionReceipt(deleted: [], missing: targets)
        } catch {
            Self.log.error("Delete failed: \(String(describing: error), privacy: .public)")
            toasts.showError(ToastMessages.deleteFailed(error), retry: retry)
            if error == .notAuthorized {
                await library.refresh()
            }
            return .failed(error)
        }

        guard !receipt.deleted.isEmpty else {
            settleMoment(m, survivors: survivors, gone: receipt.missing + missing)
            toasts.show(ToastMessages.nothingToDelete)
            return .failed(.nothingToDelete)
        }
        let freed = Savings.total(of: receipt.deleted, sizes: library.sizes)
        settings.recordDeletion(deleted: receipt.deleted.count, bytes: freed.bytes, momentCleared: true)
        settleMoment(m, survivors: survivors, gone: receipt.deleted + receipt.missing + missing)
        toasts.show(ToastMessages.deleted(count: receipt.deleted.count, freed: freed))
        return .committed(deleted: receipt.deleted.count, freed: freed)
    }

    /// The moment is done: survivors go to Kept as `reviewed`, gone photos leave the index,
    /// and the card leaves the list now rather than at the next library change.
    private func settleMoment(_ m: Moment, survivors: [PhotoID], gone: [PhotoID]) {
        if !survivors.isEmpty {
            kept.insert(survivors, kind: .reviewed, since: now())
        }
        library.removeDeleted(gone)
        library.dismissMoment(m.id)
    }
}

// MARK: - Kept pruning

extension Curator: KeptMaintenance {
    /// Kept IDs missing from a complete index are checked with `existingIDs(among:)`, which
    /// includes hidden photos, so a hidden photo is never pruned. Full access only: in a
    /// limited library "missing" just means "not selected".
    func pruneMissing() async {
        guard library.access == .full else { return }
        let candidates = missingFromIndex(kept.ids)
        guard !candidates.isEmpty else { return }
        let existing = await client.existingIDs(among: candidates.sorted())
        // Access, the index or Kept may have changed while PhotoKit answered.
        guard library.access == .full else { return }
        let gone = missingFromIndex(candidates.intersection(kept.ids)).subtracting(existing)
        kept.moveToOrphans(gone)
    }

    /// The IDs in `ids` that aren't in the library index. One pass over the index with no
    /// large allocation; Kept is usually far smaller than the library.
    private func missingFromIndex(_ ids: Set<PhotoID>) -> Set<PhotoID> {
        var missing = ids
        for record in library.index {
            guard !missing.isEmpty else { break }
            missing.remove(record.id)
        }
        return missing
    }

    /// The library's persistent history reported these photos deleted.
    func pruneConfirmedDeleted(_ ids: Set<PhotoID>) {
        guard library.access == .full else { return }
        kept.moveToOrphans(ids.intersection(kept.ids))
    }
}
