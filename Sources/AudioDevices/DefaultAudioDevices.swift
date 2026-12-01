import CoreAudio
import Foundation

struct AudioDeviceNames: Equatable {
    var input: String?
    var output: String?
}

struct DefaultAudioRoute: Equatable {
    let id: AudioDeviceID
    let key: DeviceKey
    let name: String

    func matches(_ other: Self?) -> Bool {
        guard let other else { return false }
        if key.uid.isEmpty || other.key.uid.isEmpty { return id == other.id && key.source == other.key.source }
        return key == other.key
    }
}

struct DefaultAudioRoutes: Equatable {
    var input: DefaultAudioRoute?
    var output: DefaultAudioRoute?
    var names: AudioDeviceNames { .init(input: input?.name, output: output?.name) }
}

/// Reads the system defaults without opening either device or starting an audio stream.
@MainActor
final class DefaultAudioDevices {
    private struct Observation {
        let object: AudioObjectID
        var address: AudioObjectPropertyAddress
        let block: AudioObjectPropertyListenerBlock
    }
    private let system = AudioObjectID(kAudioObjectSystemObject)
    private var observations: [Observation] = []
    private var watchedDevices: Set<AudioObjectID> = []
    private var listeners: [UUID: (DefaultAudioRoutes) -> Void] = [:]
    private var routes: DefaultAudioRoutes?

    func observe(_ changed: @escaping (DefaultAudioRoutes) -> Void) -> UUID {
        let token = UUID()
        listeners[token] = changed
        if let routes { changed(routes) }
        else { subscribe() }
        return token
    }

    func remove(_ token: UUID) {
        listeners.removeValue(forKey: token)
        if listeners.isEmpty {
            removeObservers(includeSystem: true)
            routes = nil
        }
    }

    isolated deinit { removeObservers(includeSystem: true) }

    private func subscribe() {
        for property in [kAudioHardwarePropertyDefaultInputDevice, kAudioHardwarePropertyDefaultOutputDevice,
                         kAudioHardwarePropertyDevices, kAudioHardwarePropertyServiceRestarted] {
            observe(system, property)
        }
        refresh()
    }

    private func observe(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                         scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope,
                                                 mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectHasProperty(object, &address) else { return }
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            MainActor.assumeIsolated {
                guard let self, !self.listeners.isEmpty else { return }
                if selector == kAudioHardwarePropertyServiceRestarted {
                    self.removeObservers(includeSystem: true)
                    self.subscribe()
                } else { self.refresh() }
            }
        }
        if AudioObjectAddPropertyListenerBlock(object, &address, .main, block) == noErr {
            observations.append(Observation(object: object, address: address, block: block))
        }
    }

    private func removeObservers(includeSystem: Bool) {
        for var item in observations where includeSystem || item.object != system {
            AudioObjectRemovePropertyListenerBlock(item.object, &item.address, .main, item.block)
        }
        observations.removeAll { includeSystem || $0.object != system }
        watchedDevices.removeAll()
    }

    func refresh() {
        guard !listeners.isEmpty else { return }
        let input = AudioDeviceProperties.value(system, kAudioHardwarePropertyDefaultInputDevice, default: AudioDeviceID(0))
        let output = AudioDeviceProperties.value(system, kAudioHardwarePropertyDefaultOutputDevice, default: AudioDeviceID(0))
        let devices = Set([input, output].filter { $0 != 0 })
        if devices != watchedDevices {
            removeObservers(includeSystem: false)
            watchedDevices = devices
            for id in devices {
                observe(id, kAudioObjectPropertyName)
                for scope in [kAudioObjectPropertyScopeInput, kAudioObjectPropertyScopeOutput] {
                    observe(id, kAudioDevicePropertyDataSource, scope: scope)
                    observe(id, kAudioDevicePropertyDataSources, scope: scope)
                }
            }
        }
        func route(_ id: AudioDeviceID, scope: AudioObjectPropertyScope) -> DefaultAudioRoute? {
            guard id != 0 else { return nil }
            let key = AudioDeviceProperties.key(id, scope: scope)
            let name = AudioDeviceProperties.string(id, kAudioObjectPropertyName)
            guard !name.isEmpty else { return nil }
            return .init(id: id, key: key, name: name)
        }
        let next = DefaultAudioRoutes(input: route(input, scope: kAudioObjectPropertyScopeInput),
                                      output: route(output, scope: kAudioObjectPropertyScopeOutput))
        guard next != routes else { return }
        routes = next
        for changed in Array(listeners.values) { changed(next) }
    }
}
