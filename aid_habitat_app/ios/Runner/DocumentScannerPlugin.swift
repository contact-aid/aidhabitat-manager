import Flutter
import AVFoundation
import UIKit
import VisionKit

// Full-screen host for the native camera. The landscape Flutter workspace and
// the portrait camera never meet directly:
//  - opening: the host (portrait) fades in, UIKit rotates the screen with it,
//    then VisionKit fades in on top once the layout is really portrait;
//  - closing: VisionKit fades out onto the host, the host turns back to the
//    landscape the app came from while the scan is compressed, then fades out
//    onto Flutter, already in landscape. No squeezed or sideways frame.
// VisionKit must be PRESENTED (not embedded) or its controls can be cropped.
final class PortraitDocumentScannerController: UIViewController {
  private let makeScanner: () -> UIViewController
  private let cancel: () -> Void
  private var didAppear = false
  private var scannerPresented = false
  private var presentationScheduled = false
  private var stopped = false
  private var rotationDeadline: DispatchWorkItem?
  private var allowAdaptiveCamera = false

  // Closing phase: the host itself turns back to the workspace orientation.
  private var returning = false
  private var returnMask: UIInterfaceOrientationMask = .landscape
  private var returnWaiter: (() -> Void)?
  private var returnDeadline: DispatchWorkItem?

  private let iconView = UIImageView()
  private let messageLabel = UILabel()
  private let spinner = UIActivityIndicatorView(style: .large)
  private let cancelButton = UIButton(type: .system)

  init(makeScanner: @escaping () -> UIViewController, cancel: @escaping () -> Void) {
    self.makeScanner = makeScanner
    self.cancel = cancel
    super.init(nibName: nil, bundle: nil)
    modalPresentationStyle = .fullScreen
    // A fade hides the hand-over between landscape and portrait layouts.
    modalTransitionStyle = .crossDissolve
  }

  required init?(coder: NSCoder) { fatalError("Use init(makeScanner:cancel:)") }

  override var supportedInterfaceOrientations: UIInterfaceOrientationMask {
    returning ? returnMask : .portrait
  }
  override var preferredInterfaceOrientationForPresentation: UIInterfaceOrientation { .portrait }
  override var shouldAutorotate: Bool { true }
  // Locking during this handoff can retain the old landscape camera geometry.
  // Keep rotation available while the portrait modal and VisionKit settle.
  override var prefersInterfaceOrientationLocked: Bool { false }
  override var preferredStatusBarStyle: UIStatusBarStyle { .lightContent }

  override func viewDidLoad() {
    super.viewDidLoad()
    // Same tone as the camera: the fade in and out stays soft.
    view.backgroundColor = .black

    iconView.image = UIImage(systemName: "doc.viewfinder")
    iconView.tintColor = .white
    iconView.contentMode = .scaleAspectFit
    iconView.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 56, weight: .regular)
    iconView.translatesAutoresizingMaskIntoConstraints = false

    messageLabel.text = "Ouverture du scanner…"
    messageLabel.textColor = .white
    messageLabel.numberOfLines = 0
    messageLabel.textAlignment = .center
    messageLabel.font = .preferredFont(forTextStyle: .title2)
    messageLabel.adjustsFontForContentSizeCategory = true
    messageLabel.translatesAutoresizingMaskIntoConstraints = false

    spinner.color = .white
    spinner.hidesWhenStopped = true
    spinner.translatesAutoresizingMaskIntoConstraints = false

    let stack = UIStackView(arrangedSubviews: [iconView, messageLabel, spinner])
    stack.axis = .vertical
    stack.alignment = .center
    stack.spacing = 20
    stack.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(stack)

    cancelButton.setTitle("Annuler", for: .normal)
    cancelButton.tintColor = .white
    cancelButton.titleLabel?.font = .preferredFont(forTextStyle: .headline)
    cancelButton.addTarget(self, action: #selector(cancelScan), for: .touchUpInside)
    cancelButton.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(cancelButton)

    let guide = view.safeAreaLayoutGuide
    NSLayoutConstraint.activate([
      stack.centerXAnchor.constraint(equalTo: guide.centerXAnchor),
      stack.centerYAnchor.constraint(equalTo: guide.centerYAnchor),
      stack.leadingAnchor.constraint(greaterThanOrEqualTo: guide.leadingAnchor, constant: 24),
      stack.trailingAnchor.constraint(lessThanOrEqualTo: guide.trailingAnchor, constant: -24),
      cancelButton.topAnchor.constraint(equalTo: guide.topAnchor, constant: 12),
      cancelButton.trailingAnchor.constraint(equalTo: guide.trailingAnchor, constant: -24),
      cancelButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
    ])
  }

