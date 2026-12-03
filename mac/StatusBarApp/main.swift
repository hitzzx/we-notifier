import AppKit
import Foundation
import ServiceManagement
import ImageIO
import AVFoundation

// MARK: - 常量（全部相对路径，保证 app 可拷贝到任意 Mac）

// 只读资源：随 app 一起分发
let resourceDir = Bundle.main.resourceURL?.path
    ?? Bundle.main.bundleURL.deletingLastPathComponent().path
let bundleScripts = resourceDir + "/scripts"
let runtimeDir = resourceDir + "/runtime"
let bundledPython = runtimeDir + "/bin/python3"
let notifyScript = bundleScripts + "/wx_notify.py"
let defaultConfig = resourceDir + "/defaults/config.json"
let setupScript = resourceDir + "/setup.command"

// 可写数据：必须放在 app 外部，否则会破坏代码签名
let dataDir = NSHomeDirectory() + "/Library/Application Support/WeChatNotifier"
let configPath = dataDir + "/config.json"
let keysPath = dataDir + "/all_keys.json"
let statePath = dataDir + "/state.json"
let signalDir = dataDir
let signalPath = dataDir + "/notify_signal.jsonl"
let logDir = NSHomeDirectory() + "/Library/Logs/WeChatNotifier"
let logPath = logDir + "/listener.log"
let agentLabel = "com.wechatnotifier.statusbar"
let agentPath = NSHomeDirectory() + "/Library/LaunchAgents/" + agentLabel + ".plist"

// MARK: - 工具

struct PythonRuntime {
    let path: String
    let home: String?   // 内置运行时需要 PYTHONHOME
    let label: String
}

/// 优先用 app 内置的 Python（Apple Silicon 开箱即用）；架构不符时回退到本机 Python。
func resolvePython() -> PythonRuntime? {
    let probe = ["-c", "import Crypto.Cipher.AES, zstandard, sqlite3"]
    let fm = FileManager.default
    if fm.isExecutableFile(atPath: bundledPython) {
        let r = runCommand(bundledPython, probe, env: ["PYTHONHOME": runtimeDir])
        if r.1 == 0 {
            return PythonRuntime(path: bundledPython, home: runtimeDir, label: "内置运行时")
        }
    }
    let home = NSHomeDirectory()
    let candidates = [
        "/opt/homebrew/bin/python3",
        "/usr/local/bin/python3",
        home + "/miniconda3/miniconda3/bin/python3",
        home + "/miniconda3/bin/python3",
        home + "/anaconda3/bin/python3",
        "/usr/bin/python3",
    ]
    for candidate in candidates where fm.isExecutableFile(atPath: candidate) {
        if runCommand(candidate, probe).1 == 0 {
            return PythonRuntime(path: candidate, home: nil, label: "本机 Python")
        }
    }
    return nil
}

func runtimeEnv(_ runtime: PythonRuntime) -> [String: String] {
    var env = ProcessInfo.processInfo.environment
    env["PYTHONDONTWRITEBYTECODE"] = "1"
    if let home = runtime.home { env["PYTHONHOME"] = home }
    return env
}

func runCommand(_ path: String, _ args: [String],
                env: [String: String]? = nil) -> (String, Int32) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: path)
    p.arguments = args
    if let extra = env {
        var merged = ProcessInfo.processInfo.environment
        for (k, v) in extra { merged[k] = v }
        p.environment = merged
    }
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = pipe
    do { try p.run() } catch { return ("", -1) }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return (String(data: data, encoding: .utf8) ?? "", p.terminationStatus)
}

/// 首次启动生成用户目录与默认配置。
func ensureDataFiles() {
    let fm = FileManager.default
    try? fm.createDirectory(atPath: dataDir, withIntermediateDirectories: true)
    try? fm.createDirectory(atPath: logDir, withIntermediateDirectories: true)
    if !fm.fileExists(atPath: configPath), fm.fileExists(atPath: defaultConfig) {
        try? fm.copyItem(atPath: defaultConfig, toPath: configPath)
    }
}

func firstPID(_ text: String) -> String {
    let lines = text.split(separator: "\n").map(String.init)
    return lines.first?.trimmingCharacters(in: .whitespaces) ?? ""
}

func logAutoStart(_ msg: String) {
    try? FileManager.default.createDirectory(atPath: logDir, withIntermediateDirectories: true)
    let path = logDir + "/autostart.log"
    let line = "\(Date()): \(msg)\n"
    if let fh = FileHandle(forWritingAtPath: path) {
        fh.seekToEndOfFile()
        fh.write(line.data(using: .utf8)!)
        fh.closeFile()
    } else {
        try? line.write(toFile: path, atomically: false, encoding: .utf8)
    }
}

func logPanel(_ msg: String) {
    try? FileManager.default.createDirectory(atPath: logDir, withIntermediateDirectories: true)
    let path = logDir + "/panel.log"
    let line = "\(Date()): \(msg)\n"
    if let fh = FileHandle(forWritingAtPath: path) {
        fh.seekToEndOfFile()
        fh.write(line.data(using: .utf8)!)
        fh.closeFile()
    } else {
        try? line.write(toFile: path, atomically: false, encoding: .utf8)
    }
}

func logAnim(_ msg: String) {
    try? FileManager.default.createDirectory(atPath: logDir, withIntermediateDirectories: true)
    let path = logDir + "/animation.log"
    let line = "\(Date()): \(msg)\n"
    if let fh = FileHandle(forWritingAtPath: path) {
        fh.seekToEndOfFile()
        fh.write(line.data(using: .utf8)!)
        fh.closeFile()
    } else {
        try? line.write(toFile: path, atomically: false, encoding: .utf8)
    }
}

func loginItemEnabled() -> Bool {
    if #available(macOS 13.0, *) {
        let s = SMAppService.mainApp.status
        return s == .enabled || s == .requiresApproval
    }
    return FileManager.default.fileExists(atPath: agentPath)
}

struct StatusItem {
    let title: String
    let value: String
    let ok: Bool
}

// MARK: - 走路猫动画窗口

/// 透明背景白猫帧序列：MP4/H.264 不支持 alpha，所以随包分发的是从用户原视频
/// 逐帧抠出的透明 PNG（水印、logo、地面线都随底板一起变透明）。
/// 逐帧解码、20fps 无限循环，直到用户主动关闭。
final class AlphaPetView: NSView {
    private let frameDir: URL
    private let frameCount: Int
    private let catLayer = CALayer()
    private let messageLabel = NSTextField(labelWithString: "")
    private var timer: Timer?
    private var index = 0
    private var messageCount = 1
    private let fps: Double = 20

    init(frame: NSRect, frameDirectory: URL, message: String) {
        frameDir = frameDirectory
        frameCount = (try? FileManager.default
            .contentsOfDirectory(atPath: frameDirectory.path))?
            .filter { $0.hasPrefix("f") && $0.hasSuffix(".png") }.count ?? 0
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor

        catLayer.frame = bounds
        catLayer.contentsGravity = .resizeAspect
        catLayer.minificationFilter = .trilinear
        catLayer.magnificationFilter = .trilinear
        layer?.addSublayer(catLayer)
        showFrame(0)

        let bw = min(bounds.width - 96, 420)
        let badge = NSView(frame: NSRect(x: (bounds.width - bw) / 2,
                                         y: bounds.height - 48,
                                         width: bw, height: 34))
        badge.wantsLayer = true
        badge.layer?.backgroundColor = NSColor.controlBackgroundColor
            .withAlphaComponent(0.94).cgColor
        badge.layer?.cornerRadius = 17
        badge.layer?.borderColor = NSColor.separatorColor.cgColor
        badge.layer?.borderWidth = 0.5
        messageLabel.font = NSFont.systemFont(ofSize: 13, weight: .medium)
        messageLabel.textColor = .labelColor
        messageLabel.alignment = .center
        messageLabel.lineBreakMode = .byTruncatingTail
        messageLabel.frame = NSRect(x: 10, y: 7, width: bw - 20, height: 20)
        badge.addSubview(messageLabel)
        addSubview(badge)
        renderMessage(message)

        timer = Timer.scheduledTimer(withTimeInterval: 1.0 / fps, repeats: true) {
            [weak self] _ in
            guard let self = self, self.frameCount > 1 else { return }
            self.index = (self.index + 1) % self.frameCount
            self.showFrame(self.index)
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func showFrame(_ i: Int) {
        let url = frameDir.appendingPathComponent(String(format: "f%03d.png", i))
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cg = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return }
        catLayer.contents = cg
    }

    /// 动画播放期间收到新消息：只更新顶部卡片，不打断循环。
    func update(message: String) {
        messageCount += 1
        renderMessage(message)
    }

    private func renderMessage(_ message: String) {
        let clean = message.replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let base = clean.isEmpty ? "微信新消息" : "💬  " + String(clean.prefix(36))
        messageLabel.stringValue = messageCount > 1
            ? "\(base)   ·   共 \(messageCount) 条"
            : base
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        catLayer.contents = nil
    }

    deinit { timer?.invalidate() }
}

/// 兜底：直接播放随 App 分发的白猫动画视频（透明帧缺失时才使用）。
/// 用 AVPlayerLooper 无限循环播放，不会自动收起，直到用户主动关闭。
final class VideoPetView: NSView {
    private let player: AVQueuePlayer
    private var looper: AVPlayerLooper?
    private let messageLabel = NSTextField(labelWithString: "")
    private var messageCount = 1

