import AVFoundation
import Foundation

enum MediaPermission {
    @MainActor static func allowed(_ media: AVMediaType) async -> Bool {
        await allowed(AVCaptureDevice.authorizationStatus(for: media)) {
            await AVCaptureDevice.requestAccess(for: media)
        }
    }

    @MainActor static func allowed(_ status: AVAuthorizationStatus, request: () async -> Bool) async -> Bool {
        switch status {
        case .authorized: return true
        case .notDetermined: return await request()
        case .denied, .restricted: return false
        @unknown default: return false
        }
    }
}

enum BackgroundUpdateRegistration {
    static func takeAutomaticAttempt(_ defaults: UserDefaults = .standard) -> Bool {
        let key = "backgroundUpdateRegistrationAttempted"
        guard !defaults.bool(forKey: key) else { return false }
        defaults.set(true, forKey: key)
        return true
    }
}
