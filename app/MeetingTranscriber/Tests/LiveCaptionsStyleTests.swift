@testable import MeetingTranscriber
import SwiftUI
import ViewInspector
import XCTest

/// Caption bar style options: their stored values, what the overlay renders
/// with them, and one wiring test per Settings control.
@MainActor
final class LiveCaptionsStyleTests: XCTestCase {
    private func makeDefaults() throws -> UserDefaults {
        let name = "live-captions-style-\(getpid())-\(UUID().uuidString)"
        addTeardownBlock { DefaultsSuite.remove(name) }
        return try XCTUnwrap(DefaultsSuite.open(name))
    }

    // MARK: - Settings storage

    /// An upgrade must leave the bar looking as it shipped.
    func testDefaultsReproduceTheShippedBar() throws {
        let style = try AppSettings(defaults: makeDefaults()).liveCaptionsStyle
        XCTAssertEqual(style.theme, .whiteOnDark)
        XCTAssertEqual(style.fontDesign, .rounded)
        XCTAssertEqual(style.backgroundOpacity, 0.55)
        XCTAssertTrue(style.showsSpeakerNames)
        XCTAssertTrue(style.showsEngine)
    }

    func testStylePersistsAcrossInstances() throws {
        let defaults = try makeDefaults()
        let settings = AppSettings(defaults: defaults)
        settings.liveCaptionsTheme = .darkOnLight
        settings.liveCaptionsFontDesign = .monospaced
        settings.liveCaptionsBackgroundOpacity = 0.8
        settings.liveCaptionsShowsSpeakerNames = false
        settings.liveCaptionsShowsEngine = false

        XCTAssertEqual(
            AppSettings(defaults: defaults).liveCaptionsStyle,
            LiveCaptionsStyle(
                theme: .darkOnLight, fontDesign: .monospaced, backgroundOpacity: 0.8,
                showsSpeakerNames: false, showsEngine: false,
            ),
        )
    }

    func testOpacityClampsOnWriteAndRead() throws {
        let defaults = try makeDefaults()
        let settings = AppSettings(defaults: defaults)
        settings.liveCaptionsBackgroundOpacity = -0.5
        XCTAssertEqual(settings.liveCaptionsBackgroundOpacity, 0)
        XCTAssertEqual(defaults.double(forKey: "liveCaptionsBackgroundOpacity"), 0)

        defaults.set(7.0, forKey: "liveCaptionsBackgroundOpacity")
        XCTAssertEqual(AppSettings(defaults: defaults).liveCaptionsBackgroundOpacity, 1)
    }

    func testUnknownStoredValuesReadAsDefaults() throws {
        let defaults = try makeDefaults()
        defaults.set("neon", forKey: "liveCaptionsTheme")
        defaults.set("comic", forKey: "liveCaptionsFontDesign")
        let settings = AppSettings(defaults: defaults)
        XCTAssertEqual(settings.liveCaptionsTheme, .whiteOnDark)
        XCTAssertEqual(settings.liveCaptionsFontDesign, .rounded)
    }

    func testNaNStoredOpacityReadsAsDefault() throws {
        let defaults = try makeDefaults()
        defaults.set(Double.nan, forKey: "liveCaptionsBackgroundOpacity")
        XCTAssertEqual(AppSettings(defaults: defaults).liveCaptionsBackgroundOpacity, 0.55)
    }

    /// White on dark follows the system appearance as the bar always did; the other themes pin the material their text needs.
    func testThemesPinTheMaterialTheirTextNeeds() {
        XCTAssertNil(LiveCaptionsTheme.whiteOnDark.pinnedColorScheme)
        XCTAssertEqual(LiveCaptionsTheme.yellowOnDark.pinnedColorScheme, .dark)
        XCTAssertEqual(LiveCaptionsTheme.darkOnLight.pinnedColorScheme, .light)
    }

