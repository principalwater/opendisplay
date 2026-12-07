import CoreGraphics
import XCTest

final class VirtualDisplayPhysicalSizeTests: XCTestCase {
    func testPhysicalSizeFollowsOrientationAndClearsMinimumArea() {
        let landscape = VirtualDisplay.physicalSizeInMillimeters(pointsWide: 1194, pointsHigh: 834)
        let portrait = VirtualDisplay.physicalSizeInMillimeters(pointsWide: 834, pointsHigh: 1194)

        XCTAssertGreaterThan(landscape.width, landscape.height)
        XCTAssertGreaterThan(portrait.height, portrait.width)
        for size in [landscape, portrait] {
            XCTAssertGreaterThanOrEqual(size.width * size.height, 19_000)
        }
    }

    func testPortraitWidthIsHonouredAndKeepsA1052PixelDisplayHiDPI() {
        let pointsWide = 526
        let size = VirtualDisplay.physicalSizeInMillimeters(pointsWide: pointsWide, pointsHigh: 1138)
        XCTAssertGreaterThanOrEqual(size.width, 170)
        XCTAssertGreaterThanOrEqual(CGFloat(pointsWide * 2) / (size.width / 25.4), 150)
    }
}
