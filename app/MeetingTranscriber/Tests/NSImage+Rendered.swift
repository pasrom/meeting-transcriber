import AppKit
import XCTest

@MainActor
extension NSImage {
    /// The image drawn once into a 2x bitmap under `appearance`.
    ///
    /// `tiffRepresentation` and `cgImage(forProposedRect:context:hints:)` take
    /// the appearance and the scale from the process and the attached display.
    func rendered(in appearance: NSAppearance.Name) throws -> NSBitmapImageRep {
        let scale = 2.0
        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: Int(size.width * scale), pixelsHigh: Int(size.height * scale),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0,
        )?.retagging(with: .sRGB))
        bitmap.size = size
        try XCTUnwrap(NSAppearance(named: appearance)).performAsCurrentDrawingAppearance {
            NSGraphicsContext.saveGraphicsState()
            defer { NSGraphicsContext.restoreGraphicsState() }
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
            draw(in: NSRect(origin: .zero, size: size))
        }
        return bitmap
    }
}
