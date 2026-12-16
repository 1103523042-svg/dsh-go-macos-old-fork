import AudioToolbox
import Cocoa
import FlutterMacOS
import PDFKit

/// Native macOS host channels for DSH Go (remote-host-only desktop build).
///
/// `dsh/runtime` is intentionally NOT registered so Dart's LocalRuntimeController
/// receives `MissingPluginException` and enters remote-only mode (`available: false`).
/// `dsh/runtime/events` is registered as a silent EventChannel so subscribing to it
/// never logs an unhandled stream error.
final class MacDshPlugin: NSObject, FlutterPlugin {
  static weak var shared: MacDshPlugin?

  private let links: MacLinksChannel
  private let keep: [AnyObject]

  static func register(with registrar: FlutterPluginRegistrar) {
    let plugin = MacDshPlugin(registrar: registrar)
    shared = plugin
    registrar.publish(plugin)
  }

  private init(registrar: FlutterPluginRegistrar) {
    let messenger = registrar.messenger
    links = MacLinksChannel(messenger: messenger)
    keep = [
      MacAppChannel(messenger: messenger),
      MacSecretsChannel(messenger: messenger),
      MacFilesChannel(messenger: messenger),
      MacMediaChannel(messenger: messenger),
      MacFeelChannel(messenger: messenger),
      MacPerformanceChannel(messenger: messenger),
      MacDiagnosticsChannel(messenger: messenger),
      MacNotifyChannel(messenger: messenger),
      MacIslandsChannel(messenger: messenger),
      // Silent event streams for channels Dart listens to eagerly without a local engine.
      SilentEvents(name: "dsh/runtime/events", messenger: messenger),
      SilentEvents(name: "dsh/notify/taps", messenger: messenger),
      SilentEvents(name: "dsh/notify/actions", messenger: messenger),
      SilentEvents(name: "dsh/performance/events", messenger: messenger),
      SilentEvents(name: "dsh/native-media/events", messenger: messenger),
      SilentEvents(name: "dsh/voice/events", messenger: messenger),
    ]
    super.init()
  }

  func open(_ url: URL) {
    links.open(url)
  }
}

private func macArgs(_ call: FlutterMethodCall) -> [String: Any] {
  call.arguments as? [String: Any] ?? [:]
}

private func onMain(_ work: @escaping () -> Void) {
  if Thread.isMainThread {
    work()
  } else {
    DispatchQueue.main.async(execute: work)
  }
}

/// An EventChannel that never emits events and never errors on listen/cancel.
private final class SilentEvents: NSObject, FlutterStreamHandler {
  private let channel: FlutterEventChannel

  init(name: String, messenger: FlutterBinaryMessenger) {
    channel = FlutterEventChannel(name: name, binaryMessenger: messenger)
    super.init()
    channel.setStreamHandler(self)
  }

  func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
    nil
  }

  func onCancel(withArguments arguments: Any?) -> FlutterError? {
    nil
  }
}

// MARK: - dsh/app

private final class MacAppChannel {
  private let channel: FlutterMethodChannel

