import CloudKit
import SwiftUI
import UIKit

// MARK: - Sharing (UICloudSharingController)

@MainActor
enum SharingPresenter {
    private static var delegate: SharingDelegate?

    static func present(share: CKShare, container: CKContainer, title: String) {
        let controller = UICloudSharingController(share: share, container: container)
        controller.availablePermissions = [.allowReadWrite, .allowPrivate]
        let d = SharingDelegate(title: title)
        delegate = d
        controller.delegate = d
        guard let top = topViewController() else { return }
        if let pop = controller.popoverPresentationController {
            pop.sourceView = top.view
            pop.sourceRect = CGRect(x: top.view.bounds.maxX - 60, y: 60, width: 1, height: 1)
        }
        top.present(controller, animated: true)
    }

    /// Apple's share sheet for an already-created share: Messages sends an
    /// invitation to the people you pick; Mail and Copy Link work too.
    static func invite(share: CKShare, title: String) {
        let provider = NSItemProvider()
        provider.registerCKShare(share, container: Persistence.shared.ckContainer, allowedSharingOptions: .standard)
        let config = UIActivityItemsConfiguration(itemProviders: [provider])
        config.metadataProvider = { key in key == .title ? title : nil }
        let controller = UIActivityViewController(activityItemsConfiguration: config)
        guard let top = topViewController() else { return }
        if let pop = controller.popoverPresentationController {
            pop.sourceView = top.view
            pop.sourceRect = CGRect(x: top.view.bounds.maxX - 60, y: 60, width: 1, height: 1)
        }
        top.present(controller, animated: true)
    }

    private static func topViewController() -> UIViewController? {
        let scene = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive } ??
            UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        var vc = scene?.windows.first { $0.isKeyWindow }?.rootViewController ?? scene?.windows.first?.rootViewController
        while let presented = vc?.presentedViewController { vc = presented }
        return vc
    }
}

final class SharingDelegate: NSObject, UICloudSharingControllerDelegate {
    let title: String
    init(title: String) { self.title = title }

    func itemTitle(for csc: UICloudSharingController) -> String? { title }

    func cloudSharingController(_ csc: UICloudSharingController, failedToSaveShareWithError error: Error) {}

    func cloudSharingControllerDidSaveShare(_ csc: UICloudSharingController) {
        if let share = csc.share { Persistence.shared.persistUpdatedShare(share) }
    }

    func cloudSharingControllerDidStopSharing(_ csc: UICloudSharingController) {
        // The household stays in your iCloud; only the share is removed.
    }
}

extension SharingPresenter {
    static func topController() -> UIViewController? {
        let scene = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive } ??
            UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        var vc = scene?.windows.first { $0.isKeyWindow }?.rootViewController ?? scene?.windows.first?.rootViewController
        while let presented = vc?.presentedViewController { vc = presented }
        return vc
    }
}
