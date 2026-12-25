import Testing
@testable import AutoNoteCore

@Suite struct WindowTrailTests {
    @Test func theDetailNamesTheMeetingByItsIDOnly() {
        #expect(WindowTrail.detail("processing", meeting: "20261225-1015-7a4f") == "processing 20261225-1015-7a4f")
        #expect(WindowTrail.detail("empty") == "empty")
    }

    @Test func theWindowLineHasItsSizeAndScreen() {
        let line = WindowTrail.window(width: 1200, height: 800, screenIndex: 0, screens: 2,
                                      screen: .init(width: 1512, height: 982, scale: 2))
        #expect(line == "1200x800 on screen 1 of 2 (1512x982 @2x)")
    }

    @Test func aWindowWithoutAScreenSaysSo() {
        #expect(WindowTrail.window(width: 900, height: 572, screenIndex: nil, screens: 1, screen: nil) == "900x572 off screen")
    }

    @Test func fractionsKeepOneDecimal() {
        #expect(WindowTrail.window(width: 1199.5, height: 800, screenIndex: 1, screens: 2,
                                   screen: .init(width: 1710, height: 1112, scale: 1.5))
            == "1199.5x800 on screen 2 of 2 (1710x1112 @1.5x)")
    }

    @Test func theScreensAreCountedAndListed() {
        #expect(WindowTrail.screens([.init(width: 1512, height: 982, scale: 2), .init(width: 2560, height: 1440, scale: 1)])
            == "2 screens: 1512x982 @2x, 2560x1440 @1x")
        #expect(WindowTrail.screens([.init(width: 1512, height: 982, scale: 2)]) == "1 screen: 1512x982 @2x")
        #expect(WindowTrail.screens([.init(width: 1512, height: 982, scale: 2, asleep: true)])
                == "1 screen: 1512x982 @2x asleep")
        #expect(WindowTrail.screens([]) == "no screens")
    }

    @Test func theSummaryHasTheLastDetailAndWindow() {
        let trail = WindowTrail()
        #expect(trail.summary == "detail: none; window: not open")
        trail.setDetail("processing 20261225-1015-7a4f")
        trail.setWindow("1200x800 off screen")
        #expect(trail.summary == "detail: processing 20261225-1015-7a4f; window: 1200x800 off screen")
    }
}