    init(frame: NSRect, videoURL: URL, message: String) {
        let item = AVPlayerItem(url: videoURL)
        let queue = AVQueuePlayer()
        queue.isMuted = true
        player = queue
        super.init(frame: frame)

        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        layer?.cornerRadius = 18
        layer?.shadowColor = NSColor.black.cgColor
        layer?.shadowOpacity = 0.20
        layer?.shadowRadius = 20
        layer?.shadowOffset = CGSize(width: 0, height: -8)

        let playerLayer = AVPlayerLayer(player: queue)
        playerLayer.frame = bounds
        playerLayer.videoGravity = .resizeAspectFill
        playerLayer.cornerRadius = 18
        playerLayer.masksToBounds = true
        layer?.addSublayer(playerLayer)

        // 给右上角的关闭角标留出空间，避免遮住消息卡片
        let bw = min(bounds.width - 96, 420)
        let badge = NSView(frame: NSRect(x: (bounds.width - bw) / 2,
                                         y: bounds.height - 48,
                                         width: bw, height: 34))
        badge.wantsLayer = true
        badge.layer?.backgroundColor = NSColor.controlBackgroundColor
            .withAlphaComponent(0.94).cgColor
        badge.layer?.cornerRadius = 17
        badge.layer?.borderColor = NSColor.separatorColor.cgColor
        badge.layer?.borderWidth = 0.5
        messageLabel.font = NSFont.systemFont(ofSize: 13, weight: .medium)
        messageLabel.textColor = .labelColor
        messageLabel.alignment = .center
        messageLabel.lineBreakMode = .byTruncatingTail
        messageLabel.frame = NSRect(x: 10, y: 7, width: bw - 20, height: 20)
        badge.addSubview(messageLabel)
        addSubview(badge)
        renderMessage(message)

        // AVPlayerLooper 会无缝接续，播完自动从头再来，不产生黑帧
        looper = AVPlayerLooper(player: queue, templateItem: item)
        queue.play()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// 动画已经在播放时收到新消息：只更新顶部消息卡片，不打断循环。
    func update(message: String) {
        messageCount += 1
        renderMessage(message)
    }

    private func renderMessage(_ message: String) {
        let clean = message.replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let base = clean.isEmpty ? "微信新消息" : "💬  " + String(clean.prefix(36))
        messageLabel.stringValue = messageCount > 1
            ? "\(base)   ·   共 \(messageCount) 条"
            : base
    }

    func stop() {
        player.pause()
        looper = nil
    }

    deinit { player.pause() }
}

/// 旧版手绘橘猫，仅在视频资源缺失时兜底使用；同样无限循环直到用户关闭。
class PetView: NSView {
    private let container = CALayer()
    private let catLayer = CALayer()
    private var legs: [CAShapeLayer] = []
    private var bubble: CATextLayer?
    private var messageCount = 1

    init(frame: NSRect, message: String) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        buildCat(message: message)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func buildCat(message: String) {
        let screenWidth = bounds.width
        let groundY = bounds.height * 0.16
        let catW: CGFloat = 190
        let catH: CGFloat = 140

        container.frame = CGRect(x: -catW, y: groundY, width: catW, height: catH)
        layer?.addSublayer(container)
        catLayer.frame = container.bounds
        container.addSublayer(catLayer)

        let orange = NSColor.systemOrange.cgColor
        let darkOrange = NSColor.init(red: 0.85, green: 0.42, blue: 0.10, alpha: 1).cgColor
        let cream = NSColor.init(red: 1.0, green: 0.93, blue: 0.82, alpha: 1).cgColor
        let ink = NSColor.init(red: 0.16, green: 0.12, blue: 0.10, alpha: 1).cgColor

        // 尾巴（先画，位于身体后面）
        let tail = CAShapeLayer()
        let tailPath = CGMutablePath()
        tailPath.move(to: CGPoint(x: 38, y: 58))
        tailPath.addCurve(to: CGPoint(x: 4, y: 106),
                          control1: CGPoint(x: 6, y: 62),
                          control2: CGPoint(x: 8, y: 110))
        tail.path = tailPath
        tail.strokeColor = darkOrange
        tail.lineWidth = 11
        tail.lineCap = .round
        tail.fillColor = NSColor.clear.cgColor
        tail.anchorPoint = CGPoint(x: 1, y: 0.15)
        tail.position = CGPoint(x: 38, y: 58)
        catLayer.addSublayer(tail)

        let tailAnim = CAKeyframeAnimation(keyPath: "transform.rotation.z")
        tailAnim.values = [0, 0.22, 0, -0.22, 0]
        tailAnim.duration = 1.1
        tailAnim.repeatCount = .infinity
        tail.add(tailAnim, forKey: "tail")

        // 腿
        for i in 0..<4 {
            let leg = CAShapeLayer()
            let x: CGFloat = 48 + CGFloat(i) * 24
            leg.path = CGPath(roundedRect: CGRect(x: x, y: 12, width: 13, height: 38),
                              cornerWidth: 6, cornerHeight: 6, transform: nil)
            leg.fillColor = i % 2 == 0 ? darkOrange : orange
            leg.anchorPoint = CGPoint(x: 0.5, y: 1)
            leg.position = CGPoint(x: x + 6.5, y: 50)
            catLayer.addSublayer(leg)
            legs.append(leg)

            let step = CAKeyframeAnimation(keyPath: "transform.rotation.z")
            step.values = i % 2 == 0 ? [0, 0.38, 0, -0.38, 0] : [0, -0.38, 0, 0.38, 0]
            step.duration = 0.52
            step.repeatCount = .infinity
            leg.add(step, forKey: "step")
        }

        // 身体
        let body = CAShapeLayer()
        body.path = CGPath(ellipseIn: CGRect(x: 38, y: 38, width: 102, height: 66), transform: nil)
        body.fillColor = orange
        catLayer.addSublayer(body)

        let belly = CAShapeLayer()
        belly.path = CGPath(ellipseIn: CGRect(x: 58, y: 40, width: 66, height: 44), transform: nil)
        belly.fillColor = cream
        catLayer.addSublayer(belly)

        // 头
        let head = CAShapeLayer()
        head.path = CGPath(ellipseIn: CGRect(x: 120, y: 62, width: 58, height: 54), transform: nil)
        head.fillColor = orange
        catLayer.addSublayer(head)

        // 耳朵
        for dx in [0, 30] {
            let ear = CAShapeLayer()
            let p = CGMutablePath()
            p.move(to: CGPoint(x: 124 + CGFloat(dx), y: 104))
            p.addLine(to: CGPoint(x: 132 + CGFloat(dx), y: 128))
            p.addLine(to: CGPoint(x: 148 + CGFloat(dx), y: 104))
            p.closeSubpath()
            ear.path = p
            ear.fillColor = darkOrange
            catLayer.addSublayer(ear)
        }

        // 眼睛 + 鼻子 + 胡须
        for ex in [138, 160] {
            let eye = CAShapeLayer()
            eye.path = CGPath(ellipseIn: CGRect(x: ex, y: 88, width: 6, height: 8), transform: nil)
            eye.fillColor = ink
            catLayer.addSublayer(eye)
        }
        let nose = CAShapeLayer()
        nose.path = CGPath(ellipseIn: CGRect(x: 148, y: 78, width: 8, height: 6), transform: nil)
        nose.fillColor = NSColor.systemPink.cgColor
        catLayer.addSublayer(nose)

        // 气泡文字
        let bubbleLayer = CATextLayer()
        bubbleLayer.font = NSFont.systemFont(ofSize: 15, weight: .medium)
        bubbleLayer.fontSize = 15
        bubbleLayer.foregroundColor = NSColor.labelColor.cgColor
        bubbleLayer.alignmentMode = .center
        bubbleLayer.contentsScale = NSScreen.main?.backingScaleFactor ?? 2
        bubbleLayer.frame = CGRect(x: 70, y: catH + 4, width: 240, height: 28)
        container.addSublayer(bubbleLayer)
        bubble = bubbleLayer
        renderMessage(message)

        // 整体行走（无限循环）
        let walk = CABasicAnimation(keyPath: "position.x")
        walk.fromValue = -catW / 2
        walk.toValue = screenWidth + catW / 2
        walk.duration = 9
        walk.repeatCount = .infinity
        walk.timingFunction = CAMediaTimingFunction(name: .linear)
        container.add(walk, forKey: "walk")

        // 身体轻微上下起伏（作用在 catLayer 的 y 上，避免与 walk 冲突）
        let bob = CAKeyframeAnimation(keyPath: "position.y")
        let baseY = catLayer.position.y
        bob.values = [baseY, baseY + 3, baseY, baseY + 3, baseY]
        bob.duration = 0.52
        bob.repeatCount = .infinity
        catLayer.add(bob, forKey: "bob")
    }

