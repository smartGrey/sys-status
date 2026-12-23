import AppKit
import Carbon
import InputMethodKit

@main @MainActor
final class Palette: NSObject, NSApplicationDelegate {
    private var server: IMKServer?
    private var listener: DispatchSourceRead?
    private weak var controller: NetRatePromptSession?
    private var ticket: (UUID, pid_t, String, String, TimeInterval)?

    static func main() {
        let app = NSApplication.shared
        let instance = Palette()
        app.delegate = instance
        app.setActivationPolicy(.accessory)
        withExtendedLifetime(instance) { app.run() }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard let name = Bundle.main.object(forInfoDictionaryKey: "InputMethodConnectionName") as? String else {
            NSApp.terminate(nil)
            return
        }
        server = IMKServer(name: name, bundleIdentifier: PaletteLink.identifier)
        listener = PaletteLink.listenForHost { [weak self] in self?.receive($0) ?? .refused }
        if listener == nil { NSApp.terminate(nil) }
    }

    func applicationWillTerminate(_ notification: Notification) { listener?.cancel() }

    private func receive(_ message: PaletteLink.Message) -> PaletteLink.Reply {
        guard message.fresh, !IsSecureEventInputEnabled(),
              let app = NSWorkspace.shared.frontmostApplication, app.processIdentifier == message.pid,
              app.bundleIdentifier == message.bundle else { return .refused }
        let now = ProcessInfo.processInfo.systemUptime
        if let text = message.text {
            guard let ticket, ticket.0 == message.session else { return .refused }
            self.ticket = nil
            guard !text.isEmpty, ticket.1 == message.pid, ticket.2 == message.bundle,
                  ticket.4 > now, let controller, NetRatePromptSession.active() === controller,
                  controller.identity(for: message.bundle) == ticket.3, message.fresh,
                  NSWorkspace.shared.frontmostApplication?.processIdentifier == message.pid
            else { return .refused }
            return controller.commit(text, to: ticket.3, bundle: message.bundle) ? .submitted : .unknown
        }
        ticket = nil
        controller = NetRatePromptSession.active()
        guard let identity = controller?.identity(for: message.bundle) else { return .refused }
        ticket = (message.session, message.pid, message.bundle, identity, now + 60)
        return .ready
    }
}
