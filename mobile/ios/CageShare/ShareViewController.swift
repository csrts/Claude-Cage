// Principal class of the CageShare extension: hosts ShareRootView and hands the share to the app.
import SwiftUI
import UIKit

final class ShareViewController: UIViewController {
    private let composer = ShareComposer()
    private var finished = false

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = UIColor(ShareInk.paper)
        composer.snapshot = ShareStore.readSnapshot()
        composer.chooseDefaults()
        let root = ShareRootView(composer: composer,
                                 cancel: {[weak self] in self?.cancel()},
                                 send: {[weak self] in self?.send()},
                                 openApp: {[weak self] in self?.openApp()})
        let host = UIHostingController(rootView: root)
        addChild(host)
        host.view.translatesAutoresizingMaskIntoConstraints = false
        host.view.backgroundColor = .clear
        view.addSubview(host.view)
        NSLayoutConstraint.activate([
            host.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            host.view.topAnchor.constraint(equalTo: view.topAnchor),
            host.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        host.didMove(toParent: self)
        let inputs = extensionContext?.inputItems.compactMap {$0 as? NSExtensionItem} ?? []
        Task {await composer.load(inputs)}
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        // Ask once the sheet is on screen; earlier, LocalAuthentication fails as not interactive.
        composer.unlock()
    }

    private func cancel() {
        guard !finished else {return}
        finished = true
        composer.discard()
        extensionContext?.cancelRequest(withError: NSError(domain: NSCocoaErrorDomain, code: NSUserCancelledError))
    }

    private func send() {
        guard !finished else {return}
        let id: String
        do {id = try composer.commit()} catch {
            composer.failure = String(localized: "没能保存要发送的内容，请重试。")
            return
        }
        finished = true
        // If the app can't be opened now it picks the share up the next time it comes to the foreground.
        open(URL(string: "cagemobile://share/" + id)!) {[weak self] _ in
            self?.extensionContext?.completeRequest(returningItems: nil)
        }
    }

    private func openApp() {
        guard !finished else {return}
        finished = true
        composer.discard()
        open(URL(string: "cagemobile://")!) {[weak self] _ in
            self?.extensionContext?.completeRequest(returningItems: nil)
        }
    }

    /// Extensions can't use UIApplication.shared; the hosting UIApplication is still on the responder chain.
    private func open(_ url: URL, completion: @escaping (Bool) -> Void) {
        var responder: UIResponder? = self
        while let current = responder {
            if let application = current as? UIApplication {
                application.open(url, options: [:]) {ok in DispatchQueue.main.async {completion(ok)}}
                return
            }
            responder = current.next
        }
        completion(false)
    }
}