    func update(message: String) {
        messageCount += 1
        renderMessage(message)
    }

    private func renderMessage(_ message: String) {
        let clean = message.replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let base = clean.isEmpty ? "微信新消息" : "💬 " + String(clean.prefix(22))
        bubble?.string = messageCount > 1 ? "\(base) · 共 \(messageCount) 条" : base
    }

    func stop() {
        container.removeAllAnimations()
        catLayer.removeAllAnimations()
    }
}

/// 关闭按钮单独放在一个 30×30 的小窗口里：动画浮层本身忽略鼠标事件，
/// 不挡桌面操作；只有这个角标可点，点一下就停止循环并收起两个窗口。
private final class PetCloseWindow: NSWindow {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

class PetAnimationController: NSObject {
    static let shared = PetAnimationController()
    private var window: NSWindow?
    private var closeWindow: NSWindow?
    private var alphaView: AlphaPetView?
    private var videoView: VideoPetView?
    private var fallbackView: PetView?

    func show(message: String) {
        DispatchQueue.main.async {
            // 窗口若被系统隐藏或意外释放，直接重建，避免新消息唤不醒动画
            if self.window == nil || !(self.window?.isVisible ?? false) {
                self.teardown()
                self.play(message: message)
                return
            }
            // 已经在循环播放：只更新顶部消息卡片，不重启动画、不排队
            if let v = self.alphaView {
                v.update(message: message)
                self.bringToFront()
                return
            }
            if let v = self.videoView {
                v.update(message: message)
                self.bringToFront()
                return
            }
            if let p = self.fallbackView {
                p.update(message: message)
                self.bringToFront()
                return
            }
            self.teardown()
            self.play(message: message)
        }
    }

    private func play(message: String) {
        guard let screen = NSScreen.main else { return }
        // 应用被隐藏时新窗口不会显示，先取消隐藏
        if NSApp.isHidden { NSApp.unhide(nil) }

        let alphaDir = Bundle.main.resourceURL?
            .appendingPathComponent("media/cat_alpha")
        let alphaAvailable = (try? FileManager.default
            .contentsOfDirectory(atPath: alphaDir?.path ?? ""))?
            .contains { $0 == "f000.png" } ?? false
        let videoURL = Bundle.main.url(forResource: "cat", withExtension: "mp4",
                                       subdirectory: "media")
            ?? Bundle.main.url(forResource: "cat", withExtension: "mp4")
        let vf = screen.visibleFrame
        let rect: NSRect
        if alphaAvailable || videoURL != nil {
            // 透明背景不再需要浅灰底板，窗口放大让白猫更清楚
            let vw = min(max(vf.width * 0.72, 680), 1300)
            let vh = vw * 9.0 / 16.0
            rect = NSRect(x: vf.midX - vw / 2, y: vf.midY - vh / 2,
                          width: vw, height: vh)
        } else {
            rect = vf
        }

        let w = NSWindow(contentRect: rect,
                         styleMask: [.borderless], backing: .buffered,
                         defer: false, screen: screen)
        w.isOpaque = false
        w.backgroundColor = .clear
        w.level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 1)
        w.ignoresMouseEvents = true
        w.collectionBehavior = [.canJoinAllSpaces, .stationary]
        w.isReleasedWhenClosed = false
        w.hasShadow = false

        let bounds = NSRect(origin: .zero, size: rect.size)
        let view: NSView
        if alphaAvailable, let dir = alphaDir {
            let v = AlphaPetView(frame: bounds, frameDirectory: dir, message: message)
            alphaView = v
            view = v
        } else if let url = videoURL {
            let v = VideoPetView(frame: bounds, videoURL: url, message: message)
            videoView = v
            view = v
        } else {
            let p = PetView(frame: bounds, message: message)
            fallbackView = p
            view = p
        }
        w.contentView = view
        w.orderFrontRegardless()
        window = w
        logAnim("play alpha=\(alphaAvailable) video=\(videoURL != nil)")

        // 独立的关闭角标叠在视频窗口右上角，始终可点
        let side: CGFloat = 30
        let closeX = rect.maxX - side - 12
        let closeY = rect.maxY - side - 12
        let cw = PetCloseWindow(
            contentRect: NSRect(x: closeX, y: closeY,
                                width: side, height: side),
            styleMask: [.borderless], backing: .buffered, defer: false, screen: screen)
        cw.isOpaque = false
        cw.backgroundColor = .clear
        cw.level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 2)
        cw.ignoresMouseEvents = false
        cw.collectionBehavior = [.canJoinAllSpaces, .stationary]
        cw.isReleasedWhenClosed = false
        let host = NSView(frame: NSRect(origin: .zero,
                                        size: NSSize(width: side, height: side)))
        host.wantsLayer = true
        host.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.58).cgColor
        host.layer?.cornerRadius = side / 2
        let btn = NSButton(frame: host.bounds)
        btn.isBordered = false
        btn.attributedTitle = NSAttributedString(string: "✕", attributes: [
            .foregroundColor: NSColor.white,
            .font: NSFont.systemFont(ofSize: 14, weight: .bold),
        ])
        btn.alignment = .center
        btn.target = self
        btn.action = #selector(closeAnimation)
        btn.toolTip = "关闭动画"
        host.addSubview(btn)
        cw.contentView = host
        cw.orderFrontRegardless()
        closeWindow = cw
    }

    private func bringToFront() {
        window?.orderFrontRegardless()
        closeWindow?.orderFrontRegardless()
    }

    /// 用户点 ✕、状态栏右键菜单或 wechatnotifier://closeanim 时调用。
    /// 关闭后下一条新消息会重新弹出，但同一次播放期间不会自动结束。
    @objc func closeAnimation() {
        DispatchQueue.main.async { self.teardown() }
    }

    private func teardown() {
        alphaView?.stop()
        videoView?.stop()
        fallbackView?.stop()
        window?.orderOut(nil)
        closeWindow?.orderOut(nil)
        window = nil
        closeWindow = nil
        alphaView = nil
        videoView = nil
        fallbackView = nil
    }
}

// MARK: - 主面板

// MARK: - 监听对象勾选器

private struct ContactTarget {
    let type: String
    let name: String
    let username: String
    let searchKey: String
    var key: String { type + ":" + username }

    init(type: String, name: String, username: String) {
        self.type = type
        self.name = name
        self.username = username
        self.searchKey = (name + " " + username).lowercased()
    }
}

private let wxConfigDidChange = NSNotification.Name("WXConfigDidChange")
private let wxAutoListenDidChange = NSNotification.Name("WXAutoListenDidChange")
private let autoListenDefaultsKey = "WXAutoListenEnabled"

/// 自动启动监听开关：默认开启；手动点「停止监听」会暂停本次自动启动。
private func autoListenEnabled() -> Bool {
    let d = UserDefaults.standard
    if d.object(forKey: autoListenDefaultsKey) == nil { return true }
    return d.bool(forKey: autoListenDefaultsKey)
}

private func setAutoListenEnabled(_ enabled: Bool) {
    UserDefaults.standard.set(enabled, forKey: autoListenDefaultsKey)
    NotificationCenter.default.post(name: wxAutoListenDidChange, object: nil)
}