  @objc private func cancelScan() {
    guard !stopped, !scannerPresented else { return }
    stopped = true
    rotationDeadline?.cancel()
    cancel()
  }

  override func viewDidDisappear(_ animated: Bool) {
    super.viewDidDisappear(animated)
    rotationDeadline?.cancel()
    // Also invalidate a queued presentation when the host is dismissed.
    if !scannerPresented { stopped = true }
  }

  override func viewDidAppear(_ animated: Bool) {
    super.viewDidAppear(animated)
    didAppear = true
    guard !stopped, !returning, !scannerPresented, let scene = view.window?.windowScene else { return }
    // Rotation is a request, not a guarantee (windowed iPadOS can refuse it).
    // Never leave the user waiting for scene metadata to match the view bounds.
    let deadline = DispatchWorkItem { [weak self] in
      self?.allowAdaptiveCamera = true
      self?.presentScannerWhenReady()
    }
    rotationDeadline = deadline
    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: deadline)
    setNeedsUpdateOfSupportedInterfaceOrientations()
    setNeedsUpdateOfPrefersInterfaceOrientationLocked()
    scene.requestGeometryUpdate(.iOS(interfaceOrientations: .portrait)) { [weak self] error in
      NSLog("Rotation portrait du scanner refusée : %@", error as NSError)
      self?.allowAdaptiveCamera = true
      self?.presentScannerWhenReady()
    }
    presentScannerWhenReady()
  }

  override func viewDidLayoutSubviews() {
    super.viewDidLayoutSubviews()
    if returning {
      resolveReturnIfLandscape()
    } else {
      presentScannerWhenReady()
    }
  }

  override func viewWillTransition(to size: CGSize, with coordinator: UIViewControllerTransitionCoordinator) {
    super.viewWillTransition(to: size, with: coordinator)
    coordinator.animate(alongsideTransition: nil) { [weak self] _ in
      guard let self else { return }
      if self.returning {
        self.resolveReturnIfLandscape()
      } else {
        self.presentScannerWhenReady()
      }
    }
  }

  private func presentScannerWhenReady() {
    guard didAppear, !stopped, !returning, !scannerPresented, !presentationScheduled else { return }
    presentationScheduled = true
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      self.presentationScheduled = false
      guard !self.stopped, !self.returning, self.presentedViewController == nil, !self.isBeingDismissed,
        self.view.window != nil else { return }
      // Geometry metadata may lag behind the actual portrait layout. Native
      // modal presentation sizes VisionKit itself, including all its controls.
      guard self.view.bounds.height > self.view.bounds.width || self.allowAdaptiveCamera else { return }
      if let transition = self.transitionCoordinator {
        transition.animate(alongsideTransition: nil) { [weak self] _ in
          self?.presentScannerWhenReady()
        }
        return
      }
      self.rotationDeadline?.cancel()
      self.scannerPresented = true
      if let scene = self.view.window?.windowScene {
        NSLog("Scanner prêt : scène=%ld, vue=%.0fx%.0f, appareil=%ld", scene.effectiveGeometry.interfaceOrientation.rawValue,
          self.view.bounds.width, self.view.bounds.height, UIDevice.current.orientation.rawValue)
      }
      let scanner = self.makeScanner()
      scanner.modalPresentationStyle = .fullScreen
      scanner.modalTransitionStyle = .crossDissolve
      self.present(scanner, animated: true)
    }
  }

  /// Closes the camera onto this host, turns the host back to [mask] and calls
  /// [completion] once the layout is landscape (or after a short deadline, if
  /// iPadOS refuses the rotation). The caller then dismisses the host itself.
  func returnToWorkspace(
    mask: UIInterfaceOrientationMask,
    message: String,
    requestRotation: @escaping () -> Void,
    completion: @escaping () -> Void
  ) {
    stopped = true
    rotationDeadline?.cancel()
    returning = true
    returnMask = mask
    returnWaiter = completion
    if isViewLoaded {
      iconView.isHidden = true
      cancelButton.isHidden = true
      messageLabel.text = message
      spinner.startAnimating()
    }
    let deadline = DispatchWorkItem { [weak self] in self?.resolveReturn() }
    returnDeadline = deadline
    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: deadline)

    let rotate = { [weak self] in
      guard let self else { return }
      self.setNeedsUpdateOfSupportedInterfaceOrientations()
      self.setNeedsUpdateOfPrefersInterfaceOrientationLocked()
      requestRotation()
      self.resolveReturnIfLandscape()
    }
    if presentedViewController != nil {
      dismiss(animated: true, completion: rotate)
    } else {
      rotate()
    }
  }

  private func resolveReturnIfLandscape() {
    guard returning, returnWaiter != nil, presentedViewController == nil,
      transitionCoordinator == nil, view.window != nil,
      view.bounds.width > view.bounds.height else { return }
    resolveReturn()
  }

  private func resolveReturn() {
    returnDeadline?.cancel()
    returnDeadline = nil
    guard let waiter = returnWaiter else { return }
    returnWaiter = nil
    waiter()
  }
}

