import XCTest
@testable import Osmium

final class WalletCropMathTests: XCTestCase {
    private let viewport = CGSize(width: 1536, height: 969)

    func testZoomOneVisibleRectIsCenteredAspectFill() {
        // Square image in card viewport: full width, cropped height.
        let image = CGSize(width: 1000, height: 1000)
        let rect = WalletCropMath.visibleRect(
            image: image, viewport: viewport, zoom: 1, offset: .zero)
        XCTAssertEqual(rect.width, 1000, accuracy: 0.001)
        XCTAssertEqual(rect.height, 1000 * 969 / 1536, accuracy: 0.001)
        XCTAssertEqual(rect.origin.x, 0, accuracy: 0.001)
        XCTAssertEqual(
            rect.origin.y, (1000 - rect.height) / 2, accuracy: 0.001)
    }

    func testPanClampsToImageEdges() {
        let image = CGSize(width: 2000, height: 1000)
        let clamped = WalletCropMath.clampedOffset(
            CGSize(width: 99999, height: -99999),
            image: image, viewport: viewport, zoom: 1)
        let rect = WalletCropMath.visibleRect(
            image: image, viewport: viewport, zoom: 1, offset: clamped)
        XCTAssertGreaterThanOrEqual(rect.origin.x, -0.001)
        XCTAssertLessThanOrEqual(rect.maxX, image.width + 0.001)
        XCTAssertGreaterThanOrEqual(rect.origin.y, -0.001)
        XCTAssertLessThanOrEqual(rect.maxY, image.height + 0.001)
    }

    func testAnchoredZoomKeepsAnchorPointFixed() {
        let offset = CGSize(width: 40, height: -20)
        let anchor = CGPoint(x: 100, y: 50)
        let next = WalletCropMath.anchoredOffset(
            offset, anchor: anchor, oldZoom: 1, newZoom: 2)
        // Point under anchor: anchor - offset scales by ratio.
        XCTAssertEqual(anchor.x - next.width,
                       (anchor.x - offset.width) * 2, accuracy: 0.001)
        XCTAssertEqual(anchor.y - next.height,
                       (anchor.y - offset.height) * 2, accuracy: 0.001)
    }

    func testZoomFiveShrinksVisibleRect() {
        let image = CGSize(width: 3000, height: 3000)
        let one = WalletCropMath.visibleRect(
            image: image, viewport: viewport, zoom: 1, offset: .zero)
        let five = WalletCropMath.visibleRect(
            image: image, viewport: viewport, zoom: 5, offset: .zero)
        XCTAssertEqual(five.width, one.width / 5, accuracy: 0.001)
        XCTAssertEqual(five.height, one.height / 5, accuracy: 0.001)
    }
}
