import Flutter
import AVFoundation
import PDFKit
import UIKit

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  private let fileProtectionChannelName = "aidhabitat/file_protection"
  private let pdfRotationChannelName = "aidhabitat/pdf_rotation"

  // iPadOS 27 impose le cycle de vie UIScene : sans lui, UIKit tue l'app
  // au lancement (crash du 27/11/2026, build 116). Le moteur Flutter est
  // désormais créé par la scène (FlutterSceneDelegate + storyboard Main) ;
  // les plugins s'enregistrent donc ici, une fois ce moteur initialisé, et
  // non plus dans didFinishLaunching (le moteur n'y existe pas encore).
  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    let registry = engineBridge.pluginRegistry
    GeneratedPluginRegistrant.register(with: registry)
    if let registrar = registry.registrar(forPlugin: "VisitRecorder") {
      VisitRecorder.register(with: registrar)
    }
    if let pencilRegistrar = registry.registrar(forPlugin: "PencilDoubleTapPlugin") {
      PencilDoubleTapPlugin.register(with: pencilRegistrar)
    }
    if let scannerRegistrar = registry.registrar(forPlugin: "DocumentScannerPlugin") {
      DocumentScannerPlugin.register(with: scannerRegistrar)
    }
    if let registrar = registry.registrar(forPlugin: "PdfRotationChannel") {
      let channel = FlutterMethodChannel(
        name: pdfRotationChannelName,
        binaryMessenger: registrar.messenger()
      )
      channel.setMethodCallHandler(handlePdfRotationCall)
    }
    if let registrar = registry.registrar(forPlugin: "LocalFileProtectionChannel") {
      let channel = FlutterMethodChannel(
        name: fileProtectionChannelName,
        binaryMessenger: registrar.messenger()
      )
      channel.setMethodCallHandler(handleFileProtectionCall)
    }
  }

  override func application(
    _ application: UIApplication,
    supportedInterfaceOrientationsFor window: UIWindow?
  ) -> UIInterfaceOrientationMask {
    DocumentScannerPlugin.scannerOrientationMask
      ?? super.application(application, supportedInterfaceOrientationsFor: window)
  }

  private func handlePdfRotationCall(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    if ["readPdfInk", "writePdfInk", "renderPdfInkPreview"].contains(call.method) {
      guard let args = call.arguments as? [String: Any],
            let source = args["sourcePath"] as? String else {
        result(FlutterError(code: "invalid_args", message: "PDF manquant.", details: nil))
        return
      }
      DispatchQueue.global(qos: .userInitiated).async {
        do {
          let value: Any
          switch call.method {
          case "readPdfInk":
            value = try PdfInkEditor.read(source)
          case "writePdfInk":
            guard let pages = args["pages"] as? [String: Any] else {
              throw PdfInkEditor.failure("Traits manquants.")
            }
            value = try PdfInkEditor.write(source, pages: pages, quarterTurns: args["quarterTurns"] as? Int ?? 0)
          default:
            value = try PdfInkEditor.render(source, pageNumber: args["page"] as? Int ?? 1,
              width: args["width"] as? Double ?? 800, omitManagedInk: args["omitManagedInk"] as? Bool ?? false)
          }
          DispatchQueue.main.async { result(value) }
        } catch {
          DispatchQueue.main.async {
            result(FlutterError(code: "pdf_ink_failed", message: error.localizedDescription, details: nil))
          }
        }
      }
      return
    }
    guard call.method == "rotatePdfFile" else {
      result(FlutterMethodNotImplemented)
      return
    }
    guard
      let args = call.arguments as? [String: Any],
      let sourcePath = args["sourcePath"] as? String
    else {
      result(
        FlutterError(
          code: "invalid_args",
          message: "Le PDF à pivoter est manquant.",
          details: nil
        )
      )
      return
    }
    let quarterTurns = args["quarterTurns"] as? Int ?? 0

    DispatchQueue.global(qos: .userInitiated).async {
      do {
        let outputPath = try self.rotatePdfFile(
          sourcePath: sourcePath,
          quarterTurns: quarterTurns
        )
        DispatchQueue.main.async {
          result(outputPath)
        }
      } catch {
        DispatchQueue.main.async {
          result(
            FlutterError(
              code: "pdf_rotation_failed",
              message: error.localizedDescription,
              details: nil
            )
          )
        }
      }
    }
  }

  private func rotatePdfFile(sourcePath: String, quarterTurns: Int) throws -> String {
    let normalizedTurns = ((quarterTurns % 4) + 4) % 4
    guard normalizedTurns != 0 else { return sourcePath }

    let sourceUrl = URL(fileURLWithPath: sourcePath)
    guard FileManager.default.fileExists(atPath: sourceUrl.path) else {
      throw NSError(
        domain: "PdfRotation",
        code: 1,
        userInfo: [NSLocalizedDescriptionKey: "Fichier PDF introuvable."]
      )
    }
    guard let document = PDFDocument(url: sourceUrl), document.pageCount > 0 else {
      throw NSError(
        domain: "PdfRotation",
        code: 2,
        userInfo: [NSLocalizedDescriptionKey: "PDF illisible ou vide."]
      )
    }

    let degrees = normalizedTurns * 90
    for index in 0..<document.pageCount {
      guard let page = document.page(at: index) else { continue }
      page.rotation = normalizedPdfRotation(page.rotation + degrees)
    }

    let outputUrl = FileManager.default.temporaryDirectory
      .appendingPathComponent("rotated-\(UUID().uuidString).pdf")
    if FileManager.default.fileExists(atPath: outputUrl.path) {
      try FileManager.default.removeItem(at: outputUrl)
    }
    guard document.write(to: outputUrl) else {
      throw NSError(
        domain: "PdfRotation",
        code: 3,
        userInfo: [NSLocalizedDescriptionKey: "Écriture du PDF pivoté impossible."]
      )
    }
    try FileManager.default.setAttributes(
      [.protectionKey: FileProtectionType.complete],
      ofItemAtPath: outputUrl.path
    )
    return outputUrl.path
  }

  private func normalizedPdfRotation(_ degrees: Int) -> Int {
    let normalized = degrees % 360
    return normalized >= 0 ? normalized : normalized + 360
  }

  private func handleFileProtectionCall(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    guard call.method == "protectPath" else {
      result(FlutterMethodNotImplemented)
      return
    }
    guard let args = call.arguments as? [String: Any], let path = args["path"] as? String else {
      result(
        FlutterError(
          code: "invalid_args",
          message: "Le chemin à protéger est manquant.",
          details: nil
        )
      )
      return
    }

    let recursive = args["recursive"] as? Bool ?? false
    let excludeFromBackup = args["excludeFromBackup"] as? Bool ?? false

    do {
      try protectPath(path, recursive: recursive, excludeFromBackup: excludeFromBackup)
      result(nil)
    } catch {
      result(
        FlutterError(
          code: "file_protection_failed",
          message: error.localizedDescription,
          details: nil
        )
      )
    }
  }

  private func protectPath(
    _ path: String,
    recursive: Bool,
    excludeFromBackup: Bool
  ) throws {
    guard !path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
    guard FileManager.default.fileExists(atPath: path) else { return }

    let url = URL(fileURLWithPath: path)
    try applyProtection(to: url, excludeFromBackup: excludeFromBackup)

    guard recursive else { return }
    let enumerator = FileManager.default.enumerator(
      at: url,
      includingPropertiesForKeys: nil
    )
    while let child = enumerator?.nextObject() as? URL {
      try applyProtection(to: child, excludeFromBackup: excludeFromBackup)
    }
  }

  private func applyProtection(to url: URL, excludeFromBackup: Bool) throws {
    try FileManager.default.setAttributes(
      [.protectionKey: FileProtectionType.complete],
      ofItemAtPath: url.path
    )
    guard excludeFromBackup else { return }
    var values = URLResourceValues()
    values.isExcludedFromBackup = true
    var mutableUrl = url
    try mutableUrl.setResourceValues(values)
  }
}