class DocumentScannerPlugin: NSObject, FlutterPlugin, VNDocumentCameraViewControllerDelegate,
  UIImagePickerControllerDelegate, UINavigationControllerDelegate {
  private static let channelName = "aidhabitat/document_scanner"

  private let channel: FlutterMethodChannel
  private weak var captureController: UIViewController?
  private var pendingResult: FlutterResult?
  private var finishing = false
  // Injectable so restoration can be verified even when windowed iPadOS denies rotation.
  var requestSceneOrientation: (UIWindowScene, UIInterfaceOrientationMask) -> Void = { scene, mask in
    scene.requestGeometryUpdate(.iOS(interfaceOrientations: mask)) { error in
      NSLog("Retour d’orientation après capture refusé : %@", error as NSError)
    }
  }
  private weak var scannerScene: UIWindowScene?
  private var previousScannerOrientation: UIInterfaceOrientation?
  // Keeps VisionKit in portrait while it is on top, whatever the device does.
  private(set) static var scannerOrientationMask: UIInterfaceOrientationMask?

  init(channel: FlutterMethodChannel) {
    self.channel = channel
    super.init()
  }

  static func register(with registrar: FlutterPluginRegistrar) {
    let channel = FlutterMethodChannel(
      name: channelName,
      binaryMessenger: registrar.messenger()
    )
    let instance = DocumentScannerPlugin(channel: channel)
    registrar.addMethodCallDelegate(instance, channel: channel)
  }

  func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "scanDocument":
      presentScanner(result: result)
    case "capturePhoto":
      presentPhotoCamera(result: result)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func presentScanner(result: @escaping FlutterResult) {
    guard pendingResult == nil else {
      result(
        FlutterError(
          code: "busy",
          message: "Un scan de document est déjà en cours.",
          details: nil
        )
      )
      return
    }

    guard VNDocumentCameraViewController.isSupported else {
      result(
        FlutterError(
          code: "unsupported",
          message: "Le scanner de documents n'est pas disponible sur cet iPad.",
          details: nil
        )
      )
      return
    }

    guard let presenter = Self.activePresenter() else {
      result(
        FlutterError(
          code: "no_presenter",
          message: "Impossible d'ouvrir le scanner de documents.",
          details: nil
        )
      )
      return
    }

    pendingResult = result
    authorizeCamera { [weak self] in
      guard let self else { return }
      self.showPortraitCapture(from: presenter) {
        let scanner = VNDocumentCameraViewController()
        scanner.delegate = self
        return scanner
      }
    }
  }

  func showPortraitCapture(from presenter: UIViewController, makeCamera: @escaping () -> UIViewController) {
    guard presenter.viewIfLoaded?.window != nil, !presenter.isBeingDismissed else {
      completePhotoCapture(FlutterError(code: "no_presenter", message: "Impossible d’ouvrir l’appareil photo.", details: nil))
      return
    }
    scannerScene = presenter.view.window?.windowScene
    if #available(iOS 26.0, *) {
      previousScannerOrientation = scannerScene?.effectiveGeometry.interfaceOrientation
    } else {
      previousScannerOrientation = scannerScene?.interfaceOrientation
    }
    // This iPad workflow always returns to the landscape workspace, even if
    // the user entered it while the device was still held in portrait.
    if UIDevice.current.userInterfaceIdiom == .pad,
      previousScannerOrientation?.isLandscape != true {
      previousScannerOrientation = .landscapeRight
    }
    let controller = PortraitDocumentScannerController(makeScanner: {
      // Flutter is landscape-only: an app-wide portrait mask must only exist
      // while a portrait screen is on top, or UIKit finds no common orientation.
      Self.scannerOrientationMask = .portrait
      return makeCamera()
    }, cancel: { [weak self] in
      guard let self, let flutterResult = self.pendingResult else { return }
      self.finish { flutterResult(nil) }
    })
    captureController = controller

    DispatchQueue.main.async {
      presenter.present(controller, animated: true)
    }
  }

  private func presentPhotoCamera(result: @escaping FlutterResult) {
    guard pendingResult == nil else {
      result(FlutterError(code: "busy", message: "Une capture est déjà en cours.", details: nil))
      return
    }
    guard UIImagePickerController.isSourceTypeAvailable(.camera) else {
      result(FlutterError(code: "unsupported", message: "Caméra indisponible.", details: nil))
      return
    }
    pendingResult = result
    authorizeCamera { [weak self] in self?.showPhotoCamera() }
  }

  private func authorizeCamera(_ granted: @escaping () -> Void) {
    switch AVCaptureDevice.authorizationStatus(for: .video) {
    case .authorized:
      granted()
    case .notDetermined:
      AVCaptureDevice.requestAccess(for: .video) { allowed in
        DispatchQueue.main.async {
          if allowed {
            granted()
          } else {
            self.completePhotoCapture(FlutterError(
              code: "camera_access_denied", message: "Accès à la caméra refusé.", details: nil
            ))
          }
        }
      }
    case .restricted, .denied:
      completePhotoCapture(FlutterError(
        code: "camera_access_denied", message: "Accès à la caméra refusé.", details: nil
      ))
    @unknown default:
      completePhotoCapture(FlutterError(
        code: "camera_access_restricted", message: "Caméra indisponible.", details: nil
      ))
    }
  }

  private func showPhotoCamera() {
    guard let presenter = Self.activePresenter(), presenter.viewIfLoaded?.window != nil else {
      completePhotoCapture(FlutterError(
        code: "no_presenter", message: "Impossible d'ouvrir l'appareil photo.", details: nil
      ))
      return
    }
    showPortraitCapture(from: presenter) {
      let controller = UIImagePickerController()
      controller.sourceType = .camera
      controller.mediaTypes = ["public.image"]
      controller.allowsEditing = false
      controller.delegate = self
      return controller
    }
  }

  private func completePhotoCapture(_ value: Any?) {
    let flutterResult = pendingResult
    finish {
      self.pendingResult = nil
      flutterResult?(value)
    }
  }

  func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
    completePhotoCapture(nil)
  }

  func imagePickerController(
    _ picker: UIImagePickerController,
    didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]
  ) {
    guard let image = info[.originalImage] as? UIImage else {
      completePhotoCapture(FlutterError(
        code: "capture_failed", message: "Photo illisible.", details: nil
      ))
      return
    }
    let flutterResult = pendingResult
    // Encoding runs off the main thread while the screen turns back.
    finish(message: "Enregistrement de la photo…", preparing: { done in
      DispatchQueue.global(qos: .userInitiated).async {
        done(Self.writeUprightPhoto(image))
      }
    }) { value in
      flutterResult?(value)
    }
  }

  private static func writeUprightPhoto(_ image: UIImage) -> Any {
    do {
      // UIImage.draw applies the camera orientation before saving, so portrait
      // remains portrait even in viewers that ignore EXIF orientation metadata.
      let ratio = min(1, 1600 / image.size.width)
      let bounds = CGRect(origin: .zero, size: CGSize(
        width: image.size.width * ratio, height: image.size.height * ratio
      ))
      let format = UIGraphicsImageRendererFormat()
      format.scale = 1
      format.opaque = true
      let upright = UIGraphicsImageRenderer(size: bounds.size, format: format).image { _ in
        image.draw(in: bounds)
      }
      guard let data = upright.jpegData(compressionQuality: 0.8) else {
        throw NSError(domain: "DocumentCapture", code: 1,
          userInfo: [NSLocalizedDescriptionKey: "Impossible d'enregistrer la photo."])
      }
      let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("photo-\(UUID().uuidString).jpg")
      try data.write(to: url, options: [.atomic, .completeFileProtection])
      return url.path
    } catch {
      return FlutterError(code: "photo_write_failed", message: error.localizedDescription, details: nil)
    }
  }

  private static func activePresenter() -> UIViewController? {
    let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
    let activeScene = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first
    let root =
      activeScene?.windows.first(where: { $0.isKeyWindow })?.rootViewController
      ?? activeScene?.windows.first?.rootViewController
    return topMostViewController(from: root)
  }

  private static func topMostViewController(from root: UIViewController?) -> UIViewController? {
    var current = root
    while let presented = current?.presentedViewController {
      current = presented
    }
    return current
  }

  /// Closes the capture without extra work (cancel, error, photo already saved).
  func finish(result: @escaping () -> Void) {
    finish(message: "Retour à l’application…", preparing: { done in done(nil) }) { _ in result() }
  }

  /// Closes the capture in three soft steps: the camera fades out onto the
  /// portrait host, the host turns back to the workspace orientation while
  /// [work] runs (scan compression), then the host fades out onto Flutter,
  /// which is already in landscape. [deliver] receives what [work] produced.
  func finish(
    message: String,
    preparing work: @escaping (@escaping (Any?) -> Void) -> Void,
    deliver: @escaping (Any?) -> Void
  ) {
    guard !finishing else { return }
    finishing = true
    let controller = captureController
    captureController = nil
    let scene = scannerScene
    let previousOrientation = previousScannerOrientation
    scannerScene = nil
    previousScannerOrientation = nil
    // Lift the app-wide portrait mask first: from now on the host alone
    // decides, and it is about to ask for the workspace orientation.
    Self.scannerOrientationMask = nil
    let mask = Self.workspaceMask(for: previousOrientation)

    var output: Any?
    let group = DispatchGroup()
    group.enter()
    group.enter()
    work { value in
      DispatchQueue.main.async {
        output = value
        group.leave()
      }
    }
    let requestRotation = { [weak self] in
      guard let self, let scene else { return }
      self.requestSceneOrientation(scene, mask)
    }
    if let host = controller as? PortraitDocumentScannerController, host.presentingViewController != nil {
      host.returnToWorkspace(mask: mask, message: message, requestRotation: requestRotation) {
        group.leave()
      }
    } else {
      requestRotation()
      group.leave()
    }

    group.notify(queue: .main) {
      let presenter = controller?.presentingViewController
      let complete = {
        self.pendingResult = nil
        self.finishing = false
        presenter?.setNeedsUpdateOfSupportedInterfaceOrientations()
        presenter?.setNeedsUpdateOfPrefersInterfaceOrientationLocked()
        // Second request, from Flutter itself: harmless when already landscape,
        // and recovers the workspace if iPadOS ignored the host's request.
        requestRotation()
        deliver(output)
      }
      if let presenter {
        // Dismiss from BELOW the host so UIKit removes the host and anything
        // it still presents, rather than only the top controller.
        presenter.dismiss(animated: true, completion: complete)
      } else if let controller {
        controller.dismiss(animated: true, completion: complete)
      } else {
        complete()
      }
    }
  }

  private static func workspaceMask(for orientation: UIInterfaceOrientation?) -> UIInterfaceOrientationMask {
    switch orientation {
    case .landscapeLeft: return .landscapeLeft
    case .landscapeRight: return .landscapeRight
    case .portrait: return .portrait
    case .portraitUpsideDown: return .portraitUpsideDown
    default: return .landscape
    }
  }

  func documentCameraViewControllerDidCancel(_ controller: VNDocumentCameraViewController) {
    let flutterResult = pendingResult
    finish {
      flutterResult?(
        FlutterError(
          code: "cancelled",
          message: "Scan annulé.",
          details: nil
        )
      )
    }
  }

  func documentCameraViewController(
    _ controller: VNDocumentCameraViewController,
    didFailWithError error: Error
  ) {
    let flutterResult = pendingResult
    finish {
      flutterResult?(
        FlutterError(
          code: "scan_failed",
          message: error.localizedDescription,
          details: nil
        )
      )
    }
  }

  func documentCameraViewController(
    _ controller: VNDocumentCameraViewController,
    didFinishWith scan: VNDocumentCameraScan
  ) {
    let flutterResult = pendingResult
    guard scan.pageCount > 0 else {
      finish {
        flutterResult?(FlutterError(code: "empty_scan", message: "Aucune page détectée.", details: nil))
      }
      return
    }
    let pageCount = scan.pageCount
    // Compression runs off the main thread while the screen turns back to
    // landscape: the user sees one short "saving" step, not a frozen app.
    finish(message: "Compression du document…", preparing: { done in
      DispatchQueue.global(qos: .userInitiated).async {
        do {
          let url = try ScanPdfCompressor.write(
            pageCount: pageCount,
            page: { scan.imageOfPage(at: $0) }
          )
          done([
            "path": url.path,
            "fileName": url.lastPathComponent,
            "mimeType": "application/pdf",
            "pageCount": pageCount,
          ])
        } catch {
          done(FlutterError(code: "pdf_write_failed", message: error.localizedDescription, details: nil))
        }
      }
    }) { value in
      flutterResult?(value)
    }
  }
}

