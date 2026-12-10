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

enum AudioRouteDirection {
    case input, output

    var title: String { self == .input ? "输入" : "输出" }
    var scope: AudioObjectPropertyScope {
        self == .input ? kAudioObjectPropertyScopeInput : kAudioObjectPropertyScopeOutput
    }
    var selector: AudioObjectPropertySelector {
        self == .input ? kAudioHardwarePropertyDefaultInputDevice : kAudioHardwarePropertyDefaultOutputDevice
    }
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

    func currentID(for direction: AudioRouteDirection) -> AudioDeviceID {
        AudioDeviceProperties.value(system, direction.selector, default: AudioDeviceID(0))
    }

    private func route(_ id: AudioDeviceID, for direction: AudioRouteDirection) -> DefaultAudioRoute? {
        guard id != 0 else { return nil }
        let name = AudioDeviceProperties.string(id, kAudioObjectPropertyName)
        guard !name.isEmpty else { return nil }
        return .init(id: id, key: AudioDeviceProperties.key(id, scope: direction.scope), name: name)
    }

    func choices(for direction: AudioRouteDirection) -> [DefaultAudioRoute] {
        let ids: [AudioDeviceID] = AudioDeviceProperties.array(system, kAudioHardwarePropertyDevices)
        return ids.compactMap { id in
            guard AudioDeviceProperties.value(id, kAudioDevicePropertyDeviceIsAlive, default: UInt32(0)) != 0,
                  AudioDeviceProperties.value(id, kAudioDevicePropertyIsHidden, default: UInt32(0)) == 0,
                  AudioDeviceProperties.value(id, kAudioDevicePropertyDeviceCanBeDefaultDevice,
                                              scope: direction.scope, default: UInt32(0)) != 0,
                  AudioDeviceProperties.channels(id, scope: direction.scope) > 0 else { return nil }
            return route(id, for: direction)
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    func select(_ requested: DefaultAudioRoute, for direction: AudioRouteDirection) -> Bool {
        defer { refresh() }
        guard let available = choices(for: direction).first(where: { $0.matches(requested) }) else { return false }
        var id = available.id
        if id == currentID(for: direction) { return true }
        var address = AudioObjectPropertyAddress(mSelector: direction.selector, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        return AudioObjectSetPropertyData(system, &address, 0, nil, UInt32(MemoryLayout.size(ofValue: id)), &id) == noErr
    }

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
        let input = currentID(for: .input)
        let output = currentID(for: .output)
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
        let next = DefaultAudioRoutes(input: route(input, for: .input), output: route(output, for: .output))
        guard next != routes else { return }
        routes = next
        for changed in Array(listeners.values) { changed(next) }
    }
}