/// Enregistrement continu d'une visite. Le micro est capté par un seul
/// AVAudioEngine qui ne s'arrête pas entre deux extraits : seul le fichier
/// change toutes les 60 s (le serveur refuse les extraits de plus de 90 s).
///
/// L'ancienne version relançait un AVAudioRecorder par minute
/// (`record(forDuration: 60)`). Quand cette relance échouait, iPad verrouillé
/// ou app en arrière-plan, ou qu'une interruption survenait (appel, Siri,
/// dictée, appareil photo), toute la visite s'arrêtait net : d'où des
/// enregistrements de 1 ou 5 min. Désormais une interruption met la capture
/// en pause et elle reprend seule dans la même visite.
final class VisitRecorder: NSObject, FlutterPlugin {
  private static let sampleRate = 24_000.0
  private static let segmentFrames = AVAudioFramePosition(60 * sampleRate)
  /// Un reste de moins d'une seconde n'apporte rien et peut faire échouer
  /// la transcription : il reste sur l'iPad mais n'est pas envoyé.
  private static let minimumSegmentSeconds = 1.0
  private static let maxSegments = 240 // 4 h, limite du serveur

  private let io = DispatchQueue(label: "aidhabitat.visit-recorder")
  private let pcmFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32,
    sampleRate: VisitRecorder.sampleRate, channels: 1, interleaved: false)!
  private var engine = AVAudioEngine()
  private var lastResumeAttempt = Date.distantPast

  // Protégés par `io`.
  private var file: AVAudioFile?
  private var fileName: String?
  private var fileFrames: AVAudioFramePosition = 0
  private var sessionID: String?
  private var active = false
  private var paused = false
  private var interrupted = false
  private var segments: [[String: Any]] = []
  private var segmentIndex = 0
  private var level: Float = 0

  static func register(with registrar: FlutterPluginRegistrar) {
    let instance = VisitRecorder()
    let channel = FlutterMethodChannel(name: "aidhabitat/visit_recorder", binaryMessenger: registrar.messenger())
    registrar.addMethodCallDelegate(instance, channel: channel)
    let center = NotificationCenter.default
    center.addObserver(instance, selector: #selector(instance.audioInterrupted),
      name: AVAudioSession.interruptionNotification, object: nil)
    center.addObserver(instance, selector: #selector(instance.mediaServicesReset),
      name: AVAudioSession.mediaServicesWereResetNotification, object: nil)
    center.addObserver(instance, selector: #selector(instance.appBecameActive),
      name: UIApplication.didBecomeActiveNotification, object: nil)
    instance.observeEngine()
  }

  private func observeEngine() {
    NotificationCenter.default.addObserver(self, selector: #selector(engineConfigurationChanged),
      name: .AVAudioEngineConfigurationChange, object: engine)
  }

  private func folder(_ id: String) throws -> URL {
    guard id.range(of: "^[a-f0-9]{32}$", options: .regularExpression) != nil else {
      throw NSError(domain: "VisitRecorder", code: 1)
    }
    let root = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
      appropriateFor: nil, create: true)
    return root.appendingPathComponent("visit-recordings").appendingPathComponent(id)
  }

  func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    let args = call.arguments as? [String: Any] ?? [:]
    switch call.method {
    case "start":
      guard !io.sync(execute: { active }), let id = args["id"] as? String else {
        result(FlutterError(code: "busy", message: "Un enregistrement est déjà actif.", details: nil)); return
      }
      AVAudioSession.sharedInstance().requestRecordPermission { granted in
        DispatchQueue.main.async {
          guard granted else {
            result(FlutterError(code: "permission", message: "Autorise le microphone dans les réglages de l’iPad.", details: nil)); return
          }
          do {
            let dir = try self.folder(id)
            // A recording ID can never silently replace a recovered capture.
            guard !FileManager.default.fileExists(atPath: dir.path) else { throw NSError(domain: "VisitRecorder", code: 2) }
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
              attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
            var values = URLResourceValues(); values.isExcludedFromBackup = true
            var protectedDir = dir; try protectedDir.setResourceValues(values)
            self.io.sync {
              self.sessionID = id; self.segmentIndex = 0; self.segments = []
              self.active = true; self.paused = false; self.interrupted = false
              self.file = nil; self.fileName = nil; self.fileFrames = 0; self.level = 0
            }
            try self.startEngine()
            result(self.snapshot())
          } catch {
            self.stopEngine()
            self.io.sync { self.active = false }
            try? AVAudioSession.sharedInstance().setActive(false)
            result(FlutterError(code: "start_failed", message: "L’enregistrement n’a pas pu démarrer. Vérifie l’espace disponible.", details: nil))
          }
        }
      }
    case "status":
      if io.sync(execute: { active && paused }),
        Date().timeIntervalSince(lastResumeAttempt) > 2 {
        resume()
      }
      result(snapshot())
    case "stop":
      stopEngine()
      io.sync { closeSegment(); active = false; paused = false; level = 0 }
      try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
      result(snapshot())
    case "recover":
      do {
        guard let id = args["id"] as? String else { throw NSError(domain: "VisitRecorder", code: 3) }
        if io.sync(execute: { id == sessionID && active }) { result(snapshot()); return }
        let dir = try folder(id)
        let files = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
          .filter { $0.pathExtension == "m4a" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
        var recovered: [[String: Any]] = []
        for file in files {
          // Un extrait illisible (app coupée pendant l'écriture) reste sur
          // l'iPad mais ne bloque plus la récupération des autres.
          guard let audio = try? AVAudioPlayer(contentsOf: file),
            audio.duration >= VisitRecorder.minimumSegmentSeconds else { continue }
          recovered.append(["name": file.lastPathComponent, "duration": audio.duration])
        }
        result(["active": false, "paused": false, "interrupted": true, "segments": recovered, "level": 0,
          "duration": recovered.reduce(0.0) { $0 + ($1["duration"] as? Double ?? 0) }])
      } catch {
        result(FlutterError(code: "recovery_failed", message: "L’audio est conservé sur cet iPad, mais sa récupération nécessite une vérification.", details: nil))
      }
    case "read":
      do {
        guard let id = args["id"] as? String, let name = args["name"] as? String,
          name.range(of: "^[0-9]{4}\\.m4a$", options: .regularExpression) != nil else { throw NSError(domain: "VisitRecorder", code: 4) }
        let data = try Data(contentsOf: folder(id).appendingPathComponent(name))
        result(FlutterStandardTypedData(bytes: data))
      } catch { result(FlutterError(code: "read_failed", message: "Extrait audio indisponible sur cet iPad.", details: nil)) }
    case "discard":
      // Supprime l'audio d'une visite terminée jugée trop courte (< 2 min).
      do {
        guard let id = args["id"] as? String, !io.sync(execute: { id == sessionID && active }) else {
          throw NSError(domain: "VisitRecorder", code: 6)
        }
        let dir = try folder(id)
        if FileManager.default.fileExists(atPath: dir.path) { try FileManager.default.removeItem(at: dir) }
        result(true)
      } catch { result(FlutterError(code: "discard_failed", message: "L’audio n’a pas pu être supprimé.", details: nil)) }
    default: result(FlutterMethodNotImplemented)
    }
  }

  // MARK: Moteur audio (fil principal)

  private func startEngine() throws {
    let audio = AVAudioSession.sharedInstance()
    try audio.setCategory(.record, mode: .default)
    try audio.setActive(true)
    let input = engine.inputNode
    let format = input.outputFormat(forBus: 0)
    guard format.sampleRate > 0, format.channelCount > 0,
      let converter = AVAudioConverter(from: format, to: pcmFormat) else {
      throw NSError(domain: "VisitRecorder", code: 7)
    }
    input.removeTap(onBus: 0)
    input.installTap(onBus: 0, bufferSize: 4096, format: format) { [weak self] buffer, _ in
      self?.capture(buffer, converter: converter)
    }
    engine.prepare()
    do { try engine.start() } catch { input.removeTap(onBus: 0); throw error }
  }

  private func stopEngine() {
    engine.inputNode.removeTap(onBus: 0)
    if engine.isRunning { engine.stop() }
  }

  /// Ferme l'extrait en cours et met la visite en pause, sans la terminer.
  private func pause() {
    stopEngine()
    io.sync {
      guard active else { return }
      closeSegment(); paused = true; interrupted = true; level = 0
    }
  }

  private func resume() {
    guard io.sync(execute: { active && paused }) else { return }
    lastResumeAttempt = Date()
    do {
      try startEngine()
      io.sync { paused = false }
    } catch {
      stopEngine()
    }
  }

  @objc private func audioInterrupted(_ notification: Notification) {
    guard let raw = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
      let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
    DispatchQueue.main.async {
      if type == .began { self.pause() } else { self.resume() }
    }
  }

  @objc private func engineConfigurationChanged(_ notification: Notification) {
    // Changement de micro (casque, AirPods) ou de fréquence : le moteur s'est
    // arrêté. On repart aussitôt avec le nouveau format d'entrée.
    DispatchQueue.main.async {
      guard !self.engine.isRunning, self.io.sync(execute: { self.active && !self.paused }) else { return }
      self.pause(); self.resume()
    }
  }

  @objc private func mediaServicesReset(_ notification: Notification) {
    DispatchQueue.main.async {
      self.pause()
      NotificationCenter.default.removeObserver(self, name: .AVAudioEngineConfigurationChange, object: self.engine)
      self.engine = AVAudioEngine()
      self.observeEngine()
      self.resume()
    }
  }

  @objc private func appBecameActive(_ notification: Notification) {
    DispatchQueue.main.async { self.resume() }
  }

  // MARK: Écriture (fil audio puis `io`)

  private func capture(_ buffer: AVAudioPCMBuffer, converter: AVAudioConverter) {
    let ratio = pcmFormat.sampleRate / buffer.format.sampleRate
    let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 1024
    guard let output = AVAudioPCMBuffer(pcmFormat: pcmFormat, frameCapacity: capacity) else { return }
    var supplied = false
    var conversionError: NSError?
    converter.convert(to: output, error: &conversionError) { _, status in
      if supplied { status.pointee = .noDataNow; return nil }
      supplied = true; status.pointee = .haveData; return buffer
    }
    guard conversionError == nil, output.frameLength > 0, let samples = output.floatChannelData?[0] else { return }
    var sum: Float = 0
    for i in 0..<Int(output.frameLength) { sum += samples[i] * samples[i] }
    let rms = (sum / Float(output.frameLength)).squareRoot()
    io.async { self.write(output, rms: rms) }
  }

  private func write(_ buffer: AVAudioPCMBuffer, rms: Float) {
    guard active, !paused, let id = sessionID else { return }
    level = rms
    do {
      if file == nil {
        guard segmentIndex < VisitRecorder.maxSegments else {
          // Durée maximale atteinte : l'app termine la visite proprement.
          active = false; return
        }
        let url = try folder(id).appendingPathComponent(String(format: "%04d.m4a", segmentIndex))
        let next = try AVAudioFile(forWriting: url, settings: [
          AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: VisitRecorder.sampleRate,
          AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 48000,
          AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue,
        ], commonFormat: .pcmFormatFloat32, interleaved: false)
        try? FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: url.path)
        file = next; fileName = url.lastPathComponent; fileFrames = 0; segmentIndex += 1
      }
      try file?.write(from: buffer)
      fileFrames += AVAudioFramePosition(buffer.frameLength)
      if fileFrames >= VisitRecorder.segmentFrames { closeSegment() }
    } catch {
      // Écriture impossible (disque plein…) : on ferme l'extrait et on
      // retente un nouveau fichier au tampon suivant, sans couper la visite.
      closeSegment(); interrupted = true
    }
  }

  /// À appeler sur `io`.
  private func closeSegment() {
    guard let current = file, let name = fileName else { return }
    current.close()
    let duration = Double(fileFrames) / VisitRecorder.sampleRate
    file = nil; fileName = nil; fileFrames = 0
    if duration >= VisitRecorder.minimumSegmentSeconds {
      segments.append(["name": name, "duration": duration])
    }
  }

  private func snapshot() -> [String: Any] {
    io.sync {
      let saved = segments.reduce(0.0) { $0 + ($1["duration"] as? Double ?? 0) }
      let current = Double(fileFrames) / VisitRecorder.sampleRate
      return ["id": sessionID ?? "", "active": active, "paused": paused, "interrupted": interrupted,
        "segments": segments, "duration": saved + current,
        "level": active && !paused ? Double(min(1, level)) : 0]
    }
  }
}