/// 从本机微信通讯录加载群/好友，勾选后写回 config.json 的 targets。
private final class TargetPickerController: NSObject,
        NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate {
    private var window: NSWindow!
    private var tableView: NSTableView!
    private var searchField: NSSearchField!
    private var kindControl: NSSegmentedControl!
    private var statusLabel: NSTextField!
    private var all: [ContactTarget] = []
    private var filtered: [ContactTarget] = []
    private var selected: Set<String> = []
    private var legacyNames: [String] = []
    private var loading = false

    func show() {
        ensureDataFiles()
        if window == nil { buildUI() }
        loadSelectionFromConfig()
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        loadContacts()
    }

    private func buildUI() {
        let w: CGFloat = 560
        let h: CGFloat = 540
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: w, height: h),
                          styleMask: [.titled, .closable, .miniaturizable],
                          backing: .buffered, defer: false)
        window.title = "选择监听对象"
        window.isReleasedWhenClosed = false
        window.level = .floating
        let root = NSView(frame: NSRect(x: 0, y: 0, width: w, height: h))
        window.contentView = root

        root.addSubview(makeLabel("列表来自本机微信通讯录，勾选后点「保存」即可，无需手写配置文件。",
                                  frame: NSRect(x: 18, y: h - 42, width: w - 36, height: 20),
                                  size: 11, color: .secondaryLabelColor))

        searchField = NSSearchField(frame: NSRect(x: 18, y: h - 76, width: 330, height: 26))
        searchField.placeholderString = "搜索名称或 username"
        searchField.delegate = self
        root.addSubview(searchField)

        kindControl = NSSegmentedControl(labels: ["全部", "群聊", "好友"],
                                         trackingMode: .selectOne, target: self,
                                         action: #selector(kindChanged(_:)))
        kindControl.frame = NSRect(x: 360, y: h - 76, width: w - 378, height: 26)
        kindControl.selectedSegment = 0
        root.addSubview(kindControl)

        tableView = NSTableView(frame: NSRect(x: 0, y: 0, width: w - 36, height: 100))
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("targets"))
        column.width = w - 52
        tableView.addTableColumn(column)
        tableView.headerView = nil
        tableView.rowHeight = 38
        tableView.selectionHighlightStyle = .none
        tableView.dataSource = self
        tableView.delegate = self
        tableView.target = self
        tableView.doubleAction = #selector(toggleByDoubleClick(_:))
        let scroll = NSScrollView(frame: NSRect(x: 18, y: 96, width: w - 36, height: h - 190))
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = true
        scroll.borderType = .lineBorder
        scroll.documentView = tableView
        root.addSubview(scroll)

        statusLabel = makeLabel("正在读取微信通讯录…",
                                frame: NSRect(x: 18, y: 68, width: w - 36, height: 20),
                                size: 11, color: .secondaryLabelColor)
        root.addSubview(statusLabel)

        root.addSubview(makeLabel("搜索支持名称或 username；双击整行也可勾选。",
                                  frame: NSRect(x: 18, y: 27, width: 300, height: 18),
                                  size: 11, color: .secondaryLabelColor))
        root.addSubview(makeButton("取消", frame: NSRect(x: w - 190, y: 18, width: 84, height: 32),
                                   action: #selector(cancel)))
        let saveBtn = makeButton("保存", frame: NSRect(x: w - 98, y: 18, width: 80, height: 32),
                                 action: #selector(save))
        saveBtn.font = NSFont.systemFont(ofSize: 12, weight: .medium)
        root.addSubview(saveBtn)
    }

    private func makeLabel(_ text: String, frame: NSRect, size: CGFloat,
                           color: NSColor) -> NSTextField {
        let l = NSTextField(labelWithString: text)
        l.frame = frame
        l.font = NSFont.systemFont(ofSize: size)
        l.textColor = color
        l.lineBreakMode = .byTruncatingTail
        return l
    }

    private func makeButton(_ title: String, frame: NSRect, action: Selector) -> NSButton {
        let b = NSButton(title: title, target: self, action: action)
        b.frame = frame
        b.bezelStyle = .rounded
        b.font = NSFont.systemFont(ofSize: 12)
        return b
    }

    // MARK: 数据

    private func loadSelectionFromConfig() {
        selected = []
        legacyNames = []
        guard let data = FileManager.default.contents(atPath: configPath),
              let cfg = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return }
        if let targets = cfg["targets"] as? [[String: Any]] {
            for t in targets {
                let type = (t["type"] as? String) ?? (t["kind"] as? String) ?? ""
                let user = (t["username"] as? String) ?? ""
                if !user.isEmpty {
                    selected.insert((type == "group" ? "group" : "friend") + ":" + user)
                }
                if let n = t["name"] as? String, !n.isEmpty { legacyNames.append(n) }
            }
        }
        for key in ["group_name", "friend_name"] {
            if let n = cfg[key] as? String, !n.isEmpty, !n.hasPrefix("请填写") {
                legacyNames.append(n)
            }
        }
    }

    private func loadContacts() {
        guard let runtime = resolvePython() else {
            loading = false
            statusLabel.stringValue = "缺少 Python 运行环境，请先运行安装包里的「首次设置.command」"
            return
        }
        loading = true
        updateStatus()
        let env = runtimeEnv(runtime)
        let python = runtime.path
        let script = notifyScript
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = runCommand(python, ["-u", script, "list-targets"], env: env)
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.loading = false
                guard let obj = self.parsePayload(result.0) else {
                    self.statusLabel.stringValue = "读取失败：" + String(result.0.prefix(180))
                    return
                }
                if obj["ok"] as? Bool != true {
                    self.statusLabel.stringValue = "读取失败：" + ((obj["error"] as? String) ?? "未知错误")
                    return
                }
                let raw = obj["items"] as? [[String: Any]] ?? []
                self.all = raw.compactMap { dict in
                    guard let name = dict["name"] as? String,
                          let user = dict["username"] as? String else { return nil }
                    return ContactTarget(type: (dict["type"] as? String) == "group" ? "group" : "friend",
                                         name: name, username: user)
                }
                self.all.sort { a, b in
                    if a.type != b.type { return a.type == "group" }
                    return a.name.localizedCompare(b.name) == .orderedAscending
                }
                // 兼容旧的 group_name / friend_name 写法：按名称自动勾上
                for item in self.all where self.legacyNames.contains(item.name) {
                    self.selected.insert(item.key)
                }
                self.applyFilter()
            }
        }
    }

    private func parsePayload(_ raw: String) -> [String: Any]? {
        guard let start = raw.range(of: "{\"ok\"")?.lowerBound else { return nil }
        let tail = String(raw[start...])
        guard let end = tail.lastIndex(of: "}") else { return nil }
        guard let data = String(tail[...end]).data(using: .utf8) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    private func applyFilter() {
        let q = searchField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let kind = kindControl.selectedSegment
        filtered = all.filter { item in
            if kind == 1 && item.type != "group" { return false }
            if kind == 2 && item.type != "friend" { return false }
            return q.isEmpty || item.searchKey.contains(q)
        }
        tableView.reloadData()
        updateStatus()
    }

    private func updateStatus() {
        if loading {
            statusLabel.stringValue = "正在读取微信通讯录…"
            return
        }
        let groups = all.reduce(0) { $0 + ($1.type == "group" && selected.contains($1.key) ? 1 : 0) }
        statusLabel.stringValue = "显示 \(filtered.count) 项 · 已选 \(selected.count) 个"
            + "（群 \(groups) / 好友 \(selected.count - groups)）"
    }

    // MARK: 表格

    func numberOfRows(in tableView: NSTableView) -> Int { filtered.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard row >= 0, row < filtered.count else { return nil }
        let item = filtered[row]
        let width = tableView.bounds.width > 0 ? tableView.bounds.width : 524
        let cell = NSView(frame: NSRect(x: 0, y: 0, width: width, height: 38))

        let check = NSButton(checkboxWithTitle: "", target: self, action: #selector(toggleRow(_:)))
        check.frame = NSRect(x: 8, y: 10, width: 18, height: 18)
        check.tag = row
        check.state = selected.contains(item.key) ? .on : .off
        cell.addSubview(check)

        let badge = makeLabel(item.type == "group" ? "群" : "好友",
                              frame: NSRect(x: 34, y: 11, width: 34, height: 16),
                              size: 10,
                              color: item.type == "group" ? .systemOrange : .systemBlue)
        cell.addSubview(badge)

        let name = makeLabel(item.name,
                             frame: NSRect(x: 74, y: 19, width: width - 82, height: 17),
                             size: 12, color: .labelColor)
        name.font = NSFont.systemFont(ofSize: 12, weight: .medium)
        cell.addSubview(name)

        let uid = makeLabel(item.username,
                            frame: NSRect(x: 74, y: 3, width: width - 82, height: 14),
                            size: 10, color: .secondaryLabelColor)
        uid.toolTip = item.username
        cell.addSubview(uid)
        return cell
    }

    @objc private func toggleRow(_ sender: NSButton) {
        let row = sender.tag
        guard row >= 0, row < filtered.count else { return }
        let key = filtered[row].key
        if sender.state == .on { selected.insert(key) } else { selected.remove(key) }
        updateStatus()
    }

    @objc private func toggleByDoubleClick(_ sender: NSTableView) {
        let row = sender.clickedRow
        guard row >= 0, row < filtered.count else { return }
        let key = filtered[row].key
        if selected.contains(key) { selected.remove(key) } else { selected.insert(key) }
        tableView.reloadData(forRowIndexes: IndexSet(integer: row),
                             columnIndexes: IndexSet(integer: 0))
        updateStatus()
    }

    @objc private func kindChanged(_ sender: NSSegmentedControl) { applyFilter() }

    func controlTextDidChange(_ obj: Notification) { applyFilter() }

    // MARK: 保存

    @objc private func save() {
        let chosen = all.filter { selected.contains($0.key) }
        if chosen.isEmpty {
            let confirm = NSAlert()
            confirm.messageText = "未选择任何对象"
            confirm.informativeText = "保存后将不监听任何会话，确定继续吗？"
            confirm.addButton(withTitle: "继续保存")
            confirm.addButton(withTitle: "返回选择")
            if confirm.runModal() != .alertFirstButtonReturn { return }
        }
        guard let data = FileManager.default.contents(atPath: configPath),
              var cfg = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            let alert = NSAlert()
            alert.messageText = "无法读取 config.json"
            alert.informativeText = configPath
            alert.runModal()
            return
        }
        let old = cfg["targets"] as? [[String: Any]] ?? []
        var newTargets: [[String: Any]] = []
        for item in chosen {
            // 保留原有条目里的 exclude_self 等高级设置
            var entry = old.first { (($0["username"] as? String) ?? "") == item.username } ?? [:]
            entry["type"] = item.type
            entry["name"] = item.name
            entry["username"] = item.username
            newTargets.append(entry)
        }
        cfg["targets"] = newTargets
        cfg["group_name"] = ""
        cfg["friend_name"] = ""
        cfg["group_username"] = ""
        cfg["friend_username"] = ""
        do {
            let out = try JSONSerialization.data(withJSONObject: cfg,
                                                 options: [.prettyPrinted, .sortedKeys])
            try out.write(to: URL(fileURLWithPath: configPath), options: .atomic)
        } catch {
            let alert = NSAlert()
            alert.messageText = "保存失败"
            alert.informativeText = error.localizedDescription
            alert.runModal()
            return
        }
        NotificationCenter.default.post(name: wxConfigDidChange, object: nil)
        window.close()
        applyConfig(count: chosen.count)
    }

    /// 让勾选结果立即生效：停掉旧监听 → 重新初始化游标 → 按需自动重启监听。
    /// 逻辑只放在用户实际操作的这个选择器里，避免两个面板实例重复执行。
    private func applyConfig(count: Int) {
        let wasRunning = !firstPID(runCommand("/usr/bin/pgrep", ["-fl", "wx_notify.py run"]).0).isEmpty
        if wasRunning {
            _ = runCommand("/usr/bin/pkill", ["-f", "wx_notify.py run"])
            Thread.sleep(forTimeInterval: 0.3)
        }
        guard let runtime = resolvePython() else {
            NotificationCenter.default.post(name: wxConfigDidChange, object: nil)
            return
        }
        let python = runtime.path
        let script = notifyScript
        let env = runtimeEnv(runtime)
        statusLabel.stringValue = "已保存，正在应用新配置…"
        DispatchQueue.global(qos: .userInitiated).async {
            let result = runCommand(python, ["-u", script, "init"], env: env)
            let restarted = wasRunning && result.1 == 0
                && relaunchListener(python: python, script: script, env: env)
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: wxConfigDidChange, object: nil)
                let done = NSAlert()
                done.messageText = "已保存 \(count) 个监听对象"
                if result.1 != 0 {
                    done.informativeText = "配置已写入，但游标初始化失败："
                        + String(result.0.prefix(200))
                } else if wasRunning {
                    done.informativeText = restarted
                        ? "新配置已自动生效，监听已重启，无需手动操作。"
                        : "新配置已写入，监听未能自动重启，请点「启动监听」。"
                } else {
                    done.informativeText = "新配置已自动生效，点「启动监听」即可，不会回放历史消息。"
                }
                done.runModal()
            }
        }
    }

    @objc private func cancel() { window.close() }
}

