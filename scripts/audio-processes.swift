#!/usr/bin/env swift
// Prints every process that runs audio input or output right now, one per
// line: "in=0|1 out=0|1 pid=N bundle=ID exe=PATH". Property reads on Core
// Audio's process objects only, the same objects MicInputDetector reads; it
// opens no device. Used by the Firefox call scenario
// (scripts/e2e-firefox-scenario.sh) to show which of a browser's processes
// holds the microphone.
//
// Exit: 0 read (also when no process runs audio), 1 a HAL call failed.

import CoreAudio
import Foundation

func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(
        mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain,
    )
}

func number(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> Int32 {
    var addr = address(selector)
    var value: Int32 = 0
    var size = UInt32(MemoryLayout<Int32>.size)
    guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &value) == noErr else { return 0 }
    return value
}

func bundleID(_ id: AudioObjectID) -> String {
    var addr = address(kAudioProcessPropertyBundleID)
    var value: Unmanaged<CFString>?
    var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &value) == noErr, let value else { return "?" }
    return value.takeRetainedValue() as String
}

func executable(_ pid: pid_t) -> String {
    var buffer = [UInt8](repeating: 0, count: 4 * Int(MAXPATHLEN))
    let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
    return length > 0 ? String(bytes: buffer.prefix(Int(length)), encoding: .utf8) ?? "?" : "?"
}

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}

let system = AudioObjectID(kAudioObjectSystemObject)
var list = address(kAudioHardwarePropertyProcessObjectList)
var size: UInt32 = 0
guard AudioObjectGetPropertyDataSize(system, &list, 0, nil, &size) == noErr else {
    fail("the size of the audio process list could not be read")
}
var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
guard AudioObjectGetPropertyData(system, &list, 0, nil, &size, &ids) == noErr else {
    fail("the audio process list could not be read")
}
// The list can have shrunk between the two calls.
for id in ids.prefix(Int(size) / MemoryLayout<AudioObjectID>.size) {
    let input = number(id, kAudioProcessPropertyIsRunningInput)
    let output = number(id, kAudioProcessPropertyIsRunningOutput)
    guard input != 0 || output != 0 else { continue }
    let pid = number(id, kAudioProcessPropertyPID)
    print("in=\(input) out=\(output) pid=\(pid) bundle=\(bundleID(id)) exe=\(executable(pid))")
}
