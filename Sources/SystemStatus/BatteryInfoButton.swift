import SwiftUI

struct BatteryInfoButton: View {
    @ObservedObject var model: SystemStatusController
    @State private var overButton = false
    @State private var overBubble = false
    @State private var heldOpen = false
    @State private var pending: Task<Void, Never>?

    var body: some View {
        Button {
            pending?.cancel()
            if heldOpen { model.details = false }
            else { heldOpen = true; model.details = true }
        } label: {
            Image(systemName: "info.circle").font(.system(size: 11)).foregroundStyle(.secondary)
                .frame(width: 18, height: 20).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("电池详情")
        .background(PanelControlRegion())
        .onHover { overButton = $0; schedule() }
        .popover(isPresented: $model.details, arrowEdge: .bottom) {
            BatteryDetailsView(battery: model.reading.battery)
                .contentShape(Rectangle())
                .onHover { overBubble = $0; schedule() }
        }
        .onChange(of: model.details) { _, open in
            if !open { pending?.cancel(); heldOpen = false; overBubble = false }
        }
        .onDisappear { pending?.cancel(); model.details = false }
    }

    private func schedule() {
        pending?.cancel()
        guard !heldOpen, !overBubble else { return }
        let show = overButton
        guard show != model.details else { return }
        pending = Task { @MainActor in
            do { try await Task.sleep(for: .milliseconds(show ? 300 : 220)) } catch { return }
            model.details = show
        }
    }
}