  init(messenger: FlutterBinaryMessenger) {
    channel = FlutterMethodChannel(name: "dsh/app", binaryMessenger: messenger)
    channel.setMethodCallHandler { call, result in
      switch call.method {
      case "getTimeZoneId":
        result(TimeZone.current.identifier)
      case "bringToFront":
        onMain {
          NSApp.activate(ignoringOtherApps: true)
          NSApp.windows.first?.makeKeyAndOrderFront(nil)
          result(nil)
        }
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }
}

// MARK: - dsh/secrets

/// Local owner-only (0600) credential store in `~/Library/Application Support/DSH Go/secrets.json`.
/// Avoids macOS Data Protection Keychain `-34018` entitlement failures on ad-hoc signed builds
/// and avoids repeated legacy Keychain password prompts across local rebuilds.
private final class MacSecretsChannel {
  private let channel: FlutterMethodChannel
  private let queue = DispatchQueue(label: "dsh.macos.secrets")
  private var cache: [String: String]?

  init(messenger: FlutterBinaryMessenger) {
    channel = FlutterMethodChannel(name: "dsh/secrets", binaryMessenger: messenger)
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self else { return result(FlutterMethodNotImplemented) }
      let args = macArgs(call)
      self.queue.async {
        do {
          switch call.method {
          case "read":
            guard let key = args["key"] as? String else {
              return onMain { result(FlutterError(code: "bad_args", message: "missing key", details: nil)) }
            }
            let value = try self.load()[key]
            onMain { result(value) }
          case "write":
            guard let key = args["key"] as? String, let value = args["value"] as? String else {
              return onMain { result(FlutterError(code: "bad_args", message: "missing key or value", details: nil)) }
            }
            var map = try self.load()
            map[key] = value
            try self.save(map)
            onMain { result(nil) }
          case "delete":
            guard let key = args["key"] as? String else {
              return onMain { result(FlutterError(code: "bad_args", message: "missing key", details: nil)) }
            }
            var map = try self.load()
            map.removeValue(forKey: key)
            try self.save(map)
            onMain { result(nil) }
          case "readAll":
            let map = try self.load()
            onMain { result(map) }
          default:
            onMain { result(FlutterMethodNotImplemented) }
          }
        } catch {
          onMain { result(FlutterError(code: "secrets_io", message: error.localizedDescription, details: nil)) }
        }
      }
    }
  }

  private func storageURL() throws -> URL {
    let fm = FileManager.default
    let base = try fm.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
    let dir = base.appendingPathComponent("DSH Go", isDirectory: true)
    if !fm.fileExists(atPath: dir.path) {
      try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }
    return dir.appendingPathComponent("secrets.json", isDirectory: false)
  }

  private func load() throws -> [String: String] {
    if let cache { return cache }
    let url = try storageURL()
    guard FileManager.default.fileExists(atPath: url.path) else {
      cache = [:]
      return [:]
    }
    let data = try Data(contentsOf: url)
    if data.isEmpty {
      cache = [:]
      return [:]
    }
    let decoded = try JSONDecoder().decode([String: String].self, from: data)
    cache = decoded
    return decoded
  }

  private func save(_ map: [String: String]) throws {
    let url = try storageURL()
    let data = try JSONEncoder().encode(map)
    let tmp = url.deletingLastPathComponent().appendingPathComponent(".secrets.tmp.\(UUID().uuidString)")
    FileManager.default.createFile(atPath: tmp.path, contents: data, attributes: [.posixPermissions: 0o600])
    _ = try FileManager.default.replaceItemAt(url, withItemAt: tmp)
    try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    cache = map
  }
}

// MARK: - dsh/links

private final class MacLinksChannel {
  private let channel: FlutterMethodChannel
  private var ready = false
  private var held: [[String: String]] = []

  init(messenger: FlutterBinaryMessenger) {
    channel = FlutterMethodChannel(name: "dsh/links", binaryMessenger: messenger)
    channel.setMethodCallHandler { [weak self] call, result in
      guard call.method == "ready", let self else { return result(FlutterMethodNotImplemented) }
      self.ready = true
      for item in self.held {
        self.channel.invokeMethod("link", arguments: item)
      }
      self.held.removeAll()
      result(true)
    }
  }

  func open(_ url: URL) {
    let payload = ["uri": url.absoluteString]
    onMain { [weak self] in
      guard let self else { return }
      if self.ready {
        self.channel.invokeMethod("link", arguments: payload)
      } else {
        self.held.append(payload)
      }
    }
  }
}

// MARK: - dsh/files

private final class MacFilesChannel {
  private let channel: FlutterMethodChannel
  private let pdfQueue = DispatchQueue(label: "dsh.macos.pdf")
  private var pdf: (path: String, document: PDFDocument)?

