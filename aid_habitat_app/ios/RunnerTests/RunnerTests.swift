import Flutter
import UIKit
import XCTest
@testable import Runner

@MainActor
class RunnerTests: XCTestCase {
  private var window: UIWindow!

  override func setUp() {
    super.setUp()
    let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first!
    window = UIWindow(windowScene: scene)
    window.rootViewController = UIViewController()
    window.makeKeyAndVisible()
  }

  override func tearDown() {
    window.rootViewController?.dismiss(animated: false)
    window.isHidden = true
    window.rootViewController = nil
    window = nil
    super.tearDown()
  }

  private func settle(_ seconds: TimeInterval = 0.15) async {
    try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
  }

  func testPortraitLayoutOpensCameraOnce() async {
    var creations = 0
    let camera = UIViewController()
    let host = PortraitDocumentScannerController(makeScanner: {
      creations += 1
      return camera
    }, cancel: { XCTFail("Unexpected cancellation") })
    window.rootViewController = host
    await settle()
    // Use the rendered layout, even if scene orientation metadata differs.
    host.view.bounds = CGRect(x: 0, y: 0, width: 834, height: 1194)
    host.viewDidLayoutSubviews()
    await settle(0.8)
    XCTAssertTrue(host.presentedViewController === camera)
    XCTAssertEqual(camera.modalPresentationStyle, .fullScreen)
    host.viewDidLayoutSubviews()
    await settle()
    XCTAssertEqual(creations, 1)
    XCTAssertEqual(host.supportedInterfaceOrientations, .all)
    XCTAssertFalse(host.prefersInterfaceOrientationLocked)
  }

  func testAnimatedModalOpensAfterPresentationTransition() async {
    let camera = UIViewController()
    let host = PortraitDocumentScannerController(makeScanner: { camera }, cancel: {})
    window.rootViewController!.present(host, animated: true)
    await settle(3)
    XCTAssertTrue(host.presentedViewController === camera)
  }

  func testLandscapeHoldOpensCameraWithoutForcingPortrait() async {
    var creations = 0
    let camera = UIViewController()
    let host = PortraitDocumentScannerController(makeScanner: {
      creations += 1
      return camera
    }, cancel: {})
    // iPad held flat: the camera opens in landscape instead of waiting for portrait.
    window.frame = CGRect(x: 0, y: 0, width: 1194, height: 834)
    window.rootViewController = host
    host.view.frame = window.bounds
    await settle(3)
    XCTAssertTrue(host.presentedViewController === camera)
    XCTAssertEqual(creations, 1)
  }

  func testClosingCaptureRequestsLandscapeAndCompletesOnce() async {
    let messenger = SilentMessenger()
    let plugin = DocumentScannerPlugin(channel: FlutterMethodChannel(name: "scanner-regression", binaryMessenger: messenger))
    var requestedOrientation: UIInterfaceOrientationMask?
    plugin.requestSceneOrientation = { _, mask in requestedOrientation = mask }
    plugin.showPortraitCapture(from: window.rootViewController!) { UIViewController() }
    await settle(3)
    XCTAssertEqual(DocumentScannerPlugin.scannerOrientationMask, .all)
    XCTAssertNotNil(window.rootViewController!.presentedViewController)
    var completions = 0
    plugin.finish { completions += 1 }
    plugin.finish { completions += 1 }
    // Lifted before the dismissal, so landscape-only Flutter never meets it.
    XCTAssertNil(DocumentScannerPlugin.scannerOrientationMask)
    // Camera fade-out, host rotation (or its 1.5 s deadline), host fade-out.
    await settle(3.5)
    XCTAssertNil(window.rootViewController!.presentedViewController)
    XCTAssertNil(DocumentScannerPlugin.scannerOrientationMask)
    XCTAssertEqual(completions, 1)
    XCTAssertNotNil(requestedOrientation)
    XCTAssertTrue(requestedOrientation.map { !$0.intersection(.landscape).isEmpty } ?? false)
  }

  func testScanPagesAreCompressedToReadableA4() throws {
    // A 12 MP camera page, the size VisionKit hands over.
    let format = UIGraphicsImageRendererFormat()
    format.scale = 1
    let page = UIGraphicsImageRenderer(size: CGSize(width: 3024, height: 4032), format: format).image { context in
      UIColor.white.setFill()
      context.fill(CGRect(x: 0, y: 0, width: 3024, height: 4032))
      for line in 0 ..< 80 {
        UIColor(white: CGFloat(line % 7) / 10, alpha: 1).setFill()
        context.fill(CGRect(x: 200, y: 200 + line * 45, width: 2600 - line * 13, height: 18))
      }
    }
    let jpeg = try ScanPdfCompressor.compressedJpeg(page)
    let reduced = try XCTUnwrap(UIImage(data: jpeg))
    XCTAssertEqual(max(reduced.size.width, reduced.size.height), ScanPdfCompressor.maxPixelSide)
    XCTAssertEqual(ScanPdfCompressor.pageSize(forPixels: reduced.size).width, 595)

    let url = try ScanPdfCompressor.write(pageCount: 3) { _ in page }
    defer { try? FileManager.default.removeItem(at: url) }
    let bytes = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)
    XCTAssertLessThan(bytes.intValue, 3 * 1_000_000)
    let document = try XCTUnwrap(CGPDFDocument(url as CFURL))
    XCTAssertEqual(document.numberOfPages, 3)
    let box = try XCTUnwrap(document.page(at: 1)).getBoxRect(.mediaBox)
    XCTAssertEqual(box.width, 595)
    XCTAssertEqual(box.height, 793)
  }

  func testImmediateCancellationPreventsDelayedCamera() async {
    var creations = 0
    var cancellations = 0
    let host = PortraitDocumentScannerController(makeScanner: {
      creations += 1
      return UIViewController()
    }, cancel: { cancellations += 1 })
    window.rootViewController = host
    host.loadViewIfNeeded()
    let button = host.view.subviews.compactMap { $0 as? UIButton }.first!
    button.sendActions(for: .touchUpInside)
    button.sendActions(for: .touchUpInside)
    await settle(2.5)
    XCTAssertEqual(cancellations, 1)
    XCTAssertEqual(creations, 0)
    XCTAssertNil(host.presentedViewController)
  }

  func testDismissalPreventsQueuedCamera() async {
    var creations = 0
    let host = PortraitDocumentScannerController(makeScanner: {
      creations += 1
      return UIViewController()
    }, cancel: {})
    window.rootViewController = host
    window.rootViewController = UIViewController()
    await settle(2.5)
    XCTAssertEqual(creations, 0)
  }
}

private class SilentMessenger: NSObject, FlutterBinaryMessenger {
  func send(onChannel channel: String, message: Data?) {}
  func send(onChannel channel: String, message: Data?, binaryReply callback: FlutterBinaryReply?) {}
  func setMessageHandlerOnChannel(_ channel: String, binaryMessageHandler handler: FlutterBinaryMessageHandler?) -> FlutterBinaryMessengerConnection { 0 }
  func cleanUpConnection(_ connection: FlutterBinaryMessengerConnection) {}
}