/// 配置变更后独立重启监听进程；引用由全局数组持有，避免被提前释放。
private var detachedListeners: [Process] = []

private func relaunchListener(python: String, script: String,
                              env: [String: String]) -> Bool {
    try? FileManager.default.createDirectory(atPath: logDir, withIntermediateDirectories: true)
    if !FileManager.default.fileExists(atPath: logPath) {
        FileManager.default.createFile(atPath: logPath, contents: nil)
    }
    let handle = FileHandle(forWritingAtPath: logPath)
    handle?.seekToEndOfFile()
    let p = Process()
    p.executableURL = URL(fileURLWithPath: python)
    p.arguments = ["-u", script, "run"]
    p.currentDirectoryURL = URL(fileURLWithPath: dataDir)
    p.environment = env
    if let handle = handle {
        p.standardOutput = handle
        p.standardError = handle
    }
    do {
        try p.run()
        detachedListeners.removeAll { !$0.isRunning }
        detachedListeners.append(p)
        return true
    } catch {
        return false
    }
}

class MainViewController: NSViewController {
    private let panelWidth: CGFloat = 470
    private let panelHeight: CGFloat = 410
    private var statusLabels: [NSTextField] = []
    private var statusDots: [NSTextField] = []
    private var lastNoticeField: NSTextField!
    private var startButton: NSButton!
    private var stopButton: NSButton!
    private var listenerProcess: Process?
    private var picker: TargetPickerController?

    override func loadView() {
        view = NSView(frame: NSRect(x: 0, y: 0, width: panelWidth, height: panelHeight))
        view.wantsLayer = true
        view.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
        buildUI()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        NotificationCenter.default.addObserver(self, selector: #selector(refreshStatus),
                                               name: wxConfigDidChange, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(autoSettingChanged),
                                               name: wxAutoListenDidChange, object: nil)
        refreshStatus()
    }

    @objc private func autoSettingChanged() {
        if autoListenEnabled() { tryAutoStart() }
    }

    private func addLabel(_ text: String, x: CGFloat, y: CGFloat, w: CGFloat, h: CGFloat,
                          size: CGFloat = 12, bold: Bool = false,
                          color: NSColor = .labelColor) -> NSTextField {
        let l = NSTextField(labelWithString: text)
        l.frame = NSRect(x: x, y: y, width: w, height: h)
        l.font = bold ? NSFont.systemFont(ofSize: size, weight: .semibold)
                      : NSFont.systemFont(ofSize: size)
        l.textColor = color
        l.lineBreakMode = .byTruncatingTail
        view.addSubview(l)
        return l
    }

