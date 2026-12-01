import CoreAudio
import Foundation

struct DeviceKey: Codable, Hashable, Sendable {
    let uid: String
    let source: UInt32?
}

enum AudioDeviceProperties {
    static func key(_ id: AudioDeviceID, scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeOutput) -> DeviceKey {
        let sources: [UInt32] = array(id, kAudioDevicePropertyDataSources, scope: scope)
        let source: UInt32? = sources.count > 1
            ? optionalValue(id, kAudioDevicePropertyDataSource, scope: scope, default: UInt32(0))
            : nil
        return DeviceKey(uid: string(id, kAudioDevicePropertyDeviceUID), source: source)
    }

    private static func address(_ selector: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope) -> AudioObjectPropertyAddress {
        .init(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }
    static func optionalValue<T>(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector,
                                 scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal, default initial: T) -> T? {
        var a = address(selector, scope)
        var result = initial
        var size = UInt32(MemoryLayout<T>.size)
        let status = withUnsafeMutablePointer(to: &result) {
            AudioObjectGetPropertyData(id, &a, 0, nil, &size, $0)
        }
        return status == noErr ? result : nil
    }
    static func value<T>(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector,
                         scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal, default initial: T) -> T {
        optionalValue(id, selector, scope: scope, default: initial) ?? initial
    }
    static func string(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String {
        let result: CFString? = value(id, selector, default: Optional<CFString>.none)
        return result as String? ?? ""
    }
    static func array<T>(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector,
                         scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> [T] {
        var a = address(selector, scope), size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &a, 0, nil, &size) == noErr, size > 0 else { return [] }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<T>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(id, &a, 0, nil, &size, raw) == noErr else { return [] }
        return Array(UnsafeBufferPointer(start: raw.assumingMemoryBound(to: T.self), count: Int(size) / MemoryLayout<T>.stride))
    }
    static func channels(_ id: AudioObjectID, scope: AudioObjectPropertyScope) -> UInt32 {
        var a = address(kAudioDevicePropertyStreamConfiguration, scope), size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &a, 0, nil, &size) == noErr, size >= MemoryLayout<AudioBufferList>.size else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(id, &a, 0, nil, &size, raw) == noErr else { return 0 }
        return UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
            .reduce(0) { $0 + $1.mNumberChannels }
    }
}
