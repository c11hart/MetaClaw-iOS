import Foundation

nonisolated enum AppEdition {
    #if METACLAW_PHONE
    static let includesGlasses = false
    #else
    static let includesGlasses = true
    #endif
}

#if METACLAW_PHONE
// The phone target has no camera, display, SDK or accessory permissions.
// These unavailable capabilities keep the shared conversation engine independent
// of hardware. Neither capture nor display can start in this target.
@Observable
final class GlassesConnectionManager {
    let isStreaming = false
    func requestFreshPhoto(timeout: Duration) async -> Data? { nil }
    func resolveDisplaySupport() {}
}

@Observable
final class GlassesDisplayService {
    init(glasses: GlassesConnectionManager, settings: AppSettings? = nil) {}
    let isAvailable = false
    func enqueueAnswer(_ answer: String, title: String?) {}
}
#endif