  init(messenger: FlutterBinaryMessenger) {
    channel = FlutterMethodChannel(name: "dsh/files", binaryMessenger: messenger)
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self else { return result(FlutterMethodNotImplemented) }
      let args = macArgs(call)
      let path = args["path"] as? String ?? ""
      switch call.method {
      case "resolveGuest":
        result(nil)
      case "listOutputs":
        result([[String: Any]]())
      case "open":
        self.open(path: path, name: args["name"] as? String, result: result)
      case "saveToDownloads":
        self.saveToDownloads(path: path, name: args["name"] as? String, result: result)
      case "pdfInfo":
        self.pdfInfo(path: path, result: result)
      case "pdfPage":
        self.pdfPage(path: path, page: args["page"] as? Int ?? 0, width: args["width"] as? Int ?? 0, result: result)
      case "pdfClose":
        self.pdfQueue.async {
          self.pdf = nil
          onMain { result(nil) }
        }
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }

  private func open(path: String, name: String?, result: @escaping FlutterResult) {
    guard FileManager.default.isReadableFile(atPath: path) else {
      return result(FlutterError(code: "missing", message: "no such file", details: nil))
    }
    var url = URL(fileURLWithPath: path)
    if let name, !name.isEmpty, name != url.lastPathComponent {
      let folder = FileManager.default.temporaryDirectory.appendingPathComponent("dsh-open/\(UUID().uuidString)", isDirectory: true)
      if (try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)) != nil {
        let copy = folder.appendingPathComponent((name as NSString).lastPathComponent)
        if (try? FileManager.default.copyItem(at: url, to: copy)) != nil {
          url = copy
        }
      }
    }
    onMain {
      NSWorkspace.shared.open(url)
      result(nil)
    }
  }

  private func saveToDownloads(path: String, name: String?, result: @escaping FlutterResult) {
    DispatchQueue.global(qos: .userInitiated).async {
      let fm = FileManager.default
      guard fm.isReadableFile(atPath: path) else {
        return onMain { result(FlutterError(code: "missing", message: "no such file", details: nil)) }
      }
      do {
        let downloads = try fm.url(for: .downloadsDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        let wanted = (name?.isEmpty == false ? name! : URL(fileURLWithPath: path).lastPathComponent)
        let target = Self.freeURL(in: downloads, name: (wanted as NSString).lastPathComponent)
        try fm.copyItem(at: URL(fileURLWithPath: path), to: target)
        onMain { result("Downloads/\(target.lastPathComponent)") }
      } catch {
        onMain { result(FlutterError(code: "failed", message: error.localizedDescription, details: nil)) }
      }
    }
  }

  static func freeURL(in folder: URL, name: String) -> URL {
    let fm = FileManager.default
    let plain = folder.appendingPathComponent(name)
    if !fm.fileExists(atPath: plain.path) { return plain }
    let stem = (name as NSString).deletingPathExtension
    let ext = (name as NSString).pathExtension
    var n = 1
    while true {
      let candidate = folder.appendingPathComponent(ext.isEmpty ? "\(stem) (\(n))" : "\(stem) (\(n)).\(ext)")
      if !fm.fileExists(atPath: candidate.path) { return candidate }
      n += 1
    }
  }

  private func document(_ path: String) -> PDFDocument? {
    if let pdf, pdf.path == path { return pdf.document }
    guard let doc = PDFDocument(url: URL(fileURLWithPath: path)) else { return nil }
    pdf = (path, doc)
    return doc
  }

  private static func pageSize(of page: PDFPage) -> CGSize {
    let box = page.bounds(for: .mediaBox).size
    return page.rotation % 180 == 0 ? box : CGSize(width: box.height, height: box.width)
  }

  private func pdfInfo(path: String, result: @escaping FlutterResult) {
    pdfQueue.async {
      guard let doc = self.document(path) else {
        return onMain { result(FlutterError(code: "missing", message: "no such PDF", details: nil)) }
      }
      let pages: [[String: Int]] = (0..<doc.pageCount).compactMap { index in
        guard let page = doc.page(at: index) else { return nil }
        let size = Self.pageSize(of: page)
        return ["width": Int(size.width.rounded()), "height": Int(size.height.rounded())]
      }
      onMain { result(pages) }
    }
  }

  private func pdfPage(path: String, page index: Int, width: Int, result: @escaping FlutterResult) {
    pdfQueue.async {
      guard width > 0, let page = self.document(path)?.page(at: index) else {
        return onMain { result(FlutterError(code: "missing", message: "no such page", details: nil)) }
      }
      let size = Self.pageSize(of: page)
      guard size.width > 0, size.height > 0 else {
        return onMain { result(FlutterError(code: "failed", message: "empty page", details: nil)) }
      }
      let scale = CGFloat(width) / size.width
      let targetW = width
      let targetH = max(1, Int((size.height * scale).rounded()))
      guard let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: targetW,
        pixelsHigh: targetH,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
      ), let ctx = NSGraphicsContext(bitmapImageRep: rep) else {
        return onMain { result(FlutterError(code: "failed", message: "bitmap creation failed", details: nil)) }
      }
      NSGraphicsContext.saveGraphicsState()
      NSGraphicsContext.current = ctx
      let cg = ctx.cgContext
      cg.setFillColor(NSColor.white.cgColor)
      cg.fill(CGRect(x: 0, y: 0, width: targetW, height: targetH))
      cg.scaleBy(x: scale, y: scale)
      page.draw(with: .mediaBox, to: cg)
      NSGraphicsContext.restoreGraphicsState()
      guard let png = rep.representation(using: .png, properties: [:]) else {
        return onMain { result(FlutterError(code: "failed", message: "png encode failed", details: nil)) }
      }
      onMain { result(FlutterStandardTypedData(bytes: png)) }
    }
  }
}

// MARK: - dsh/media

private final class MacMediaChannel {
  private let channel: FlutterMethodChannel

