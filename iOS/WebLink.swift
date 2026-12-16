// WebLink.swift — open a link that came from a machine (terminal, chat, file, app list) in Safari or Mail, and nothing else: no other scheme, so no such link can start an install or drive another app.
import UIKit

extension UIApplication {
    func openWebLink(_ url: URL) {
        guard let scheme = url.scheme?.lowercased(), ["http", "https", "mailto"].contains(scheme) else { return }
        open(url)
    }
}