    private func buildUI() {
        let m: CGFloat = 18
        _ = addLabel("状态检查", x: m, y: 372, w: 120, h: 20,
                     size: 12, bold: true)

        let titles = ["微信客户端", "数据库密钥", "监听目标", "游标状态",
                      "Python 环境", "监听进程", "开机自启"]
        for (i, title) in titles.enumerated() {
            let y: CGFloat = 344 - CGFloat(i) * 29
            let dot = NSTextField(labelWithString: "●")
            dot.frame = NSRect(x: m + 2, y: y, width: 14, height: 18)
            dot.font = NSFont.systemFont(ofSize: 11)
            view.addSubview(dot)
            statusDots.append(dot)

            let t = addLabel(title, x: m + 20, y: y, w: 88, h: 18,
                             size: 12, color: .secondaryLabelColor)
            _ = t
            let v = addLabel("检查中…", x: m + 108, y: y, w: panelWidth - 2 * m - 112, h: 18,
                             size: 12)
            statusLabels.append(v)

            // 数据库密钥行：整行可点击运行首次设置（提取/重建密钥）
            if title == "数据库密钥" {
                let btn = NSButton(frame: NSRect(x: m, y: y - 2, width: panelWidth - 2 * m, height: 22))
                btn.title = ""
                btn.bezelStyle = .inline
                btn.isBordered = false
                btn.target = self
                btn.action = #selector(runFirstSetup)
                btn.toolTip = "点击运行首次设置（提取微信数据库密钥），会在终端里打开"
                view.addSubview(btn)
            }
            // 开机自启行：整行可点击切换
            if title == "开机自启" {
                let btn = NSButton(frame: NSRect(x: m, y: y - 2, width: panelWidth - 2 * m, height: 22))
                btn.title = ""
                btn.bezelStyle = .inline
                btn.isBordered = false
                btn.target = self
                btn.action = #selector(toggleAutoStart)
                btn.toolTip = "点击开启/关闭开机自启动"
                view.addSubview(btn)
            }
            // 游标状态行：改配置后点此重新初始化（不回放历史消息）
            if title == "游标状态" {
                let btn = NSButton(frame: NSRect(x: m, y: y - 2, width: panelWidth - 2 * m, height: 22))
                btn.title = ""
                btn.bezelStyle = .inline
                btn.isBordered = false
                btn.target = self
                btn.action = #selector(initCursor)
                btn.toolTip = "点击重新初始化游标（不回放历史消息）"
                view.addSubview(btn)
            }
        }

        let sep2 = NSView(frame: NSRect(x: m, y: 136, width: panelWidth - 2 * m, height: 1))
        sep2.wantsLayer = true
        sep2.layer?.backgroundColor = NSColor.separatorColor.cgColor
        view.addSubview(sep2)

        _ = addLabel("最近通知", x: m, y: 108, w: 120, h: 20,
                     size: 12, bold: true)
        lastNoticeField = addLabel("暂无通知记录", x: m, y: 70, w: panelWidth - 2 * m, h: 34,
                                   size: 11, color: .secondaryLabelColor)
        lastNoticeField.maximumNumberOfLines = 2
        lastNoticeField.lineBreakMode = .byWordWrapping

        // 四个按钮等宽等间距，字体与样式统一
        let gap: CGFloat = 8
        let btnW: CGFloat = (panelWidth - 2 * m - gap * 3) / 4
        let btnY: CGFloat = 18
        let xs = (0..<4).map { m + CGFloat($0) * (btnW + gap) }
        let btnFont = NSFont.systemFont(ofSize: 13, weight: .medium)

        startButton = NSButton(title: "启动监听", target: self, action: #selector(startListener))
        startButton.frame = NSRect(x: xs[0], y: btnY, width: btnW, height: 38)
        startButton.bezelStyle = .rounded
        startButton.font = btnFont
        view.addSubview(startButton)

        stopButton = NSButton(title: "停止监听", target: self, action: #selector(stopListener))
        stopButton.frame = NSRect(x: xs[1], y: btnY, width: btnW, height: 38)
        stopButton.bezelStyle = .rounded
        stopButton.font = btnFont
        view.addSubview(stopButton)

        let refresh = NSButton(title: "刷新状态", target: self, action: #selector(refreshStatus))
        refresh.frame = NSRect(x: xs[2], y: btnY, width: btnW, height: 38)
        refresh.bezelStyle = .rounded
        refresh.font = btnFont
        view.addSubview(refresh)

        let configBtn = NSButton(title: "选择对象", target: self, action: #selector(openTargetPicker))
        configBtn.frame = NSRect(x: xs[3], y: btnY, width: btnW, height: 38)
        configBtn.toolTip = "从微信好友和群列表里勾选监听对象"
        configBtn.bezelStyle = .rounded
        configBtn.font = btnFont
        view.addSubview(configBtn)
    }

    // MARK: 状态检查

    /// 配置里真正填了名字/账号的监听对象，过滤默认模板的空占位项。
    private func configuredTargetNames() -> [String] {
        var names: [String] = []
        guard let data = FileManager.default.contents(atPath: configPath),
              let cfg = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return names
        }
        if let targets = cfg["targets"] as? [[String: Any]], !targets.isEmpty {
            for t in targets {
                let type = (t["type"] as? String) ?? ""
                let name = ((t["name"] as? String) ?? "").trimmingCharacters(in: .whitespaces)
                let user = ((t["username"] as? String) ?? "").trimmingCharacters(in: .whitespaces)
                let display = name.isEmpty ? user : name
                if display.isEmpty || display.hasPrefix("请填写") { continue }
                names.append((type == "group" ? "群·" : "好友·") + display)
            }
        } else {
            for (key, prefix) in [("group_name", "群·"), ("friend_name", "好友·")] {
                let v = ((cfg[key] as? String) ?? "").trimmingCharacters(in: .whitespaces)
                if !v.isEmpty && !v.hasPrefix("请填写") { names.append(prefix + v) }
            }
        }
        return names
    }

    /// 微信「退出登录」后进程仍在，且仍持有 wxid_* 目录下的 MMKV/config 缓存，
    /// 但不再持有消息库与 login_config。只有真正登录后才会打开这两类文件，
    /// 因此用它们作为已登录信号，避免退登后误判。
    private func wechatLoginState(pid: String) -> String {
        guard !pid.isEmpty else { return "未登录" }
        let out = runCommand("/usr/sbin/lsof", ["-nP", "-p", pid, "-Fn"]).0
        let loggedIn = out.split(separator: "\n").contains { line in
            guard line.hasPrefix("n/") else { return false }
            guard let range = line.range(of: "/xwechat_files/wxid_") else { return false }
            let tail = String(line[range.lowerBound...])
            // 登录后才持有的信号：login_configv2 本体，或消息库主文件 .db
            // （排除 -shm/-wal），退登后残留的 MMKV/key_info 不算。
            if tail.contains("/config/login_configv2") { return true }
            guard let msgRange = tail.range(of: "/db_storage/message/") else { return false }
            let file = String(tail[msgRange.upperBound...])
            return file.hasSuffix(".db") && !file.contains("-shm") && !file.contains("-wal")
        }
        return loggedIn ? "已登录" : "未登录"
    }

    private func checkStates() -> [StatusItem] {
        var items: [StatusItem] = []

        let wechatPID = firstPID(runCommand("/usr/bin/pgrep", ["-x", "WeChat"]).0)
        let wechatValue: String
        if wechatPID.isEmpty {
            wechatValue = "未运行"
        } else {
            wechatValue = "运行中 (PID \(wechatPID)) · \(wechatLoginState(pid: wechatPID))"
        }
        items.append(StatusItem(title: "微信客户端",
                                value: wechatValue,
                                ok: !wechatPID.isEmpty))

        var keyValue = "未提取 · 点本行一键设置（需重签名微信并扫码）"
        var keyOK = false
        if let data = FileManager.default.contents(atPath: keysPath),
           let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            let count = json.keys.filter { !$0.hasPrefix("_") }.count
            if count > 0 {
                keyValue = "已就绪 (\(count) 个库密钥)"
                keyOK = true
            }
        }
        items.append(StatusItem(title: "数据库密钥", value: keyValue, ok: keyOK))

        let names = configuredTargetNames()
        let targetValue = names.isEmpty ? "未配置" : names.joined(separator: "、")
        if targetValue.count > 34 {
            let prefix = String(targetValue.prefix(33))
            items.append(StatusItem(title: "监听目标", value: prefix + "…", ok: true))
        } else {
            items.append(StatusItem(title: "监听目标", value: targetValue, ok: !names.isEmpty))
        }

        var cursorCount = 0
        if let data = FileManager.default.contents(atPath: statePath),
           let state = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
           let cursors = state["cursors"] as? [String: Any] {
            cursorCount = cursors.count
        }
        if cursorCount > 0 {
            items.append(StatusItem(title: "游标状态",
                                    value: "已初始化 (\(cursorCount) 个目标)", ok: true))
        } else if !names.isEmpty {
            items.append(StatusItem(title: "游标状态",
                                    value: "启动后自动初始化（不回放历史）", ok: true))
        } else {
            items.append(StatusItem(title: "游标状态",
                                    value: "未初始化（请先选择对象）", ok: false))
        }

        let runtime = resolvePython()
        items.append(StatusItem(title: "Python 环境",
                                value: runtime.map { "正常（\($0.label)）" }
                                    ?? "缺少运行时，请运行「首次设置」",
                                ok: runtime != nil))

        let listenerPID = firstPID(runCommand("/usr/bin/pgrep", ["-fl", "wx_notify.py run"]).0)
        items.append(StatusItem(title: "监听进程",
                                value: listenerPID.isEmpty ? "未运行" : "运行中 (PID \(listenerPID))",
                                ok: !listenerPID.isEmpty))

        let autoStart = loginItemEnabled()
        items.append(StatusItem(title: "开机自启",
                                value: autoStart ? "已启用" : "未启用（点此开启）",
                                ok: autoStart))
        return items
    }

    private func lastNotice() -> String {
        guard let data = FileManager.default.contents(atPath: signalPath),
              let text = String(data: data, encoding: .utf8) else { return "暂无通知记录" }
        let lines = text.split(separator: "\n").filter { !$0.isEmpty }
        guard let last = lines.last,
              let obj = (try? JSONSerialization.jsonObject(with: last.data(using: .utf8)!)) as? [String: Any],
              let body = obj["body"] as? String else { return "暂无通知记录" }
        let ts = (obj["ts"] as? NSNumber)?.doubleValue ?? 0
        let date = Date(timeIntervalSince1970: ts)
        let fmt = DateFormatter()
        fmt.dateFormat = "MM-dd HH:mm:ss"
        return "\(fmt.string(from: date))  \(body.prefix(60))"
    }

    @objc func refreshStatus() {
        // 视图尚未加载时（如 AppDelegate 提前调用）直接跳过，避免访问未初始化的 outlet
        guard isViewLoaded, statusLabels.count >= 7 else { return }
        let items = checkStates()
        for (i, item) in items.enumerated() {
            guard i < statusLabels.count, i < statusDots.count else { break }
            statusLabels[i].stringValue = item.value
            if item.title == "开机自启" {
                statusLabels[i].toolTip = "点击开启/关闭开机自启动"
            } else if item.title == "游标状态" {
                statusLabels[i].toolTip = "点击重新初始化游标（不回放历史消息）"
            } else {
                statusLabels[i].toolTip = item.value
            }
            statusDots[i].textColor = item.ok ? .systemGreen : .systemRed
        }
        lastNoticeField.stringValue = lastNotice()

        let listenerRunning = !firstPID(runCommand("/usr/bin/pgrep", ["-fl", "wx_notify.py run"]).0).isEmpty
        startButton.isEnabled = !listenerRunning
        stopButton.isEnabled = listenerRunning
    }

    // MARK: 按钮操作

    /// 供 open "wechatnotifier://start" 等外部入口复用面板里的启动逻辑。
    func startListening() { launchListener(automatic: false) }

    /// 状态齐备就自动拉起监听；监听器意外退出后也会自愈重启。
    func tryAutoStart() {
        guard autoListenEnabled() else { return }
        if !firstPID(runCommand("/usr/bin/pgrep", ["-fl", "wx_notify.py run"]).0).isEmpty { return }
        let wechatPID = firstPID(runCommand("/usr/bin/pgrep", ["-x", "WeChat"]).0)
        guard !wechatPID.isEmpty else { return }
        guard let data = FileManager.default.contents(atPath: keysPath),
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              json.keys.filter({ !$0.hasPrefix("_") }).count > 0 else { return }
        guard !configuredTargetNames().isEmpty else { return }
        guard resolvePython() != nil else { return }
        logAutoStart("conditions ready, auto start listener")
        launchListener(automatic: true)
    }

    @objc private func startListener() { launchListener(automatic: false) }

    private func launchListener(automatic: Bool) {
        // 没有监听目标时，监听器会立刻退出（"没有配置监听目标"），用户看到的就是
        // 点了「启动监听」毫无反应。手动启动时直接给出明确指引，并打开选择对象窗口。
        if configuredTargetNames().isEmpty {
            if automatic { return }
            let alert = NSAlert()
            alert.messageText = "还没有选择监听对象"
            alert.informativeText = "请先点右下角「选择对象」，从微信好友/群里勾选要通知的对象并保存，然后再点「启动监听」。"
            alert.addButton(withTitle: "去选择对象")
            alert.addButton(withTitle: "取消")
            if alert.runModal() == .alertFirstButtonReturn {
                openTargetPicker()
            }
            return
        }
        if !automatic { setAutoListenEnabled(true) }
        let existing = firstPID(runCommand("/usr/bin/pgrep", ["-fl", "wx_notify.py run"]).0)
        if !existing.isEmpty {
            refreshStatus()
            return
        }
        guard let runtime = resolvePython() else {
            if automatic {
                logAutoStart("auto start skipped: no python runtime")
                return
            }
            let alert = NSAlert()
            alert.messageText = "缺少 Python 运行环境"
            alert.informativeText = "请双击安装包里的「首次设置.command」安装依赖，然后重启本应用。"
            alert.runModal()
            return
        }
        try? FileManager.default.createDirectory(atPath: logDir, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: logPath, contents: nil)
        let handle = FileHandle(forWritingAtPath: logPath)
        handle?.seekToEndOfFile()

        let p = Process()
        p.executableURL = URL(fileURLWithPath: runtime.path)
        p.arguments = ["-u", notifyScript, "run"]
        p.currentDirectoryURL = URL(fileURLWithPath: dataDir)
        p.environment = runtimeEnv(runtime)
        if let handle = handle {
            p.standardOutput = handle
            p.standardError = handle
        }
        do {
            try p.run()
            listenerProcess = p
        } catch {
            if automatic {
                logAutoStart("auto start failed: \(error.localizedDescription)")
                return
            }
            let alert = NSAlert()
            alert.messageText = "启动失败"
            alert.informativeText = error.localizedDescription
            alert.runModal()
            return
        }
        Thread.sleep(forTimeInterval: 0.6)
        refreshStatus()
    }

    @objc private func stopListener() {
        // 手动停止 = 暂停自动启动，避免刚停掉又被自动检查拉起来
        setAutoListenEnabled(false)
        listenerProcess?.terminate()
        listenerProcess = nil
        _ = runCommand("/usr/bin/pkill", ["-f", "wx_notify.py run"])
        Thread.sleep(forTimeInterval: 0.4)
        refreshStatus()
    }

    @objc private func openTargetPicker() {
        ensureDataFiles()
        if picker == nil { picker = TargetPickerController() }
        picker?.show()
    }

    /// 从 App 内置资源写出首次设置脚本到用户目录，再用终端打开。
    /// 本机生成的文件不带 com.apple.quarantine，绕开 Gatekeeper 对下载脚本的拦截。
    @objc private func runFirstSetup() {
        // 先说明流程，避免用户面对终端时不知所措
        let guide = NSAlert()
        guide.messageText = "首次设置 · 提取微信数据库密钥"
        guide.informativeText = "点击「继续」后会打开终端，跟着提示一步步操作即可：\n\n" +
            "1. 确认重签名微信（输入一次电脑密码）\n" +
            "2. 微信重启后，脚本会先挂好调试器\n" +
            "3. 终端出现「现在请扫码登录」时，扫一次码\n" +
            "4. 登录瞬间自动提取密钥，全程约 1-3 分钟\n\n" +
            "⚠️ 关键：等终端提示出现后再扫码，扫早了会抓不到。\n" +
            "只需运行这一次，之后微信更新一般也无需重做。"
        guide.addButton(withTitle: "继续")
        guide.addButton(withTitle: "取消")
        if guide.runModal() != .alertFirstButtonReturn { return }

        ensureDataFiles()
        let fm = FileManager.default
        let bundled = resourceDir + "/setup/首次设置.command"
        let local = dataDir + "/首次设置.command"
        guard fm.fileExists(atPath: bundled) else {
            let alert = NSAlert()
            alert.messageText = "找不到首次设置脚本"
            alert.informativeText = "请重新从 DMG 安装 WeChatNotifier.app。"
            alert.runModal()
            return
        }
        try? fm.removeItem(atPath: local)
        do {
            try fm.copyItem(atPath: bundled, toPath: local)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: local)
        } catch {
            let alert = NSAlert()
            alert.messageText = "无法准备首次设置脚本"
            alert.informativeText = error.localizedDescription
            alert.runModal()
            return
        }
        _ = runCommand("/usr/bin/xattr", ["-d", "com.apple.quarantine", local])
        if !NSWorkspace.shared.open(URL(fileURLWithPath: local)) {
            _ = runCommand("/usr/bin/open", ["-a", "Terminal", local])
        }
    }

    /// 重新初始化游标：只记录当前最新消息位置，不回放历史。
    @objc private func initCursor() {
        let running = !firstPID(runCommand("/usr/bin/pgrep", ["-fl", "wx_notify.py run"]).0).isEmpty
        if running {
            let alert = NSAlert()
            alert.messageText = "请先停止监听"
            alert.informativeText = "监听运行中重置游标会与进程内的旧状态冲突。请先点「停止监听」，再点击「游标状态」这一行。"
            alert.runModal()
            return
        }
        guard statusLabels.count >= 4, let runtime = resolvePython() else { return }
        statusLabels[3].stringValue = "正在初始化游标…"
        let env = runtimeEnv(runtime)
        let python = runtime.path
        let script = notifyScript
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = runCommand(python, ["-u", script, "init"], env: env)
            DispatchQueue.main.async {
                guard let self = self else { return }
                if result.1 != 0 {
                    let alert = NSAlert()
                    alert.messageText = "初始化失败"
                    alert.informativeText = String(result.0.prefix(400))
                    alert.runModal()
                }
                self.refreshStatus()
            }
        }
    }

