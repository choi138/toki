import AppKit
import CoreImage.CIFilterBuiltins
import QuartzCore

/// Draws the running rabbit in layers above the status button so frame changes never invalidate the
/// button. Every button redraw makes AppKit re-snapshot the item for each other display's menu bar in
/// software; those snapshots skip background filters, so the cutout hides the button's static first
/// frame only on the live menu bar while other displays keep that template image. The layering follows
/// RunCat Neo's status-item rendering.
@MainActor
final class MenuBarRunnerSurface {
    private weak var button: NSStatusBarButton?
    private let cutoutLayer = CALayer()
    private let runnerLayer = CALayer()
    private var frameMasks: [CGImage] = []
    private var tintedFrames: [CGImage] = []
    private var appearanceObservation: NSKeyValueObservation?
    private(set) var frameIndex = 0

    var isShowing: Bool {
        !runnerLayer.isHidden
    }

    var displayedFrame: CGImage? {
        tintedFrames.indices.contains(frameIndex) ? tintedFrames[frameIndex] : nil
    }

    init(button: NSStatusBarButton) {
        self.button = button
        button.wantsLayer = true
        button.layerUsesCoreImageFilters = true

        let cutout = CIFilter.sourceOutCompositing()
        cutout.backgroundImage = CIImage(color: CIColor.black)
            .cropped(to: CGRect(x: -512, y: -512, width: 1024, height: 1024))
        cutoutLayer.backgroundFilters = [cutout]
        runnerLayer.contentsGravity = .resize
        for layer in [cutoutLayer, runnerLayer] {
            layer.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull(), "hidden": NSNull()]
            layer.isHidden = true
            button.layer?.addSublayer(layer)
        }

        appearanceObservation = button.observe(\.effectiveAppearance, options: [.new]) { [weak self] button, _ in
            MainActor.assumeIsolated {
                self?.applyTint(for: button.effectiveAppearance)
            }
        }
        applyTint(for: button.effectiveAppearance)
    }

    func show(frames: [CGImage]) {
        guard !frames.isEmpty else { return }
        frameMasks = frames
        frameIndex = 0
        applyTint(for: button?.effectiveAppearance)
        layout()
        cutoutLayer.isHidden = false
        runnerLayer.isHidden = false
    }

    func advanceFrame() {
        guard !tintedFrames.isEmpty else { return }
        frameIndex = (frameIndex + 1) % tintedFrames.count
        runnerLayer.contents = tintedFrames[frameIndex]
    }

    func hide() {
        cutoutLayer.isHidden = true
        runnerLayer.isHidden = true
        runnerLayer.contents = nil
        frameMasks = []
        tintedFrames = []
        frameIndex = 0
    }

    func layout() {
        guard let button else { return }
        button.layoutSubtreeIfNeeded()
        guard let imageRect = button.cell?.imageRect(forBounds: button.bounds),
              imageRect.width > 0, imageRect.height > 0 else { return }
        cutoutLayer.frame = imageRect
        runnerLayer.frame = imageRect
    }

    func invalidate() {
        appearanceObservation?.invalidate()
        appearanceObservation = nil
        hide()
        cutoutLayer.removeFromSuperlayer()
        runnerLayer.removeFromSuperlayer()
    }

    private func applyTint(for appearance: NSAppearance?) {
        var color = NSColor.textColor.cgColor
        (appearance ?? NSApp.effectiveAppearance).performAsCurrentDrawingAppearance {
            color = NSColor.textColor.cgColor
        }
        tintedFrames = frameMasks.compactMap { tintedMenuBarFrame($0, color: color) }
        runnerLayer.contents = displayedFrame
    }
}

func tintedMenuBarFrame(_ mask: CGImage, color: CGColor) -> CGImage? {
    let rect = CGRect(x: 0, y: 0, width: mask.width, height: mask.height)
    guard let context = CGContext(
        data: nil,
        width: mask.width,
        height: mask.height,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
    context.setFillColor(color)
    context.fill(rect)
    context.setBlendMode(.destinationIn)
    context.draw(mask, in: rect)
    return context.makeImage()
}
