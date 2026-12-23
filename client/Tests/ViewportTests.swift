import XCTest
@testable import MacRemote

final class ViewportTests: XCTestCase {
    /// iPhone 13 Pro Max portrait safe area (428 x 845) showing 1920 x 1080.
    private let phone = CGSize(width: 428, height: 845)
    private let monitor = CGSize(width: 1920, height: 1080)

    func testFillHeightScaleOnPhone() {
        let v = Viewport(viewSize: phone, contentSize: monitor, fit: .fill)
        XCTAssertEqual(v.baseScale, 845.0 / 1080.0, accuracy: 0.0001)   // about 0.7824 pt per px
        XCTAssertEqual(v.drawnSize.height, 845, accuracy: 0.5)
        XCTAssertGreaterThan(v.drawnSize.width, phone.width)
    }

    func testFillNeverCropsTopOrBottomInLandscape() {
        // iPhone landscape (inside the safe area) and the iPad mini strip layout.
        for view in [CGSize(width: 832, height: 407), CGSize(width: 1133, height: 620)] {
            let v = Viewport(viewSize: view, contentSize: monitor, fit: .fill)
            XCTAssertEqual(v.drawnSize.height, view.height, accuracy: 0.5)
            XCTAssertEqual(v.visibleRect.minY, 0, accuracy: 0.001)
            XCTAssertEqual(v.visibleRect.maxY, 1, accuracy: 0.001, "the taskbar row is on screen")
        }
        XCTAssertEqual(Viewport(viewSize: CGSize(width: 1133, height: 620), contentSize: monitor, fit: .fill).baseScale,
                       620.0 / 1080.0, accuracy: 0.0001)   // 0.574 pt/px, as designed
    }

    func testFitShowsTheWholePCOnIPadMiniBothWays() {
        // iPad mini (A20 Pro): 744 x 1133 pt portrait; landscape between the rails.
        for view in [CGSize(width: 744, height: 1133), CGSize(width: 1133 - 144, height: 744)] {
            let v = Viewport(viewSize: view, contentSize: monitor, fit: .fit)
            XCTAssertEqual(v.visibleRect.minX, 0, accuracy: 0.001)
            XCTAssertEqual(v.visibleRect.maxX, 1, accuracy: 0.001, "left and right edges are on screen")
            XCTAssertEqual(v.visibleRect.height, 1, accuracy: 0.001)
            XCTAssertLessThanOrEqual(v.drawnSize.width, view.width + 0.5)
            XCTAssertLessThanOrEqual(v.drawnSize.height, view.height + 0.5)
        }
        // Pinch still zooms in from Fit.
        var z = Viewport(viewSize: CGSize(width: 744, height: 1133), contentSize: monitor, fit: .fit)
        z.zoom(by: 2, around: CGPoint(x: 372, y: 566))
        XCTAssertEqual(z.zoom, 2, accuracy: 0.001)
        XCTAssertLessThan(z.visibleRect.width, 0.6)
    }

    func testFitShowsTheWholeMonitor() {
        let v = Viewport(viewSize: phone, contentSize: monitor, fit: .fit)
        XCTAssertEqual(v.baseScale, 428.0 / 1920.0, accuracy: 0.0001)
        XCTAssertEqual(v.visibleRect.width, 1, accuracy: 0.001)
        XCTAssertEqual(v.visibleRect.height, 1, accuracy: 0.001)
    }

    func testMappingRoundTrip() {
        var v = Viewport(viewSize: phone, contentSize: monitor, fit: .fill)
        v.zoom = 2.5
        v.center = CGPoint(x: 0.3, y: 0.6)
        v.clamp()
        for n in [CGPoint(x: 0.3, y: 0.6), CGPoint(x: 0.25, y: 0.55), CGPoint(x: 0.35, y: 0.62)] {
            let back = v.normalized(v.viewPoint(n))
            XCTAssertEqual(back.x, n.x, accuracy: 0.0001)
            XCTAssertEqual(back.y, n.y, accuracy: 0.0001)
        }
    }

    func testZoomIsClamped() {
        var v = Viewport(viewSize: phone, contentSize: monitor)
        v.zoom = 50
        XCTAssertEqual(v.zoom, Viewport.maxZoom)
        v.zoom = 0.2
        XCTAssertEqual(v.zoom, 1)
    }

    func testClampKeepsThePictureCoveringTheView() {
        var v = Viewport(viewSize: phone, contentSize: monitor, fit: .fill)
        v.center = CGPoint(x: -3, y: 9)
        v.clamp()
        let r = v.contentRect
        XCTAssertLessThanOrEqual(r.minX, 0.001)
        XCTAssertGreaterThanOrEqual(r.maxX, phone.width - 0.001)
        XCTAssertEqual(r.minY, 0, accuracy: 0.5)
    }

    func testFollowBringsTheCursorIntoView() {
        var v = Viewport(viewSize: phone, contentSize: monitor, fit: .fill)
        v.center = CGPoint(x: 0.5, y: 0.5)
        let cursor = CGPoint(x: 0.95, y: 0.5)
        XCTAssertTrue(v.follow(cursor))
        let p = v.viewPoint(cursor)
        XCTAssertGreaterThanOrEqual(p.x, 0)
        XCTAssertLessThanOrEqual(p.x, phone.width)
    }

    func testOccludedBottomLetsThePictureRise() {
        var v = Viewport(viewSize: phone, contentSize: monitor, fit: .fill)
        v.occludedBottom = 400
        let cursor = CGPoint(x: 0.5, y: 0.97)   // a line near the taskbar
        v.follow(cursor)
        XCTAssertLessThanOrEqual(v.viewPoint(cursor).y, phone.height - 400)
    }
}
