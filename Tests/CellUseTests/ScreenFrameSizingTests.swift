import Testing
@testable import CellUse

@Test func streamCanvasPreservesShortEdgeAndEvenDimensionsInPortraitAndLandscape() {
    let portrait = ScreenFrameSizing.streamCanvas(pixelWidth: 1206, pixelHeight: 2622)
    #expect(portrait == .init(width: 720, height: 1566))

    let landscape = ScreenFrameSizing.streamCanvas(pixelWidth: 2622, pixelHeight: 1206)
    #expect(landscape == .init(width: 1566, height: 720))

    let ultraWide = ScreenFrameSizing.streamCanvas(pixelWidth: 4000, pixelHeight: 1000)
    #expect(ultraWide == .init(width: 1920, height: 480))
    #expect(ultraWide.width % 2 == 0 && ultraWide.height % 2 == 0)

    let oddCap = ScreenFrameSizing.streamCanvas(pixelWidth: 4000, pixelHeight: 1000, shortEdge: 721, maxLongEdge: 1919)
    #expect(oddCap == .init(width: 1918, height: 480))
    #expect(oddCap.width <= 1919 && oddCap.width % 2 == 0 && oddCap.height % 2 == 0)

    let invalid = ScreenFrameSizing.streamCanvas(pixelWidth: 0, pixelHeight: 1000)
    #expect(invalid == .init(width: 720, height: 1560))
}

@Test func screenshotSizingKeepsLandscapeCrispByDefaultAndHonorsExplicitMaxWidth() {
    #expect(ScreenFrameSizing.screenshot(pixelWidth: 1206, pixelHeight: 2622, explicitMaxWidth: nil)
        == .init(width: 720, height: 1565))
    #expect(ScreenFrameSizing.screenshot(pixelWidth: 2622, pixelHeight: 1206, explicitMaxWidth: nil)
        == .init(width: 1565, height: 720))
    #expect(ScreenFrameSizing.screenshot(pixelWidth: 640, pixelHeight: 480, explicitMaxWidth: nil)
        == .init(width: 640, height: 480))
    #expect(ScreenFrameSizing.screenshot(pixelWidth: 3000, pixelHeight: 800, explicitMaxWidth: nil)
        == .init(width: 1920, height: 512))
    #expect(ScreenFrameSizing.screenshot(pixelWidth: 2622, pixelHeight: 1206, explicitMaxWidth: 1000)
        == .init(width: 1000, height: 460))
    #expect(ScreenFrameSizing.screenshot(pixelWidth: 800, pixelHeight: 400, explicitMaxWidth: 1200)
        == .init(width: 800, height: 400))
    #expect(ScreenFrameSizing.screenshot(pixelWidth: 0, pixelHeight: 100, explicitMaxWidth: nil) == nil)
}
