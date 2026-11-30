import UIKit
import UniformTypeIdentifiers

/// Opens the Files folder picker straight from UIKit. SwiftUI shows only one `.fileImporter` per screen, and Settings
/// already has two (background picture, app icon), so a third one there never opened.
@MainActor
enum FolderPicker {
    private static var activeDelegate: Delegate?

    /// Shows the folder picker over whatever is on screen and calls `completion` with the chosen folder (nil if
    /// cancelled).
    static func present(completion: @escaping (URL?) -> Void) {
        // Wait a moment so an alert or menu that was just tapped has finished closing.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            show(completion: completion)
        }
    }

    private static func show(completion: @escaping (URL?) -> Void) {
        guard let presenter = topViewController() else {
            completion(nil)
            return
        }
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.folder], asCopy: false)
        picker.allowsMultipleSelection = false
        picker.directoryURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
        let delegate = Delegate { url in
            activeDelegate = nil
            completion(url)
        }
        activeDelegate = delegate
        picker.delegate = delegate
        presenter.present(picker, animated: true)
    }

    private static func topViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let window = scenes.flatMap(\.windows).first { $0.isKeyWindow } ?? scenes.first?.windows.first
        var top = window?.rootViewController
        while let presented = top?.presentedViewController, !presented.isBeingDismissed {
            top = presented
        }
        return top
    }

    private final class Delegate: NSObject, UIDocumentPickerDelegate {
        let finish: (URL?) -> Void
        init(finish: @escaping (URL?) -> Void) { self.finish = finish }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            finish(urls.first)
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            finish(nil)
        }
    }
}
