/// A native call app the user can watch without adding it: its row under Apps to
/// Watch, how it is detected, and the stored switch behind it. Browser meetings
/// are none: they have a section of their own and always ask.
package struct BuiltInCallApp {
    package let setting: SettingID
    package let app: AppMeetingPattern
    package let isWatched: ReferenceWritableKeyPath<AppSettings, Bool>

    /// In the order Settings lists them.
    package static var all: [Self] {
        [
            .init(setting: .watchTeams, app: .teams, isWatched: \.watchTeams),
            .init(setting: .watchZoom, app: .zoom, isWatched: \.watchZoom),
            .init(setting: .watchWebex, app: .webex, isWatched: \.watchWebex),
            .init(setting: .watchWeChat, app: .wechat, isWatched: \.watchWeChat),
            .init(setting: .watchTencentMeeting, app: .tencentMeeting, isWatched: \.watchTencentMeeting),
            .init(setting: .watchFaceTime, app: .faceTime, isWatched: \.watchFaceTime),
            .init(setting: .watchWhatsApp, app: .whatsApp, isWatched: \.watchWhatsApp),
            .init(setting: .watchSlack, app: .slack, isWatched: \.watchSlack),
            .init(setting: .watchDiscord, app: .discord, isWatched: \.watchDiscord),
        ]
    }
}
