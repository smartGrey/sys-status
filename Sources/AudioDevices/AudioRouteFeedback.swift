import AppKit

struct AudioRouteChange: Equatable {
    var input: DefaultAudioRoute?
    var output: DefaultAudioRoute?

    func rows(volumeState: (DeviceKey) -> VolumeKeyFeedbackState) -> [FeedbackRow] {
        var rows: [FeedbackRow] = []
        if let output {
            rows.append(.init(direction: .output, device: output.name, fineVolume: volumeState(output.key) == .enabled))
        }
        if let input {
            rows.append(.init(direction: .input, device: input.name))
        }
        return rows
    }
}

@MainActor
final class AudioRouteFeedback {
    private var previous: DefaultAudioRoutes?
    private var latest = DefaultAudioRoutes()
    private var pending: Timer?
    private var active = false
    private var sleeping = false
    private var settleNotBefore: TimeInterval = 0
    private let settled: (AudioRouteChange) -> Void
    init(settled: @escaping (AudioRouteChange) -> Void) {
        self.settled = settled
    }

    func setEnabled(_ value: Bool) {
        guard value != active else { return }
        active = value
        cancelPending()
        previous = nil
        latest = .init()
    }

    func receive(_ routes: DefaultAudioRoutes) {
        guard active else { return }
        latest = routes
        guard !sleeping else { return }
        if let previous {
            let inputChanged = routes.input.map { !$0.matches(previous.input) } ?? false
            let outputChanged = routes.output.map { !$0.matches(previous.output) } ?? false
            if inputChanged || outputChanged || pending != nil { schedule() }
        } else {
            previous = routes
        }
    }

    func suspend() {
        sleeping = true
        cancelPending()
    }

    func resume() {
        guard sleeping else { return }
        sleeping = false
        settleNotBefore = ProcessInfo.processInfo.systemUptime + 0.65
        if active { schedule() }
    }

    private func schedule() {
        cancelPending()
        let delay = max(0.3, settleNotBefore - ProcessInfo.processInfo.systemUptime)
        let timer = Timer(timeInterval: delay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.finish() }
        }
        pending = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func cancelPending() {
        pending?.invalidate()
        pending = nil
    }

    private func finish() {
        pending = nil
        guard let previous else { self.previous = latest; return }
        // Keep the last valid route on each side through transient gaps from the audio service.
        let change = AudioRouteChange(input: latest.input.flatMap { $0.matches(previous.input) ? nil : $0 },
                                      output: latest.output.flatMap { $0.matches(previous.output) ? nil : $0 })
        self.previous = .init(input: latest.input ?? previous.input, output: latest.output ?? previous.output)
        if change.input != nil || change.output != nil { settled(change) }
    }
}
