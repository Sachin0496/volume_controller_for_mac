import AppKit
import MixerState
import SwiftUI

/// Renders the mixer panel to a PNG and exits.
///
/// This is a diagnostic, not a feature: a menu-bar popover cannot be screenshotted from a
/// script, so without it the only way to check what the UI draws is to ask someone to click
/// the icon and describe it. Rendering the real view with the real model closes that gap.
@MainActor
enum PanelSnapshot {

    static func render(model: MixerModel, to path: String) {
        // Give the engine a poll cycle to discover processes, otherwise we would render an
        // empty panel and learn nothing.
        RunLoop.current.run(until: Date().addingTimeInterval(2.5))

        let renderer = ImageRenderer(content: MixerPanel(model: model).frame(width: 320))
        renderer.scale = 2

        guard let image = renderer.nsImage,
              let tiff = image.tiffRepresentation,
              let bitmap = NSBitmapImageRep(data: tiff),
              let png = bitmap.representation(using: .png, properties: [:]) else {
            FileHandle.standardError.write(Data("failed to render the panel\n".utf8))
            exit(1)
        }

        do {
            try png.write(to: URL(fileURLWithPath: path))
        } catch {
            FileHandle.standardError.write(Data("failed to write \(path): \(error)\n".utf8))
            exit(1)
        }

        // `ImageRenderer` draws sliders and buttons as placeholder blocks, so a blank strip
        // area in the main render is ambiguous: it could be missing data or just controls it
        // will not draw. This second, control-free render of the same data settles it.
        let plain = VStack(alignment: .leading, spacing: 4) {
            Text("strips: \(model.strips.count)").bold()
            ForEach(model.strips) { strip in
                Text("\(strip.isPlaying ? "▶︎" : "· ") \(strip.name)  [\(strip.id.bundleID)]")
                    .font(.caption)
            }
        }
        .padding(12)
        .frame(width: 420, alignment: .leading)

        let plainRenderer = ImageRenderer(content: plain)
        plainRenderer.scale = 2
        if let image = plainRenderer.nsImage,
           let tiff = image.tiffRepresentation,
           let bitmap = NSBitmapImageRep(data: tiff),
           let png = bitmap.representation(using: .png, properties: [:]) {
            let plainPath = path.replacingOccurrences(of: ".png", with: "-data.png")
            try? png.write(to: URL(fileURLWithPath: plainPath))
            print("rendered \(plainPath)")
        }

        // Report the same facts the picture shows, so a failure is diagnosable even if the
        // image is not being looked at.
        print("rendered \(path)")
        print("availability: \(model.availability), strips: \(model.strips.count)")
        for strip in model.strips {
            print("  [\(strip.isPlaying ? "playing" : "idle")] \(strip.name) — \(strip.id.bundleID)")
        }

        exit(check(bitmap: bitmap, stripCount: model.strips.count) ? 0 : 1)
    }

    /// Fail if the strip region of the panel drew nothing.
    ///
    /// This guards a bug no unit test can see: the strip list lived in a `ScrollView`, which
    /// has no intrinsic height, and a menu-bar window sizes itself to its content — so the
    /// list rendered at zero height and the panel showed a master slider and nothing else,
    /// while the model happily reported every strip.
    ///
    /// Checking the panel's *height* does not catch it: `ImageRenderer` resolves the same
    /// collapsing layout to a normal size, so the buggy build measured fine and drew an empty
    /// band. Counting pixels that differ from the background is what actually distinguishes
    /// "rows are drawn" from "nothing is there".
    ///
    /// Only meaningful while the list fits without scrolling — `ImageRenderer` does not draw
    /// `ScrollView` children at all, so above that size the check is skipped rather than
    /// reporting a failure it cannot distinguish from its own limitation.
    private static let maximumCheckableStrips = 7

    private static func check(bitmap: NSBitmapImageRep, stripCount: Int) -> Bool {
        guard stripCount > 0 else { return true }
        guard stripCount <= maximumCheckableStrips else {
            print("skipped pixel check: \(stripCount) strips scroll, and ScrollView content does not render here")
            return true
        }

        let width = bitmap.pixelsWide
        let height = bitmap.pixelsHigh
        // The band between the master section and the footer, in rendered pixels.
        let top = Int(Double(height) * 0.32)
        let bottom = Int(Double(height) * 0.88)
        guard let background = bitmap.colorAt(x: 2, y: 2) else { return true }

        var differing = 0
        var y = top
        while y < bottom {
            var x = 0
            while x < width {
                if let pixel = bitmap.colorAt(x: x, y: y), !isSimilar(pixel, background) {
                    differing += 1
                }
                x += 2
            }
            y += 2
        }

        let minimumInkedPixels = 400
        guard differing >= minimumInkedPixels else {
            FileHandle.standardError.write(Data("""
                FAIL: the strip region is blank (\(differing) non-background pixels) while the \
                model reports \(stripCount) strip(s). The list is rendering nothing — check that \
                it is not inside a view with no intrinsic height.

                """.utf8))
            return false
        }
        print("ok: strip region has \(differing) non-background pixels for \(stripCount) strip(s)")
        return true
    }

    private static func isSimilar(_ lhs: NSColor, _ rhs: NSColor) -> Bool {
        guard let a = lhs.usingColorSpace(.deviceRGB), let b = rhs.usingColorSpace(.deviceRGB) else {
            return true
        }
        let tolerance: CGFloat = 0.06
        return abs(a.redComponent - b.redComponent) < tolerance
            && abs(a.greenComponent - b.greenComponent) < tolerance
            && abs(a.blueComponent - b.blueComponent) < tolerance
    }
}
