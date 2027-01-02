#if !APPSTORE
    import Core

    /// What the user reads before a program is added as a hook.
    enum HookConsentText {
        static func title(_ name: String) -> String {
            "Add \u{201C}\(name)\u{201D} as a hook?"
        }

        static func namesTitle(_ name: String) -> String {
            "Let \u{201C}\(name)\u{201D} suggest speaker names?"
        }

        /// What the user reads before the box for names is set. It gets more than
        /// with any event, and before a voice can be left out.
        static let names = [
            "Each time a recording needs names, this program gets everything that was said, with the times, the title and the name of the recorded app, "
                + "before you can leave a voice out. When you run the speaker detection again, it gets that again, also of an older recording.",
            "It runs with the rights of your user account, and can keep the text or send it anywhere.",
            "The app uses its answer only to offer names as buttons.",
        ].joined(separator: "\n\n")

        /// - Parameter readyMade: the hook of the app that is on the list already and
        ///   whose script has this name.
        static func message(path: String, readyMade: BuiltInHookKind? = nil) -> String {
            let twice = readyMade.map { kind in
                "You already have \u{201C}\(BuiltInHookText.title(kind))\u{201D}, whose script has the same name as this program. "
                    + "If it is the same script, both will run."
            }
            return ([
                path,
                "Meeting Transcriber will start this program with the rights of your user account. It can read and change everything you can.",
                "It does not get the permissions you gave Meeting Transcriber, such as the microphone. For what macOS protects, "
                    + "which can include files in Documents, Desktop or Downloads, macOS may ask you separately, or refuse.",
                "For each event you turn on, it is given copies of that event\u{2019}s files: the transcript, with what was said and the names "
                    + "of the speakers the app knows; the meeting notes and the transcript; or the recording and the file with its details, "
                    + "which includes the participants. It also gets the title of the meeting, when it "
                    + "was recorded, and where its files are. It can send all of that anywhere; the app does not check what it does.",
                "To let it suggest speaker names, you are asked again.",
                "Add only programs you trust. The app checks who may change the file, not what is in it, and not who may change the folder it is in.",
            ] + [twice].compactMap(\.self)).joined(separator: "\n\n")
        }
    }
#endif
