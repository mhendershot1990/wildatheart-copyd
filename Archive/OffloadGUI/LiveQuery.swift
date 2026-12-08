import GRDB
import Observation

/// A small reusable box that turns a GRDB `ValueObservation` into an
/// `@Observable` value SwiftUI views can read directly. `start` re-fetches
/// on every database change (scheduled on the main actor); `stop` cancels.
///
/// Kept generic and dumb (no error surfacing beyond an optional callback) so
/// every live-updating query in the app — the folder tree, a selection's
/// aggregate, etc. — can share one implementation.
@MainActor
@Observable
final class LiveQuery<Value: Sendable> {
    private(set) var value: Value?
    private var cancellable: AnyDatabaseCancellable?

    func start(
        _ observation: ValueObservation<ValueReducers.Fetch<Value>>,
        in dbPool: DatabasePool,
        onError: @escaping (Error) -> Void = { _ in }
    ) {
        cancellable?.cancel()
        cancellable = observation.start(
            in: dbPool,
            onError: onError,
            onChange: { [weak self] newValue in
                self?.value = newValue
            }
        )
    }

    func stop() {
        cancellable?.cancel()
        cancellable = nil
        value = nil
    }
}
