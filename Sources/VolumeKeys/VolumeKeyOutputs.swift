import AudioToolbox
import CoreAudio

struct VolumeKeyOutput: Equatable {
    let key: DeviceKey
    let name: String
}

struct VolumeKeyOutputs: Equatable {
    var devices: [VolumeKeyOutput] = []
    var current: DeviceKey?
}

@MainActor
protocol VolumeOutputMonitoring: AnyObject {
    func start(_ changed: @escaping (VolumeKeyOutputs) -> Void)
    func refresh()
    func stop()
}

/// Reads route metadata only. Never opens a stream or writes an output volume.
@MainActor
final class VolumeKeyOutputMonitor: VolumeOutputMonitoring {
    private struct Observation {
        var address: AudioObjectPropertyAddress
        let block: AudioObjectPropertyListenerBlock
    }
    private let system = AudioObjectID(kAudioObjectSystemObject)
    private var observations: [AudioObjectID: [Observation]] = [:]
    private var changed: ((VolumeKeyOutputs) -> Void)?
    private var previous: VolumeKeyOutputs?

    func start(_ changed: @escaping (VolumeKeyOutputs) -> Void) {
        stop()
        self.changed = changed
        subscribeToSystem()
        refresh()
    }

    private func subscribeToSystem() {
        for selector in [kAudioHardwarePropertyDevices, kAudioHardwarePropertyDefaultOutputDevice,
                         kAudioHardwarePropertyServiceRestarted] {
            observe(system, selector)
        }
    }

    func stop() {
        changed = nil
        previous = nil
        for id in Array(observations.keys) { removeObservers(id) }
    }

    isolated deinit { stop() }

    static func isPhysical(_ transport: UInt32) -> Bool {
        switch transport {
        case kAudioDeviceTransportTypeBuiltIn, kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE,
             kAudioDeviceTransportTypeUSB, kAudioDeviceTransportTypePCI, kAudioDeviceTransportTypeFireWire,
             kAudioDeviceTransportTypeThunderbolt, kAudioDeviceTransportTypeHDMI, kAudioDeviceTransportTypeDisplayPort:
            true
        default: false
        }
    }

    func refresh() {
        guard let changed else { return }
        let ids: [AudioDeviceID] = AudioDeviceProperties.array(system, kAudioHardwarePropertyDevices)
        let currentID = AudioDeviceProperties.value(system, kAudioHardwarePropertyDefaultOutputDevice, default: AudioDeviceID(0))
        let physical = ids.filter {
            Self.isPhysical(AudioDeviceProperties.value($0, kAudioDevicePropertyTransportType, default: UInt32(0)))
        }
        for id in observations.keys.filter({ $0 != system && !physical.contains($0) }) { removeObservers(id) }
        var result = VolumeKeyOutputs()
        for id in physical {
            if observations[id] == nil { subscribeToDevice(id) }
            guard let device = Self.output(id) else { continue }
            result.devices.append(device)
            if id == currentID { result.current = device.key }
        }
        guard result != previous else { return }
        previous = result
        changed(result)
    }

    private static func output(_ id: AudioDeviceID) -> VolumeKeyOutput? {
        let out = kAudioObjectPropertyScopeOutput
        guard AudioDeviceProperties.value(id, kAudioDevicePropertyDeviceIsAlive, default: UInt32(0)) != 0,
              AudioDeviceProperties.value(id, kAudioDevicePropertyIsHidden, default: UInt32(0)) == 0,
              AudioDeviceProperties.value(id, kAudioDevicePropertyDeviceCanBeDefaultDevice, scope: out, default: UInt32(0)) != 0,
              AudioDeviceProperties.channels(id, scope: out) > 0 else { return nil }
        // Core Audio maps this control to the main volume or the preferred output channels.
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
                                                 mScope: out, mElement: kAudioObjectPropertyElementMain)
        var writable = DarwinBoolean(false)
        guard AudioObjectIsPropertySettable(id, &address, &writable) == noErr, writable.boolValue else { return nil }
        let key = AudioDeviceProperties.key(id)
        guard !key.uid.isEmpty else { return nil }
        if AudioDeviceProperties.optionalValue(id, kAudioDevicePropertyJackIsConnected, scope: out, default: UInt32(0)) == 0 {
            // A dedicated headphone jack may still be enumerated after the plug is removed.
            let streams: [AudioStreamID] = AudioDeviceProperties.array(id, kAudioDevicePropertyStreams, scope: out)
            let headphonesOnly = !streams.isEmpty && streams.allSatisfy {
                AudioDeviceProperties.value($0, kAudioStreamPropertyTerminalType, default: UInt32(0)) == kAudioStreamTerminalTypeHeadphones
            }
            if headphonesOnly || key.uid == "BuiltInHeadphoneOutputDevice" { return nil }
        }
        let name = AudioDeviceProperties.string(id, kAudioObjectPropertyName)
        return VolumeKeyOutput(key: key, name: name.isEmpty ? "未命名输出设备" : name)
    }

    private func subscribeToDevice(_ id: AudioDeviceID) {
        for selector in [kAudioObjectPropertyName, kAudioDevicePropertyDeviceIsAlive, kAudioDevicePropertyIsHidden,
                         kAudioDevicePropertyDeviceHasChanged, kAudioObjectPropertyControlList] {
            observe(id, selector)
        }
        for selector in [kAudioDevicePropertyStreams, kAudioDevicePropertyDataSource, kAudioDevicePropertyDataSources,
                         kAudioDevicePropertyJackIsConnected, kAudioDevicePropertyDeviceCanBeDefaultDevice] {
            observe(id, selector, scope: kAudioObjectPropertyScopeOutput)
        }
    }

    private func observe(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector,
                         scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectHasProperty(id, &address) else { return }
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            MainActor.assumeIsolated {
                guard let self, self.changed != nil else { return }
                if selector == kAudioHardwarePropertyServiceRestarted {
                    for object in Array(self.observations.keys) { self.removeObservers(object) }
                    self.subscribeToSystem()
                }
                self.refresh()
            }
        }
        if AudioObjectAddPropertyListenerBlock(id, &address, .main, block) == noErr {
            observations[id, default: []].append(Observation(address: address, block: block))
        }
    }

    private func removeObservers(_ id: AudioObjectID) {
        for var item in observations.removeValue(forKey: id) ?? [] {
            AudioObjectRemovePropertyListenerBlock(id, &item.address, .main, item.block)
        }
    }
}