    /// The engine label is small text, so it needs 4.5:1 over the full-opacity light backing.
    func testDarkOnLightEngineLabelReadsAtFullBacking() throws {
        let theme = LiveCaptionsTheme.darkOnLight
        let label = try XCTUnwrap(NSColor(theme.faint).usingColorSpace(.sRGB))
        let backing = try XCTUnwrap(NSColor(theme.backing).usingColorSpace(.sRGB))
        func blend(_ fg: CGFloat, _ bg: CGFloat) -> CGFloat {
            fg * label.alphaComponent + bg * (1 - label.alphaComponent)
        }
        func lin(_ c: CGFloat) -> CGFloat {
            c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        func luminance(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat) -> CGFloat {
            0.2126 * lin(r) + 0.7152 * lin(g) + 0.0722 * lin(b)
        }
        let text = luminance(
            blend(label.redComponent, backing.redComponent),
            blend(label.greenComponent, backing.greenComponent),
            blend(label.blueComponent, backing.blueComponent),
        )
        let back = luminance(backing.redComponent, backing.greenComponent, backing.blueComponent)
        XCTAssertGreaterThanOrEqual((back + 0.05) / (text + 0.05), 4.5)
    }

    // MARK: - Overlay

    private func captioningState(_ style: LiveCaptionsStyle) -> LiveCaptionsState {
        let state = LiveCaptionsState()
        state.style = style
        state.setActiveBackend("Parakeet EOU · EN")
        state.applyPartial("hello", channel: .mic)
        return state
    }

    func testHiddenSpeakerNamesAndEngineLeaveOnlyTheCaption() throws {
        let state = captioningState(LiveCaptionsStyle(showsSpeakerNames: false, showsEngine: false))
        defer { state.clear() }
        let overlay = try LiveCaptionsOverlay(state: state).inspect()
        XCTAssertNoThrow(try overlay.find(text: "hello"))
        XCTAssertThrowsError(try overlay.find(text: state.label(for: .mic) + ":"))
        XCTAssertThrowsError(try overlay.find(text: "Parakeet EOU · EN"))
    }

    func testShownSpeakerNamesAndEngineRender() throws {
        let state = captioningState(LiveCaptionsStyle())
        defer { state.clear() }
        let overlay = try LiveCaptionsOverlay(state: state).inspect()
        XCTAssertNoThrow(try overlay.find(text: state.label(for: .mic) + ":"))
        XCTAssertNoThrow(try overlay.find(text: "Parakeet EOU · EN"))
    }

    /// Rendered, since ViewInspector cannot reach the clipped row text: the yellow theme must put
    /// yellow pixels on screen, which only the caption text can (speaker names are off).
    func testCaptionTextTakesTheThemeColor() throws {
        func yellowPixels(_ theme: LiveCaptionsTheme) throws -> Int {
            let bar = LiveCaptionsBar(
                rows: [LiveCaptionsOverlay.Row(channel: .app, speaker: "A", text: "hello there")],
                backend: nil, size: .large,
                style: LiveCaptionsStyle(theme: theme, backgroundOpacity: 1, showsSpeakerNames: false),
            )
            let host = NSHostingView(rootView: bar)
            host.frame = NSRect(origin: .zero, size: host.fittingSize)
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            var count = 0
            for x in 0 ..< bitmap.pixelsWide {
                for y in 0 ..< bitmap.pixelsHigh {
                    guard let c = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                    if c.redComponent > 0.8, c.greenComponent > 0.7, c.blueComponent < 0.4 { count += 1 }
                }
            }
            return count
        }
        XCTAssertGreaterThan(try yellowPixels(.yellowOnDark), 50)
        XCTAssertEqual(try yellowPixels(.whiteOnDark), 0, "premise: nothing else in the bar is yellow")
    }

    /// A black backing at full opacity draws darker padding than at the slider's minimum.
    func testBackingFollowsTheOpacitySetting() throws {
        func paddingBrightness(_ opacity: Double) throws -> CGFloat {
            let bar = LiveCaptionsBar(
                rows: [LiveCaptionsOverlay.Row(channel: .app, speaker: "A", text: "hi")],
                backend: nil, size: .medium, style: LiveCaptionsStyle(backgroundOpacity: opacity),
            )
            let host = NSHostingView(rootView: bar)
            host.frame = NSRect(origin: .zero, size: host.fittingSize)
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let pixel = try XCTUnwrap(bitmap.colorAt(x: bitmap.pixelsWide / 2, y: 4)?.usingColorSpace(.sRGB))
            return pixel.brightnessComponent * pixel.alphaComponent
        }
        let full = try paddingBrightness(1)
        let faint = try paddingBrightness(0.45)
        XCTAssertLessThan(full, faint, "full \(full), faint \(faint)")
    }

    /// At minimum opacity (0), the bar's background, material, and shadow are all transparent.
    func testZeroOpacityMakesBackgroundTransparent() throws {
        let zeroBar = LiveCaptionsBar(
            rows: [LiveCaptionsOverlay.Row(channel: .app, speaker: "A", text: "hello")],
            backend: nil, size: .medium,
            style: LiveCaptionsStyle(backgroundOpacity: LiveCaptionsStyle.backgroundOpacityRange.lowerBound, showsSpeakerNames: false),
        )
        let dimBar = LiveCaptionsBar(
            rows: [LiveCaptionsOverlay.Row(channel: .app, speaker: "A", text: "hello")],
            backend: nil, size: .medium,
            style: LiveCaptionsStyle(backgroundOpacity: 0.45, showsSpeakerNames: false),
        )
        XCTAssertEqual(
            try dimBar.inspect().findAll(ViewType.Shape.self).count,
            try zeroBar.inspect().findAll(ViewType.Shape.self).count + 1,
        )

        let host = NSHostingView(rootView: zeroBar)
        host.frame = NSRect(origin: .zero, size: host.fittingSize)
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        // Vertical padding above and below the text (where a drop shadow lands) must stay transparent.
        let topPadding = try XCTUnwrap(bitmap.colorAt(x: bitmap.pixelsWide / 2, y: 4)?.usingColorSpace(.sRGB))
        XCTAssertEqual(topPadding.alphaComponent, 0, accuracy: 0.002)
        let underTextPadding = try XCTUnwrap(bitmap.colorAt(x: 40, y: bitmap.pixelsHigh - 10)?.usingColorSpace(.sRGB))
        XCTAssertEqual(underTextPadding.alphaComponent, 0, accuracy: 0.002)
    }

    /// Low opacity fades the material layer itself rather than only the tint color on top of it.
    func testMaterialFadesWithOpacity() throws {
        func paddingAlpha(_ opacity: Double) throws -> CGFloat {
            let bar = LiveCaptionsBar(
                rows: [LiveCaptionsOverlay.Row(channel: .app, speaker: "A", text: "hi")],
                backend: nil, size: .medium, style: LiveCaptionsStyle(backgroundOpacity: opacity),
            )
            let host = NSHostingView(rootView: bar)
            host.frame = NSRect(origin: .zero, size: host.fittingSize)
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let pixel = try XCTUnwrap(bitmap.colorAt(x: bitmap.pixelsWide / 2, y: 4)?.usingColorSpace(.sRGB))
            return pixel.alphaComponent
        }
        let low = try paddingAlpha(0.1)
        let high = try paddingAlpha(0.8)
        XCTAssertLessThan(low, 0.35, "low \(low)")
        XCTAssertLessThan(low, high, "low \(low), high \(high)")
    }

    /// Each pinned theme keeps its material against the system appearance: dark text on a dark
    /// material, or yellow on a light one (2.3:1 at 0.45), was unreadable.
    func testPinnedThemesKeepTheirMaterialAgainstTheSystemAppearance() throws {
        func paddingBrightness(_ theme: LiveCaptionsTheme, _ appearance: NSAppearance.Name) throws -> CGFloat {
            let bar = LiveCaptionsBar(
                rows: [LiveCaptionsOverlay.Row(channel: .app, speaker: "A", text: "hi")],
                backend: nil, size: .medium, style: LiveCaptionsStyle(theme: theme, backgroundOpacity: 0.45),
            )
            let host = NSHostingView(rootView: bar)
            host.appearance = NSAppearance(named: appearance)
            host.frame = NSRect(origin: .zero, size: host.fittingSize)
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let pixel = try XCTUnwrap(bitmap.colorAt(x: bitmap.pixelsWide / 2, y: 4)?.usingColorSpace(.sRGB))
            return pixel.brightnessComponent * pixel.alphaComponent
        }
        XCTAssertGreaterThan(try paddingBrightness(.darkOnLight, .darkAqua), 0.6)
        XCTAssertLessThan(try paddingBrightness(.yellowOnDark, .aqua), 0.2)
    }

    /// Through the overlay, so the size and font the state carries reach the text and the row clip: at
    /// large New York a one-line row is 34 pt and a long row two 34 pt lines, where rounded is 33 pt.
    func testOverlayClipsRowsAtTheChosenFontsPitch() throws {
        let state = LiveCaptionsState()
        defer { state.clear() }
        state.setSize(.large)
        state.style = LiveCaptionsStyle(fontDesign: .serif, showsSpeakerNames: false, showsEngine: false)
        state.applyFinalized("Short line.", channel: .app)
        state.applyPartial(String(repeating: "a long hypothesis that keeps going ", count: 8), channel: .mic)
        var reported: CGRect?
        let host = NSHostingView(
            rootView: LiveCaptionsOverlay(state: state)
                .onPreferenceChange(LiveCaptionsContentFrameKey.self) { frame in
                    MainActor.assumeIsolated { reported = frame }
                },
        )
        host.sizingOptions = []
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: LiveCaptionsSize.large.panelSize),
            styleMask: [.borderless], backing: .buffered, defer: false,
        )
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.3))

        let serif = LiveCaptionsOverlay.lineHeight(fontSize: 28, design: .serif)
        XCTAssertNotEqual(serif, LiveCaptionsOverlay.lineHeight(fontSize: 28, design: .rounded), "premise")
        XCTAssertEqual(try XCTUnwrap(reported).height, 28 + serif + 4 + 2 * serif, accuracy: 0.5)
    }

    /// The row clip holds two lines of the chosen typeface; at the rounded pitch
    /// a taller face showed a strip of a hidden line, a shorter one lost a line.
    func testTextClipCapsAtTwoLinesInEveryFontDesign() {
        for design in LiveCaptionsFontDesign.allCases {
            for size in LiveCaptionsSize.allCases {
                let line = LiveCaptionsOverlay.lineHeight(fontSize: size.fontSize, design: design)
                func height(_ text: String, cap: CGFloat?) -> CGFloat {
                    let text = Text(text).font(.system(size: size.fontSize, weight: .medium, design: design.design))
                    let view = cap.map { AnyView(LiveCaptionTextClip(maxHeight: $0) { text }) } ?? AnyView(text)
                    return NSHostingController(rootView: view.frame(width: 300))
                        .sizeThatFits(in: CGSize(width: 300, height: 1000)).height
                }
                let long = String(repeating: "long caption words ", count: 20)
                XCTAssertEqual(height("short", cap: 2 * line), line, accuracy: 0.5, "\(design) \(size)")
                XCTAssertEqual(height(long, cap: 2 * line), 2 * line, accuracy: 0.01, "\(design) \(size)")
                let unclipped = height(long, cap: nil)
                XCTAssertEqual(unclipped / line, (unclipped / line).rounded(), accuracy: 0.02, "\(design) \(size)")
            }
        }
    }

    // MARK: - Settings controls

    private func styleView(_ settings: AppSettings) -> CaptionStyleSettings {
        CaptionStyleSettings(settings: settings)
    }

    func testThemePickerWritesBack() throws {
        let settings = try AppSettings(defaults: makeDefaults())
        try styleView(settings).inspect()
            .find(viewWithAccessibilityIdentifier: A11yID.liveCaptionsThemePicker)
            .find(ViewType.Picker.self)
            .select(value: LiveCaptionsTheme.yellowOnDark)
        XCTAssertEqual(settings.liveCaptionsTheme, .yellowOnDark)
    }

    func testFontPickerWritesBack() throws {
        let settings = try AppSettings(defaults: makeDefaults())
        try styleView(settings).inspect()
            .find(viewWithAccessibilityIdentifier: A11yID.liveCaptionsFontPicker)
            .find(ViewType.Picker.self)
            .select(value: LiveCaptionsFontDesign.serif)
        XCTAssertEqual(settings.liveCaptionsFontDesign, .serif)
    }

    func testOpacitySliderWritesBack() throws {
        let settings = try AppSettings(defaults: makeDefaults())
        try styleView(settings).inspect()
            .find(viewWithAccessibilityIdentifier: A11yID.liveCaptionsOpacitySlider)
            .find(ViewType.Slider.self)
            .setValue(1)
        XCTAssertEqual(settings.liveCaptionsBackgroundOpacity, 1, accuracy: 0.001)
    }

    func testSpeakerNamesToggleWritesBack() throws {
        let settings = try AppSettings(defaults: makeDefaults())
        try styleView(settings).inspect()
            .find(viewWithAccessibilityIdentifier: A11yID.liveCaptionsSpeakerNamesToggle)
            .find(ViewType.Toggle.self)
            .tap()
        XCTAssertFalse(settings.liveCaptionsShowsSpeakerNames)
    }

    func testEngineToggleWritesBack() throws {
        let settings = try AppSettings(defaults: makeDefaults())
        try styleView(settings).inspect()
            .find(viewWithAccessibilityIdentifier: A11yID.liveCaptionsEngineToggle)
            .find(ViewType.Toggle.self)
            .tap()
        XCTAssertFalse(settings.liveCaptionsShowsEngine)
    }

    /// A hidden bar has no look to set, as with the size picker.
    func testStyleControlsDisabledWhenOverlayHidden() throws {
        let settings = try AppSettings(defaults: makeDefaults())
        settings.liveCaptionsOverlayEnabled = false
        let view = try styleView(settings).inspect()
        for id in [
            A11yID.liveCaptionsThemePicker, A11yID.liveCaptionsFontPicker, A11yID.liveCaptionsOpacitySlider,
            A11yID.liveCaptionsSpeakerNamesToggle, A11yID.liveCaptionsEngineToggle,
        ] {
            XCTAssertTrue(try view.find(viewWithAccessibilityIdentifier: id).isDisabled(), id)
        }
    }

    // MARK: - Preview

    func testPreviewDrawsTheSampleInTheChosenStyle() throws {
        let settings = try AppSettings(defaults: makeDefaults())
        settings.liveCaptionsTheme = .darkOnLight
        settings.liveCaptionsFontDesign = .serif
        settings.liveCaptionsShowsSpeakerNames = false
        let bar = try styleView(settings).inspect().find(LiveCaptionsBar.self).actualView()
        XCTAssertEqual(bar.style, settings.liveCaptionsStyle)
        XCTAssertEqual(bar.size, settings.liveCaptionsSize)

        let preview = try styleView(settings).inspect().find(CaptionStylePreview.self)
        XCTAssertNoThrow(try preview.find(text: "Yes, the docs are ready."))
        XCTAssertNoThrow(try preview.find(text: CaptionStylePreview.sampleEngine))
        XCTAssertThrowsError(try preview.find(text: "Me:"), "speaker names are off")
    }

    func testPreviewHiddenWithTheOverlay() throws {
        let settings = try AppSettings(defaults: makeDefaults())
        settings.liveCaptionsOverlayEnabled = false
        XCTAssertThrowsError(try styleView(settings).inspect().find(CaptionStylePreview.self))
    }

    func testCaptionsTabHostsTheStyleControls() throws {
        let view = try CaptionsSettingsView(
            settings: AppSettings(defaults: makeDefaults()),
            whisperKitEngine: WhisperKitEngine(),
            parakeetEngine: ParakeetEngine(),
        )
        XCTAssertNoThrow(try view.inspect().find(CaptionStyleSettings.self))
    }
}
