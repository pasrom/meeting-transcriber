#!/usr/bin/env swift
// Adds, switches and removes audio input devices for the device-change e2e
// scenario (scripts/e2e-device-change-scenario.sh), through the HAL directly.
// Meant for a throwaway VM: it changes the system default input and creates a
// system-wide aggregate device, which have no business on a host whose audio
// setup matters.
//
// The Bluetooth headset lane (scripts/e2e-bt-headset.sh) uses only list and
// the default-device commands, to find the headset's input and to put the
// default input and output back where a headset connection moved them.
//
// Usage: audio-device.swift <command> [options]
//   list                        every device with inputs: id, uid, name
//   default-input               print the default input's uid and name
//   set-default-input --uid U   make device U the default input
//   default-output              print the default output's uid and name
//   set-default-output --uid U  make device U the default output
//   aggregate --uid U --name N --sub SUBUID
//                               create a public aggregate device U over the
//                               device SUBUID, print "created id=N", then hold
//                               it until SIGTERM or SIGINT and destroy it
//                               ("destroyed"). Held, because a public
//                               aggregate outlives its creator (measured on
//                               macOS 27.2: one whose holder was killed with
//                               SIGKILL stayed in the device list), so the
//                               removal needs an owner: the signal
//   destroy --uid U             destroy aggregate U if it exists, the cleanup
//                               after a holder that was killed
//
// Exit: 0 done, 1 a HAL call failed, 2 usage.

import CoreAudio
import Foundation

func fail(_ message: String, _ code: Int32 = 1) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(code)
}

func address(
    _ selector: AudioObjectPropertySelector,
    _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
}

let system = AudioObjectID(kAudioObjectSystemObject)

func deviceIDs() -> [AudioDeviceID] {
    var addr = address(kAudioHardwarePropertyDevices)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(system, &addr, 0, nil, &size) == noErr else { return [] }
    var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
    guard AudioObjectGetPropertyData(system, &addr, 0, nil, &size, &ids) == noErr else { return [] }
    return ids
}

func stringProperty(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
    var addr = address(selector)
    var value: Unmanaged<CFString>?
    var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &value) == noErr, let value else { return nil }
    return value.takeRetainedValue() as String
}

func inputChannels(_ id: AudioDeviceID) -> Int {
    var addr = address(kAudioDevicePropertyStreamConfiguration, kAudioDevicePropertyScopeInput)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(id, &addr, 0, nil, &size) == noErr, size > 0 else { return 0 }
    let raw = UnsafeMutableRawPointer.allocate(
        byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment,
    )
    defer { raw.deallocate() }
    guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, raw) == noErr else { return 0 }
    let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
    return list.reduce(0) { $0 + Int($1.mNumberChannels) }
}

func device(uid: String) -> AudioDeviceID? {
    deviceIDs().first { stringProperty($0, kAudioDevicePropertyDeviceUID) == uid }
}

func describe(_ id: AudioDeviceID) -> String {
    "uid=\(stringProperty(id, kAudioDevicePropertyDeviceUID) ?? "?") "
        + "name=\(stringProperty(id, kAudioObjectPropertyName) ?? "?")"
}

func defaultSelector(_ command: String) -> AudioObjectPropertySelector {
    command.hasSuffix("output") ? kAudioHardwarePropertyDefaultOutputDevice : kAudioHardwarePropertyDefaultInputDevice
}

func option(_ name: String, in args: [String]) -> String? {
    guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
    return args[i + 1]
}

let args = Array(CommandLine.arguments.dropFirst())
guard let command = args.first else {
    fail("usage: audio-device.swift list|default-input|set-default-input|default-output|set-default-output|aggregate", 2)
}

switch command {
case "list":
    for id in deviceIDs() where inputChannels(id) > 0 {
        print("id=\(id) \(describe(id))")
    }

case "default-input", "default-output":
    var addr = address(defaultSelector(command))
    var id = AudioDeviceID(0)
    var size = UInt32(MemoryLayout<AudioDeviceID>.size)
    let status = AudioObjectGetPropertyData(system, &addr, 0, nil, &size, &id)
    guard status == noErr else { fail("reading the \(command) failed: \(status)") }
    print(describe(id))

case "set-default-input", "set-default-output":
    guard let uid = option("--uid", in: args) else { fail("\(command) needs --uid", 2) }
    guard var id = device(uid: uid) else { fail("no device with uid \(uid)") }
    var addr = address(defaultSelector(command))
    let status = AudioObjectSetPropertyData(
        system, &addr, 0, nil, UInt32(MemoryLayout<AudioDeviceID>.size), &id,
    )
    guard status == noErr else { fail("\(command) to \(uid) failed: \(status)") }
    print("\(command.dropFirst(4)) \(describe(id))")

case "aggregate":
    guard let uid = option("--uid", in: args), let name = option("--name", in: args),
          let sub = option("--sub", in: args)
    else { fail("aggregate needs --uid, --name and --sub", 2) }
    guard device(uid: sub) != nil else { fail("no sub-device with uid \(sub)") }
    let description: [String: Any] = [
        kAudioAggregateDeviceUIDKey: uid,
        kAudioAggregateDeviceNameKey: name,
        kAudioAggregateDeviceIsPrivateKey: 0,
        kAudioAggregateDeviceMainSubDeviceKey: sub,
        kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: sub]],
    ]
    var id = AudioDeviceID(0)
    let status = AudioHardwareCreateAggregateDevice(description as CFDictionary, &id)
    guard status == noErr else { fail("creating the aggregate failed: \(status)") }
    print("created id=\(id)")
    fflush(stdout)
    // Held until a signal, then destroyed on the main queue.
    var sources: [DispatchSourceSignal] = []
    for sig in [SIGTERM, SIGINT] {
        signal(sig, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
        source.setEventHandler {
            let destroyed = AudioHardwareDestroyAggregateDevice(id)
            print(destroyed == noErr ? "destroyed" : "destroying failed: \(destroyed)")
            exit(destroyed == noErr ? 0 : 1)
        }
        source.resume()
        sources.append(source)
    }
    dispatchMain()

case "destroy":
    guard let uid = option("--uid", in: args) else { fail("destroy needs --uid", 2) }
    guard let id = device(uid: uid) else { print("no device with uid \(uid)"); exit(0) }
    let status = AudioHardwareDestroyAggregateDevice(id)
    guard status == noErr else { fail("destroying \(uid) failed: \(status)") }
    print("destroyed \(uid)")

default:
    fail("unknown command: \(command)", 2)
}
