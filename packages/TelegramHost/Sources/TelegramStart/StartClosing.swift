import Foundation
import LoomSignalBridge
import LoomUI
import PlatformServices

public final class StartClosing {
    private let window: PortableWindow
    private let staysInTray: (Bool) -> Void
    private let hide: () -> Void
    private var observer: PlatformObservation?, intercepts = false

    public init(_ window: PortableWindow, staysInTray: @escaping (Bool) -> Void, hide: @escaping () -> Void = { Platform.current.application.hide() }) {
        (self.window, self.staysInTray, self.hide) = (window, staysInTray, hide)
        observer = UserDefaults.observeSettings(on: .main) { [weak self] in self?.apply() }
    }

    private func apply() {
        let action = PlatformCloseAction.current
        staysInTray(action == .tray)
        // Other screens put their own interceptor on this window: only the one set here is taken off.
        if action != .minimize {
            if intercepts { (window.closeInterceptor, intercepts) = (nil, false) }
        } else if window.closeInterceptor == nil {
            (window.closeInterceptor, intercepts) = ({ [hide] in hide(); return true }, true)
        }
    }
}