  init(messenger: FlutterBinaryMessenger) {
    channel = FlutterMethodChannel(name: "dsh/media", binaryMessenger: messenger)
    channel.setMethodCallHandler { call, result in
      let args = macArgs(call)
      switch call.method {
      case "saveImage":
        guard let typed = args["bytes"] as? FlutterStandardTypedData else {
          return result(FlutterError(code: "failed", message: "missing bytes", details: nil))
        }
        let name = (args["name"] as? String) ?? "DSH_image.png"
        DispatchQueue.global(qos: .userInitiated).async {
          do {
            let fm = FileManager.default
            let pics = try fm.url(for: .picturesDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
              .appendingPathComponent("DSH Go", isDirectory: true)
            try fm.createDirectory(at: pics, withIntermediateDirectories: true)
            let target = MacFilesChannel.freeURL(in: pics, name: (name as NSString).lastPathComponent)
            try typed.data.write(to: target, options: .atomic)
            onMain { result("Pictures/DSH Go/\(target.lastPathComponent)") }
          } catch {
            onMain { result(FlutterError(code: "failed", message: error.localizedDescription, details: nil)) }
          }
        }
      case "saveVideoFile":
        guard let path = args["path"] as? String else {
          return result(FlutterError(code: "failed", message: "missing path", details: nil))
        }
        let name = (args["name"] as? String) ?? URL(fileURLWithPath: path).lastPathComponent
        DispatchQueue.global(qos: .userInitiated).async {
          do {
            let fm = FileManager.default
            let movies = try fm.url(for: .moviesDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
              .appendingPathComponent("DSH Go", isDirectory: true)
            try fm.createDirectory(at: movies, withIntermediateDirectories: true)
            let target = MacFilesChannel.freeURL(in: movies, name: (name as NSString).lastPathComponent)
            try fm.copyItem(at: URL(fileURLWithPath: path), to: target)
            onMain { result("Movies/DSH Go/\(target.lastPathComponent)") }
          } catch {
            onMain { result(FlutterError(code: "failed", message: error.localizedDescription, details: nil)) }
          }
        }
      case "openSettings":
        result(false)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }
}

// MARK: - dsh/feel

private final class MacFeelChannel {
  private let channel: FlutterMethodChannel
  private var sounds: [String: SystemSoundID] = [:]

  init(messenger: FlutterBinaryMessenger) {
    channel = FlutterMethodChannel(name: "dsh/feel", binaryMessenger: messenger)
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self else { return result(nil) }
      switch call.method {
      case "probe":
        result(["haptics": false, "sounds": true, "motor": "none"])
      case "patterns", "haptic", "stop", "stopPending":
        result(nil)
      case "load":
        if let files = call.arguments as? [String: String] {
          for (name, path) in files where self.sounds[name] == nil {
            var id: SystemSoundID = 0
            if AudioServicesCreateSystemSoundID(URL(fileURLWithPath: path) as CFURL, &id) == noErr {
              self.sounds[name] = id
            }
          }
        }
        result(nil)
      case "play":
        if let name = call.arguments as? String, let id = self.sounds[name] {
          AudioServicesPlaySystemSound(id)
        }
        result(nil)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }

  deinit {
    for id in sounds.values {
      AudioServicesDisposeSystemSoundID(id)
    }
  }
}

// MARK: - dsh/performance

private final class MacPerformanceChannel {
  private let channel: FlutterMethodChannel

  init(messenger: FlutterBinaryMessenger) {
    channel = FlutterMethodChannel(name: "dsh/performance", binaryMessenger: messenger)
    channel.setMethodCallHandler { call, result in
      switch call.method {
      case "snapshot":
        let memMb = Int(ProcessInfo.processInfo.physicalMemory / (1024 * 1024))
        result([
          "sequence": 1,
          "device": [
            "tier": "high",
            "memoryMb": memMb,
            "cores": ProcessInfo.processInfo.processorCount,
          ],
          "thermal": [
            "lightweight": false,
          ],
        ])
      case "setFrameCache":
        result(nil)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }
}

// MARK: - dsh/diagnostics

private final class MacDiagnosticsChannel {
  private let channel: FlutterMethodChannel

  init(messenger: FlutterBinaryMessenger) {
    channel = FlutterMethodChannel(name: "dsh/diagnostics", binaryMessenger: messenger)
    channel.setMethodCallHandler { call, result in
      switch call.method {
      case "info":
        let memMb = Int(ProcessInfo.processInfo.physicalMemory / (1024 * 1024))
        result([
          "device": [
            "os": "macos",
            "osVersion": ProcessInfo.processInfo.operatingSystemVersionString,
            "memoryMb": memMb,
          ],
          "manifest": [String: Any](),
        ])
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }
}

// MARK: - dsh/notify

private final class MacNotifyChannel {
  private let channel: FlutterMethodChannel

  init(messenger: FlutterBinaryMessenger) {
    channel = FlutterMethodChannel(name: "dsh/notify", binaryMessenger: messenger)
    channel.setMethodCallHandler { call, result in
      switch call.method {
      case "status":
        result(["granted": false, "supported": false])
      case "refreshChannels", "cancel", "cancelAll", "clearBadge":
        result(nil)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }
}

// MARK: - dsh/islands

private final class MacIslandsChannel {
  private let channel: FlutterMethodChannel

  init(messenger: FlutterBinaryMessenger) {
    channel = FlutterMethodChannel(name: "dsh/islands", binaryMessenger: messenger)
    channel.setMethodCallHandler { call, result in
      switch call.method {
      case "device":
        result([
          "totalMem": Int64(ProcessInfo.processInfo.physicalMemory),
          "availMem": Int64(ProcessInfo.processInfo.physicalMemory / 2),
          "lowRam": false,
          "webView": "WKWebView (macOS)",
        ])
      case "attach":
        result(false)
      case "setDark", "setTextZoom", "pause", "resume", "destroy":
        result(nil)
      case "appPss":
        result(nil)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }
}
