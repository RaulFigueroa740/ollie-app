import Foundation
import CoreAudio
import AudioToolbox
import CoreGraphics

/// The Mac's own volume and screen brightness, for the iPhone app (`GET/POST /phone/controls` in `PhoneLink`).
/// Volume and mute: CoreAudio on the default output device (the main "virtual" volume, the one the menu bar slider
/// moves). Brightness: the built-in display through the private DisplayServices framework (loaded with dlopen, so a
/// Mac without it just reports no brightness). External monitors aren't dimmable this way.
enum MacControls {
    // MARK: volume

    private static func outputDevice() -> AudioDeviceID? {
        var id = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &id) == noErr,
              id != 0 else { return nil }
        return id
    }

    private static var volumeAddr = AudioObjectPropertyAddress(
        mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
        mScope: kAudioDevicePropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
    private static var muteAddr = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyMute, mScope: kAudioDevicePropertyScopeOutput,
        mElement: kAudioObjectPropertyElementMain)

    /// 0…1, nil if the output has no volume (some HDMI/USB outputs).
    static var volume: Double? {
        guard let dev = outputDevice(), AudioObjectHasProperty(dev, &volumeAddr) else { return nil }
        var v = Float32(0)
        var size = UInt32(MemoryLayout<Float32>.size)
        guard AudioObjectGetPropertyData(dev, &volumeAddr, 0, nil, &size, &v) == noErr else { return nil }
        return Double(v)
    }

    /// Sets the volume (0…1). Turning it up from mute unmutes, like the volume keys do.
    @discardableResult static func setVolume(_ v: Double) -> Bool {
        guard let dev = outputDevice(), AudioObjectHasProperty(dev, &volumeAddr) else { return false }
        var f = Float32(min(max(v, 0), 1))
        let ok = AudioObjectSetPropertyData(dev, &volumeAddr, 0, nil, UInt32(MemoryLayout<Float32>.size), &f) == noErr
        if ok, f > 0, muted == true { setMuted(false) }
        return ok
    }

    static var muted: Bool? {
        guard let dev = outputDevice(), AudioObjectHasProperty(dev, &muteAddr) else { return nil }
        var m = UInt32(0)
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(dev, &muteAddr, 0, nil, &size, &m) == noErr else { return nil }
        return m != 0
    }

    @discardableResult static func setMuted(_ on: Bool) -> Bool {
        guard let dev = outputDevice(), AudioObjectHasProperty(dev, &muteAddr) else { return false }
        var m = UInt32(on ? 1 : 0)
        return AudioObjectSetPropertyData(dev, &muteAddr, 0, nil, UInt32(MemoryLayout<UInt32>.size), &m) == noErr
    }

    // MARK: brightness

    private typealias GetB = @convention(c) (UInt32, UnsafeMutablePointer<Float>) -> Int32
    private typealias SetB = @convention(c) (UInt32, Float) -> Int32
    private static let ds = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_LAZY)
    private static let getB: GetB? = ds.flatMap { dlsym($0, "DisplayServicesGetBrightness") }
        .map { unsafeBitCast($0, to: GetB.self) }
    private static let setB: SetB? = ds.flatMap { dlsym($0, "DisplayServicesSetBrightness") }
        .map { unsafeBitCast($0, to: SetB.self) }

    /// The built-in screen (else the main display), the one whose brightness can be set.
    private static func display() -> CGDirectDisplayID {
        var ids = [CGDirectDisplayID](repeating: 0, count: 8)
        var n = UInt32(0)
        CGGetOnlineDisplayList(8, &ids, &n)
        return ids.prefix(Int(n)).first(where: { CGDisplayIsBuiltin($0) != 0 }) ?? CGMainDisplayID()
    }

    /// 0…1, nil if this screen's brightness can't be read (an external monitor, or no DisplayServices).
    static var brightness: Double? {
        guard let getB else { return nil }
        var b = Float(0)
        guard getB(display(), &b) == 0 else { return nil }
        return Double(b)
    }

    @discardableResult static func setBrightness(_ b: Double) -> Bool {
        guard let setB else { return false }
        return setB(display(), Float(min(max(b, 0), 1))) == 0
    }

    // MARK: phone

    /// `{volume: 0…100 | null, muted, brightness: 0…100 | null}`.
    static func snapshot() -> [String: Any] {
        func pct(_ v: Double?) -> Any { v.map { Int(($0 * 100).rounded()) } ?? NSNull() }
        return ["volume": pct(volume), "muted": muted ?? false, "brightness": pct(brightness)]
    }

    /// `{volume: 0…100, muted: bool, brightness: 0…100}`, any of them. Returns an error in plain words, or nil.
    static func apply(_ q: [String: Any]) -> String? {
        var errors: [String] = []
        if let v = (q["volume"] as? NSNumber)?.doubleValue, !setVolume(v / 100) {
            errors.append("this Mac's sound output has no volume control")
        }
        if let m = q["muted"] as? Bool, !setMuted(m) { errors.append("this Mac's sound output can't be muted") }
        if let b = (q["brightness"] as? NSNumber)?.doubleValue, !setBrightness(b / 100) {
            errors.append("this Mac's screen brightness can't be set from here")
        }
        return errors.isEmpty ? nil : errors.joined(separator: "; ")
    }
}
