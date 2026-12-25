@testable import Core
@testable import MeetingTranscriber
import SwiftUI
import ViewInspector
import XCTest

@MainActor
final class AudioSettingsViewTests: XCTestCase {
    /// Shown and disabled rather than gone, so that it can be seen what
    /// "No microphone" switches off.
    func testTheMicrophoneRowsAreDisabledWithoutAMicrophone() throws {
        let settings = try makeIsolatedSettings()
        let ofTheMicrophone: Set = [
            SettingID.microphone.id, SettingID.startRecordingsMicMuted.id, SettingID.micMuteHotkey.id, SettingID.boostQuietBuiltInMic.id,
        ]
        for noMic in [true, false] {
            settings.noMic = noMic
            let pane = try SettingsCatalogPane(.audio, AudioSettingsView(settings: settings))
            XCTAssertTrue(ofTheMicrophone.isSubset(of: pane.identifiers), "no microphone \(noMic)")
            XCTAssertEqual(ofTheMicrophone.intersection(pane.disabledIdentifiers), noMic ? ofTheMicrophone : [], "no microphone \(noMic)")
        }
    }

    /// The delay belongs to the red icon, and it also decides when a channel
    /// that stopped delivering is reported, which happens with the icon off
    /// too: it follows that switch and is never disabled with it.
    func testTheWarningDelayFollowsTheIndicatorAndStaysUsable() throws {
        let settings = try makeIsolatedSettings()
        settings.perChannelIndicatorEnabled = false
        let pane = try SettingsCatalogPane(.audio, AudioSettingsView(settings: settings))
        XCTAssertEqual(
            pane.identifiers.suffix(4),
            [
                SettingID.silentChannelIndicator.id, SettingID.silenceWarningDelay.id,
                A11yID.settingsFold(.captureRepair), SettingID.silentTrackWatchdog.id,
            ],
        )
        XCTAssertFalse(pane.disabledIdentifiers.contains(SettingID.silenceWarningDelay.id))
    }
}
