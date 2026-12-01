import AppKit
import AVFoundation
import CoreVideo
import Testing

struct AppearanceTransitionTests {
    @MainActor
    @Test
    func `held frame covers the display layer synchronously and fades on that cover`() throws {
        let bounds = CGRect(x: 0, y: 0, width: 32, height: 32)
        let window = NSWindow(contentRect: bounds, styleMask: .borderless, backing: .buffered, defer: false)
        defer { withExtendedLifetime(window) {} }
        let view = try #require(window.contentView)
        view.wantsLayer = true
        let parent = try #require(view.layer)
        let display = AVSampleBufferDisplayLayer()
        display.frame = bounds
        parent.addSublayer(display)
        let transition = AppearanceTransition()
        var pixels: CVPixelBuffer?
        let attributes = [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary
        let status = CVPixelBufferCreate(nil, 32, 32, kCVPixelFormatType_32BGRA, attributes, &pixels)
        #expect(status == kCVReturnSuccess)

        transition.begin(on: display, pixels: pixels)
        let cover = try #require(parent.sublayers?.last)
        #expect(parent.sublayers == [display, cover])
        #expect(cover.sublayers?.first?.contents as AnyObject? === pixels)
        #expect(cover.opacity == 1)

        transition.reveal(on: .main)
        #expect(cover.opacity == 0)
        if !AppearanceTransition.reduceMotion {
            let spring = try #require(cover.animation(forKey: "appearanceOpacity") as? CASpringAnimation)
            #expect(spring.keyPath == "opacity")
            #expect(spring.duration > 0)
        }

        transition.begin(on: display, pixels: pixels)
        #expect(cover.superlayer == nil)
        #expect(parent.sublayers?.count == 2)
        transition.cancel()
        #expect(parent.sublayers == [display])
    }
}
