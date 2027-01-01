import Foundation

/// Face ID can return while UIKit is still reactivating the originating scene.
/// Keep waiting bounded and never substitute another scene's window.
@MainActor
enum PresentationReadiness {
    static func wait<Anchor: AnyObject>(
        timeout: Duration = .seconds(5),
        resolve: () -> Anchor?
    ) async throws -> Anchor? {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        repeat {
            try Task.checkCancellation()
            if let anchor = resolve() { return anchor }
            try await Task.sleep(for: .milliseconds(50))
        } while clock.now < deadline
        return nil
    }
}