/// Turns VisionKit pages (full camera resolution, several MB each) into a light
/// PDF that stays readable: each page is reduced to about 200 dpi on A4 and
/// stored as JPEG. The JPEG data is embedded as is in the PDF (no re-encoding),
/// and pages get a real paper size so viewers open them at a normal zoom.
enum ScanPdfCompressor {
  /// Longest side of a page, in pixels. 2200 px ≈ 190 dpi on an A4 page:
  /// small print, signatures and stamps stay sharp.
  static let maxPixelSide: CGFloat = 2200
  /// JPEG quality. 0.6 keeps text edges clean and removes most of the weight.
  static let jpegQuality: CGFloat = 0.6
  /// A4 short side in PDF points (1/72 inch).
  static let a4ShortSidePoints: CGFloat = 595

  static func write(pageCount: Int, page: (Int) -> UIImage) throws -> URL {
    let timestamp = Int(Date().timeIntervalSince1970)
    let url = FileManager.default.temporaryDirectory
      .appendingPathComponent("scan_document_\(timestamp).pdf")
    if FileManager.default.fileExists(atPath: url.path) {
      try FileManager.default.removeItem(at: url)
    }
    let renderer = UIGraphicsPDFRenderer(bounds: CGRect(x: 0, y: 0, width: 595, height: 842))
    var failure: Error?
    try renderer.writePDF(to: url) { context in
      for index in 0 ..< pageCount {
        autoreleasepool {
          guard failure == nil else { return }
          do {
            let jpeg = try compressedJpeg(page(index))
            guard let provider = CGDataProvider(data: jpeg as CFData),
              let cgImage = CGImage(
                jpegDataProviderSource: provider, decode: nil,
                shouldInterpolate: true, intent: .defaultIntent
              ) else {
              throw scanError("Page \(index + 1) illisible après compression.")
            }
            let pixels = CGSize(width: cgImage.width, height: cgImage.height)
            let bounds = CGRect(origin: .zero, size: pageSize(forPixels: pixels))
            context.beginPage(withBounds: bounds, pageInfo: [:])
            // A JPEG-backed CGImage is passed through to the PDF untouched.
            UIImage(cgImage: cgImage).draw(in: bounds)
          } catch {
            failure = error
          }
        }
      }
    }
    if let failure { throw failure }
    let bytes = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.intValue ?? 0
    NSLog("Scan compressé : %ld page(s), %ld Ko", pageCount, bytes / 1024)
    return url
  }

