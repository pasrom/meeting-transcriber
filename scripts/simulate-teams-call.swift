// A stand-in for a Microsoft Teams call, for scripts/e2e-ask-first-scenario.sh:
// it holds the power assertion Teams holds during a call and plays an audio
// file in a loop, so the app's tap has a process that plays, until it is killed.
//
// PowerAssertionDetector matches Teams by process name, so the caller runs the
// compiled binary under the name MSTeams. Every start is a new call: macOS
// gives each assertion its own ID, which is what tells two Teams calls apart.
//
// Never run it on a machine whose app is watching: that app takes it for a call.
//
// Usage: MSTeams AUDIO_FILE

import AVFoundation
import IOKit.pwr_mgt

guard CommandLine.arguments.count == 2 else {
    FileHandle.standardError.write(Data("usage: MSTeams AUDIO_FILE\n".utf8))
    exit(2)
}

let player = try AVAudioPlayer(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1]))
player.numberOfLoops = -1
guard player.play() else {
    FileHandle.standardError.write(Data("the audio did not start\n".utf8))
    exit(1)
}

var assertionID: IOPMAssertionID = 0
let result = IOPMAssertionCreateWithName(
    "PreventUserIdleDisplaySleep" as CFString,
    IOPMAssertionLevel(kIOPMAssertionLevelOn),
    "Microsoft Teams Call in progress" as CFString,
    &assertionID,
)
guard result == kIOReturnSuccess else {
    FileHandle.standardError.write(Data("no power assertion (\(result))\n".utf8))
    exit(1)
}

print("call \(assertionID)")
fflush(stdout)
dispatchMain()
