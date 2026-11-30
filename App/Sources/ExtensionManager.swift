import Foundation
import SystemExtensions
import os.log

private let log = Logger(subsystem: "camfx.app", category: "extension")

/// Installs / updates / removes the camera system extension embedded in the app bundle.
final class ExtensionManager: NSObject, ObservableObject, OSSystemExtensionRequestDelegate {
    enum Status: Equatable {
        case unknown, activating, needsApproval, active, rebootRequired, removed
        case failed(String)
    }

    @Published private(set) var status: Status = .unknown

    /// Called after an installed extension was replaced by a newer build.
    var onReplaced: (() -> Void)?
    private var replacing = false

    private var extensionID: String { (Bundle.main.bundleIdentifier ?? "camfx") + ".extension" }

    func activate() {
        status = .activating
        let request = OSSystemExtensionRequest.activationRequest(forExtensionWithIdentifier: extensionID, queue: .main)
        request.delegate = self
        OSSystemExtensionManager.shared.submitRequest(request)
    }

    func deactivate() {
        pendingDeactivation = true
        let request = OSSystemExtensionRequest.deactivationRequest(forExtensionWithIdentifier: extensionID, queue: .main)
        request.delegate = self
        OSSystemExtensionManager.shared.submitRequest(request)
    }

    // MARK: OSSystemExtensionRequestDelegate

    func request(_ request: OSSystemExtensionRequest,
                 actionForReplacingExtension existing: OSSystemExtensionProperties,
                 withExtension ext: OSSystemExtensionProperties) -> OSSystemExtensionRequest.ReplacementAction {
        // Only replace when the build changed, so relaunching the app doesn't
        // restart the camera under apps that are using it.
        let same = existing.bundleVersion == ext.bundleVersion && existing.bundleShortVersion == ext.bundleShortVersion
        log.info("replace extension? existing=\(existing.bundleVersion) new=\(ext.bundleVersion) -> \(same ? "keep" : "replace")")
        replacing = !same
        return same ? .cancel : .replace
    }

    func requestNeedsUserApproval(_ request: OSSystemExtensionRequest) {
        log.info("extension needs user approval")
        status = .needsApproval
    }

    func request(_ request: OSSystemExtensionRequest, didFinishWithResult result: OSSystemExtensionRequest.Result) {
        let isDeactivation = pendingDeactivation
        pendingDeactivation = false
        switch result {
        case .completed: status = isDeactivation ? .removed : .active
        case .willCompleteAfterReboot: status = .rebootRequired
        @unknown default: status = .active
        }
        log.notice("extension request finished: \(String(describing: self.status), privacy: .public)")
        if replacing, result == .completed {
            replacing = false
            onReplaced?()
        }
    }

    func request(_ request: OSSystemExtensionRequest, didFailWithError error: Error) {
        let nsError = error as NSError
        if nsError.domain == OSSystemExtensionErrorDomain, nsError.code == OSSystemExtensionError.requestCanceled.rawValue {
            // We cancelled the replacement because the installed version is current.
            status = .active
            return
        }
        pendingDeactivation = false
        log.error("extension request failed: \(error.localizedDescription)")
        status = .failed(error.localizedDescription)
    }

    private var pendingDeactivation = false
}