  /// Downscales (never upscales) and encodes as JPEG, with the camera
  /// orientation baked in so every viewer shows the page upright.
  static func compressedJpeg(_ image: UIImage) throws -> Data {
    let size = image.size
    guard size.width > 0, size.height > 0 else { throw scanError("Page vide.") }
    let ratio = min(1, maxPixelSide / max(size.width * image.scale, size.height * image.scale))
    let target = CGSize(
      width: (size.width * image.scale * ratio).rounded(),
      height: (size.height * image.scale * ratio).rounded()
    )
    let format = UIGraphicsImageRendererFormat()
    format.scale = 1
    format.opaque = true
    let resized = UIGraphicsImageRenderer(size: target, format: format).image { _ in
      image.draw(in: CGRect(origin: .zero, size: target))
    }
    guard let data = resized.jpegData(compressionQuality: jpegQuality) else {
      throw scanError("Impossible de compresser la page.")
    }
    return data
  }

  /// Page size in points: the short side is A4 (21 cm), the long side follows
  /// the scanned sheet's proportions (receipts, letters, landscape forms…).
  static func pageSize(forPixels pixels: CGSize) -> CGSize {
    let shortSide = max(1, min(pixels.width, pixels.height))
    let scale = a4ShortSidePoints / shortSide
    return CGSize(width: (pixels.width * scale).rounded(), height: (pixels.height * scale).rounded())
  }

  private static func scanError(_ message: String) -> NSError {
    NSError(domain: "DocumentScan", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
  }
}
