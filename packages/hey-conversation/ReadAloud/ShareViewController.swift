import SwiftUI
import UIKit

@MainActor final class ShareViewController: UIViewController {
    private let player = ReadAloudPlayer()
    private var reading: Task<Void, Never>?
    override func viewDidLoad() {
        super.viewDidLoad()
        let hosting = UIHostingController(rootView: ReadAloudView(player: player) { [weak self] in self?.finish() })
        addChild(hosting)
        hosting.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(hosting.view)
        NSLayoutConstraint.activate([
            hosting.view.leadingAnchor.constraint(equalTo: view.leadingAnchor), hosting.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            hosting.view.topAnchor.constraint(equalTo: view.topAnchor), hosting.view.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])
        hosting.didMove(toParent: self)
        reading = Task { [weak self] in
            guard let self else { return }
            do {
                let document = try await ReadAloudContent.resolve(items: extensionContext?.inputItems as? [NSExtensionItem] ?? [])
                try Task.checkCancellation()
                try await player.read(document)
            } catch is CancellationError { }
            catch { if !Task.isCancelled { player.fail(error) } }
        }
    }
    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        reading?.cancel(); player.stop()
    }
    private func finish() {
        reading?.cancel(); player.stop()
        extensionContext?.completeRequest(returningItems: nil)
    }
}