    @objc private func toggleAutoStart() {
        guard #available(macOS 13.0, *) else { return }
        let service = SMAppService.mainApp
        if service.status == .enabled || service.status == .requiresApproval {
            try? service.unregister()
        } else {
            do {
                try service.register()
            } catch {
                let alert = NSAlert()
                alert.messageText = "开启开机自启失败"
                alert.informativeText = error.localizedDescription
                alert.runModal()
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            self?.refreshStatus()
        }
    }

    // MARK: 通知信号监听

}

// MARK: - 通知信号监听（独立于视图，应用启动即工作）

class SignalMonitor: NSObject {
    private var handle: FileHandle?
    private var offset: UInt64 = 0
    private var source: DispatchSourceFileSystemObject?
    var onSignal: ((String) -> Void)?

    func start() {
        try? FileManager.default.createDirectory(atPath: signalDir, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: signalPath, contents: nil)
        guard let h = FileHandle(forReadingAtPath: signalPath) else { return }
        handle = h
        h.seekToEndOfFile()
        offset = (try? h.offset()) ?? 0

        let src = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: h.fileDescriptor, eventMask: [.write, .extend, .rename], queue: .main)
        src.setEventHandler { [weak self] in self?.readNewSignals() }
        src.resume()
        source = src
    }

    private func readNewSignals() {
        guard let h = handle else { return }
        let attrs = try? FileManager.default.attributesOfItem(atPath: signalPath)
        let size = (attrs?[.size] as? NSNumber)?.uint64Value ?? 0
        if size < offset { offset = 0 }

        h.seek(toFileOffset: offset)
        let data = h.readDataToEndOfFile()
        offset += UInt64(data.count)
        guard let text = String(data: data, encoding: .utf8), !text.isEmpty else { return }

        for line in text.split(separator: "\n") where !line.isEmpty {
            guard let obj = (try? JSONSerialization.jsonObject(with: line.data(using: .utf8)!)) as? [String: Any],
                  let body = obj["body"] as? String else { continue }
            onSignal?(body)
        }
    }

    deinit { source?.cancel() }
}

// MARK: - AppDelegate

/// 让滚动视图的文档从左上角开始排版，窗口打开时停在内容顶部。
private class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

/// 只允许一个实例常驻状态栏。优先保留 /Applications 的正式安装；
/// 从 DMG 卷或项目目录误启的副本会被终止，避免多个猫头图标与重复监听。
private func enforceSingleInstance() -> Bool {
    let bundleID = Bundle.main.bundleIdentifier ?? agentLabel
    let others = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
        .filter { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }
    guard !others.isEmpty else { return true }

    let officialMarker = "/Applications/WeChatNotifier.app/"
    let myIsOfficial = Bundle.main.bundlePath.contains("/Applications/WeChatNotifier.app/")
    // bundleURL 可能是符号解析后的路径，用 executableURL + contains 做宽松匹配
    let officialRunning = others.contains { app in
        let p = app.executableURL?.path ?? app.bundleURL?.path ?? ""
        return p.contains(officialMarker)
    }

    if !myIsOfficial && officialRunning {
        logAutoStart("duplicate non-official instance at \(Bundle.main.bundlePath), quitting")
        return false
    }
    if myIsOfficial {
        for app in others {
            logAutoStart("terminating duplicate at \(app.executableURL?.path ?? "unknown")")
            app.terminate()
        }
        return true
    }
    // 两个都不是正式安装：先到先得，后来者退出，避免状态栏出现多个图标
    logAutoStart("multiple non-official instances, quitting later one")
    return false
}

class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private var popover: NSPopover!
    private let mainVC = MainViewController()
    private let signalMonitor = SignalMonitor()
    // 状态栏图标可能被刘海屏遮挡，需要一个独立窗口作为兜底入口
    private var fallbackWindow: NSWindow?
    private lazy var windowVC = MainViewController()
    private var urlPicker: TargetPickerController?
    private var autoTimer: Timer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        // 单实例保护：多个副本（/Applications、项目目录、DMG 卷）同时启动会
        // 在状态栏注册多个图标、并各自弹动画。只保留 /Applications 的正式实例。
        guard enforceSingleInstance() else {
            NSApp.terminate(nil)
            return
        }
        let firstLaunch = !FileManager.default.fileExists(atPath: configPath)
        ensureDataFiles()
        signalMonitor.onSignal = { [weak self] body in
            PetAnimationController.shared.show(message: body)
            self?.mainVC.refreshStatus()
        }
        signalMonitor.start()
        // 每 2.5 秒自动检查状态：刷新面板显示（含微信登录状态），
        // 条件齐备就启动监听，监听意外退出也会自动拉起
        autoTimer = Timer.scheduledTimer(withTimeInterval: 2.5, repeats: true) { [weak self] _ in
            self?.mainVC.refreshStatus()
            self?.mainVC.tryAutoStart()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            self?.mainVC.tryAutoStart()
        }
        // 自动注册开机自启（仅当尚未注册时）
        if #available(macOS 13.0, *) {
            let s = SMAppService.mainApp
            if s.status == .notRegistered || s.status == .notFound {
                do {
                    try s.register()
                    logAutoStart("register success")
                } catch {
                    logAutoStart("register failed: \(error.localizedDescription)")
                }
            } else {
                logAutoStart("status already: \(s.status.rawValue)")
            }
        }
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            // 用白猫图片替换原来的 🐱 emoji，彩色图在深浅菜单栏都清晰
            if let iconURL = Bundle.main.url(forResource: "status_cat", withExtension: "png"),
               let icon = NSImage(contentsOf: iconURL) {
                icon.size = NSSize(width: 20, height: 20)
                icon.isTemplate = false
                button.image = icon
                button.title = ""
            } else {
                button.title = "🐱"
                button.font = NSFont.systemFont(ofSize: 15)
            }
            button.target = self
            button.action = #selector(togglePopover)
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            button.toolTip = "微信消息通知（左键打开面板 · 右键关闭猫动画）"
        }

        popover = NSPopover()
        popover.contentSize = NSSize(width: 470, height: 410)
        popover.behavior = .transient
        popover.contentViewController = mainVC

        // 仅当设置环境变量 WX_SHOW_PANEL=1 时启动时自动弹出（用于验证，默认关闭）
        if ProcessInfo.processInfo.environment["WX_SHOW_PANEL"] == "1" {
            popover.behavior = .applicationDefined
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                guard let self = self, let button = self.statusItem.button else { return }
                self.mainVC.refreshStatus()
                self.popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
                NSApp.activate(ignoringOtherApps: true)
            }
        }

        // 全新安装第一次启动时直接显示窗口，避免用户找不到状态栏入口；
        // 开机自启时 config.json 已存在，不会打扰用户。
        if firstLaunch || ProcessInfo.processInfo.environment["WX_SHOW_WINDOW"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                self?.showMainWindow("first-launch-or-env")
            }
        }
    }

    @objc private func togglePopover() {
        guard let button = statusItem.button else { return }
        // 右键：即使浮层角标不方便点，也能随时把循环动画关掉
        if NSApp.currentEvent?.type == .rightMouseUp {
            let menu = NSMenu()
            let openItem = NSMenuItem(title: "打开主面板",
                                      action: #selector(showMenuPanel), keyEquivalent: "")
            openItem.target = self
            menu.addItem(openItem)
            let autoItem = NSMenuItem(
                title: autoListenEnabled() ? "自动启动监听：已开启（点此暂停）"
                                           : "自动启动监听：已暂停（点此恢复）",
                action: #selector(toggleAutoListen), keyEquivalent: "")
            autoItem.target = self
            menu.addItem(autoItem)
            let closeItem = NSMenuItem(title: "关闭猫动画",
                                       action: #selector(PetAnimationController.closeAnimation),
                                       keyEquivalent: "")
            closeItem.target = PetAnimationController.shared
            menu.addItem(closeItem)
            menu.addItem(NSMenuItem.separator())
            let quitItem = NSMenuItem(title: "退出程序",
                                      action: #selector(quitApp),
                                      keyEquivalent: "q")
            quitItem.target = self
            menu.addItem(quitItem)
            menu.popUp(positioning: nil, at: NSPoint(x: 0, y: 0), in: button)
            return
        }
        if popover.isShown {
            popover.performClose(nil)
        } else {
            mainVC.refreshStatus()
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    @objc private func showMenuPanel() { showMainWindow("status-menu") }

    @objc private func toggleAutoListen() {
        setAutoListenEnabled(!autoListenEnabled())
        logAutoStart(autoListenEnabled() ? "menu: auto listen on" : "menu: auto listen off")
        if autoListenEnabled() { mainVC.tryAutoStart() }
    }

    /// 退出：停掉动画与后台监听进程，状态栏图标随即消失。
    /// 用 SIGTERM 给 wx_notify.py 清理游标的机会，避免下次启动重复通知。
    @objc private func quitApp() {
        PetAnimationController.shared.closeAnimation()
        // 同步等 pkill 结束，确保退出前监听进程已停止
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
        task.arguments = ["-f", "wx_notify.py run"]
        try? task.run()
        task.waitUntilExit()
        NSApp.terminate(nil)
    }

    /// 兜底入口：双击 App 图标 / 打开 wechatnotifier://show 时显示一个居中窗口。
    /// 菜单栏图标被刘海屏隐藏时，用户依然能看到并操作界面。
    private func showMainWindow(_ source: String) {
        logPanel("showMainWindow via \(source)")
        if fallbackWindow == nil {
            let docW: CGFloat = 470
            let docH: CGFloat = 410
            // 窗口不超过屏幕可用高度；高度不够时由滚动条补齐
            let screenH = NSScreen.main?.visibleFrame.height ?? 900
            let contentH = min(docH, screenH - 68)
            let w = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: docW, height: contentH),
                styleMask: [.titled, .closable, .miniaturizable, .resizable],
                backing: .buffered, defer: false)
            w.title = "微信消息通知"
            w.isReleasedWhenClosed = false
            w.minSize = NSSize(width: docW, height: 300)

            _ = windowVC.view  // 触发 loadView / viewDidLoad
            let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: docW, height: contentH))
            scroll.hasVerticalScroller = true
            scroll.autohidesScrollers = true
            scroll.drawsBackground = true
            scroll.backgroundColor = .windowBackgroundColor
            scroll.borderType = .noBorder
            let doc = FlippedView(frame: NSRect(x: 0, y: 0, width: docW, height: docH))
            windowVC.view.frame = doc.bounds
            doc.addSubview(windowVC.view)
            scroll.documentView = doc
            scroll.contentView.scroll(to: .zero)
            w.contentView = scroll

            w.level = .floating
            w.center()
            fallbackWindow = w
        }
        windowVC.refreshStatus()
        fallbackWindow?.center()
        NSApp.activate(ignoringOtherApps: true)
        fallbackWindow?.makeKeyAndOrderFront(nil)
    }

    /// 在访达里再次双击 App（或用 open -a）时调用
    func applicationShouldHandleReopen(_ sender: NSApplication,
                                       hasVisibleWindows flag: Bool) -> Bool {
        showMainWindow("reopen")
        return true
    }

    /// 备用入口：open "wechatnotifier://show" 打开面板，
    /// open "wechatnotifier://picker" 直接打开好友/群勾选器。
    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls where url.scheme?.lowercased() == "wechatnotifier" {
            if url.host?.lowercased() == "picker" {
                if urlPicker == nil { urlPicker = TargetPickerController() }
                urlPicker?.show()
                return
            }
            if url.host?.lowercased() == "start" {
                mainVC.startListening()
                return
            }
            if url.host?.lowercased() == "closeanim" {
                PetAnimationController.shared.closeAnimation()
                return
            }
            showMainWindow("url-scheme")
            return
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        _ = runCommand("/usr/bin/pkill", ["-f", "wx_notify.py run"])
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
