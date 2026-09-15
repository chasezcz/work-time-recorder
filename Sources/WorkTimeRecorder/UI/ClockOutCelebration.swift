import AppKit
import QuartzCore
import WorkTimeCore

/// 下班庆祝：在所有屏幕最上层播放烟花并显示“下班快乐！今日工作 X 小时 X 分钟！”。
///
/// 窗口不接收鼠标事件（点击会穿透到下方应用），约 7 秒后自动淡出。
@MainActor
final class ClockOutCelebrationPresenter {
    static let shared = ClockOutCelebrationPresenter()

    private var windows: [NSWindow] = []
    private var dismissTask: DispatchWorkItem?

    private init() {}

    func celebrate(workedSeconds: TimeInterval) {
        dismiss(animated: false)

        let contentViews = NSScreen.screens.map { _ in
            Self.makeContentView(workedSeconds: workedSeconds)
        }
        guard !contentViews.isEmpty else { return }

        for (screen, contentView) in zip(NSScreen.screens, contentViews) {
            let window = Self.makeWindow(frame: screen.frame, contentView: contentView)
            windows.append(window)
        }

        for window in windows {
            window.alphaValue = 0
            window.orderFrontRegardless()
        }

        let entering = windows
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.35
            for window in entering {
                window.animator().alphaValue = 1
            }
        }

        let task = DispatchWorkItem { [weak self] in
            Task { @MainActor in
                self?.dismiss(animated: true)
            }
        }
        dismissTask = task
        DispatchQueue.main.asyncAfter(deadline: .now() + 7, execute: task)
    }

    /// 构建庆祝内容视图（供展示与自检复用）。
    static func makeContentView(workedSeconds: TimeInterval) -> NSView {
        CelebrationContentView(
            title: "下班快乐！",
            subtitle: "今日工作 \(DurationFormat.longText(workedSeconds))！"
        )
    }

    // MARK: - 私有

    private static func makeWindow(frame: NSRect, contentView: NSView) -> NSWindow {
        let window = NSWindow(
            contentRect: frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.level = .screenSaver
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        window.ignoresMouseEvents = true
        window.isReleasedWhenClosed = false
        contentView.frame = NSRect(origin: .zero, size: frame.size)
        window.contentView = contentView
        return window
    }

    private func dismiss(animated: Bool) {
        dismissTask?.cancel()
        dismissTask = nil

        let closing = windows
        windows = []
        guard !closing.isEmpty else { return }

        if animated {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.35
                for window in closing {
                    window.animator().alphaValue = 0
                }
            } completionHandler: {
                for window in closing {
                    window.orderOut(nil)
                    window.close()
                }
            }
        } else {
            for window in closing {
                window.orderOut(nil)
                window.close()
            }
        }
    }
}

/// 庆祝内容：整屏烟花画布 + 上方居中的两行文案。
private final class CelebrationContentView: NSView {
    private let titleLabel: NSTextField
    private let subtitleLabel: NSTextField
    private let fireworksView = FireworksView()

    init(title: String, subtitle: String) {
        self.titleLabel = Self.makeTextLabel(title, fontSize: 84, weight: .bold, alpha: 1)
        self.subtitleLabel = Self.makeTextLabel(subtitle, fontSize: 42, weight: .semibold, alpha: 0.97)

        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.withAlphaComponent(0.40).cgColor
        translatesAutoresizingMaskIntoConstraints = false
        layoutContent()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    private func layoutContent() {
        // 烟花铺满整块屏幕，文字叠在其上，保证多栏显示仍可读。
        addSubview(fireworksView)

        let textGuide = NSView()
        textGuide.translatesAutoresizingMaskIntoConstraints = false
        addSubview(textGuide)

        let textStack = UI.verticalStack(spacing: 18)
        textStack.alignment = .centerX
        textStack.addArrangedSubview(titleLabel)
        textStack.addArrangedSubview(subtitleLabel)
        addSubview(textStack)

        NSLayoutConstraint.activate([
            fireworksView.leadingAnchor.constraint(equalTo: leadingAnchor),
            fireworksView.trailingAnchor.constraint(equalTo: trailingAnchor),
            fireworksView.topAnchor.constraint(equalTo: topAnchor),
            fireworksView.bottomAnchor.constraint(equalTo: bottomAnchor),

            textGuide.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 40),
            textGuide.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -40),
            textGuide.topAnchor.constraint(equalTo: topAnchor),
            textGuide.heightAnchor.constraint(equalTo: heightAnchor, multiplier: 0.36),

            textStack.centerXAnchor.constraint(equalTo: textGuide.centerXAnchor),
            textStack.centerYAnchor.constraint(equalTo: textGuide.centerYAnchor)
        ])
    }

    private static func makeTextLabel(
        _ text: String,
        fontSize: CGFloat,
        weight: NSFont.Weight,
        alpha: CGFloat
    ) -> NSTextField {
        let label = UI.label(
            text,
            font: Fonts.rounded(fontSize, weight),
            color: NSColor.white.withAlphaComponent(alpha),
            alignment: .center
        )
        label.maximumNumberOfLines = 1
        label.lineBreakMode = .byTruncatingTail
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.55)
        shadow.shadowBlurRadius = 18
        shadow.shadowOffset = NSSize(width: 0, height: -3)
        label.shadow = shadow
        return label
    }
}

/// 烟花画布：持续从屏幕下方发射“火箭”并爆出彩色粒子。
final class FireworksView: NSView {
    private var timer: Timer?
    private var isRunning = false
    private var launchIndex = 0

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            startIfNeeded()
        } else {
            timer?.invalidate()
            timer = nil
            isRunning = false
        }
    }

    private func startIfNeeded() {
        guard !isRunning else { return }
        isRunning = true

        // 开场连放两发，进入画面即有烟花。
        spawnFirework()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            Task { @MainActor in
                self?.spawnFirework()
            }
        }

        let timer = Timer(timeInterval: 0.60, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.spawnFirework()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func spawnFirework() {
        let bounds = bounds
        guard bounds.width > 60, bounds.height > 60 else { return }

        // 上下交替爆炸，保证整块屏幕始终有烟花，而不是集中在某一半。
        let targetX = bounds.width * CGFloat.random(in: 0.08...0.92)
        let lowerHalf = launchIndex % 2 == 0
        launchIndex += 1
        let targetY = bounds.height * CGFloat.random(in: lowerHalf ? 0.12...0.45 : 0.55...0.88)
        let start = CGPoint(x: targetX, y: 0)
        let target = CGPoint(x: targetX, y: targetY)
        let colors = Array(Self.palette.shuffled().prefix(3))
        let primary = colors[0]

        let trail = Self.makeTrailLayer(from: start, to: target, color: primary)
        layer?.addSublayer(trail)

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.55) { [weak self] in
            Task { @MainActor in
                guard let self, let host = self.layer else { return }
                let burst = Self.makeBurstLayer(at: target, colors: colors)
                host.addSublayer(burst)

                // 只发射一瞬间，随后让已在空中的粒子自然消散。
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.10) {
                    burst.birthRate = 0
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) {
                    burst.removeFromSuperlayer()
                }
            }
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) {
            trail.removeFromSuperlayer()
        }

        // 偶尔补一发，让画面更热闹但不过度密集。
        if [true, false, false, false].randomElement() == true {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.14) { [weak self] in
                Task { @MainActor in
                    guard let self, self.window != nil else { return }
                    let secondTargetX = self.bounds.width * CGFloat.random(in: 0.08...0.92)
                    let secondTargetY = self.bounds.height * CGFloat.random(in: lowerHalf ? 0.55...0.90 : 0.10...0.46)
                    let secondColors = Array(Self.palette.shuffled().prefix(3))
                    let secondTrail = Self.makeTrailLayer(
                        from: CGPoint(x: secondTargetX, y: 0),
                        to: CGPoint(x: secondTargetX, y: secondTargetY),
                        color: secondColors[0]
                    )
                    self.layer?.addSublayer(secondTrail)

                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.55) {
                        guard let host = self.layer else { return }
                        let burst = Self.makeBurstLayer(at: CGPoint(x: secondTargetX, y: secondTargetY), colors: secondColors)
                        host.addSublayer(burst)
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.10) {
                            burst.birthRate = 0
                        }
                        DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) {
                            burst.removeFromSuperlayer()
                        }
                    }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) {
                        secondTrail.removeFromSuperlayer()
                    }
                }
            }
        }
    }

    private static func makeTrailLayer(from start: CGPoint, to end: CGPoint, color: CGColor) -> CAEmitterLayer {
        let rocketCell = CAEmitterCell()
        rocketCell.contents = starImage
        rocketCell.color = color
        rocketCell.name = "rocket"
        rocketCell.birthRate = 70
        rocketCell.lifetime = 1.0
        rocketCell.lifetimeRange = 0.2
        rocketCell.velocity = 26
        rocketCell.velocityRange = 14
        rocketCell.emissionLongitude = .pi / 2
        rocketCell.emissionRange = 0.28
        rocketCell.scale = 0.07
        rocketCell.scaleRange = 0.03
        rocketCell.scaleSpeed = 0.01
        rocketCell.alphaSpeed = 0
        rocketCell.yAcceleration = -300
        rocketCell.xAcceleration = CGFloat.random(in: -50...50)

        let hotCell = CAEmitterCell()
        hotCell.contents = sparkImage
        hotCell.color = CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1)
        hotCell.name = "rocketHot"
        hotCell.birthRate = 45
        hotCell.lifetime = 0.45
        hotCell.lifetimeRange = 0.1
        hotCell.velocity = 42
        hotCell.velocityRange = 18
        hotCell.emissionLongitude = .pi / 2
        hotCell.emissionRange = 0.18
        hotCell.scale = 0.08
        hotCell.scaleRange = 0.03
        hotCell.alphaSpeed = 0
        hotCell.yAcceleration = -340

        let layer = CAEmitterLayer()
        layer.emitterPosition = start
        layer.emitterShape = .point
        layer.renderMode = .additive
        layer.birthRate = 1
        layer.emitterCells = [rocketCell, hotCell]

        let travel = CABasicAnimation(keyPath: "emitterPosition")
        travel.fromValue = NSValue(point: start)
        travel.toValue = NSValue(point: end)
        travel.duration = 0.55
        travel.timingFunction = CAMediaTimingFunction(name: .easeIn)
        layer.add(travel, forKey: "rocketTravel")
        return layer
    }

    private static func makeBurstLayer(at point: CGPoint, colors: [CGColor]) -> CAEmitterLayer {
        var cells: [CAEmitterCell] = []
        for (index, color) in colors.enumerated() {
            let cell = CAEmitterCell()
            cell.contents = index % 2 == 0 ? starImage : sparkImage
            cell.color = color
            cell.name = "spark-\(index)"
            cell.birthRate = 60
            cell.lifetime = 1.6
            cell.lifetimeRange = 0.4
            cell.velocity = 300 + CGFloat(index) * 70
            cell.velocityRange = 120
            cell.emissionLongitude = CGFloat.random(in: 0..<(.pi * 2))
            cell.emissionRange = .pi * 2
            cell.spin = CGFloat.random(in: -3...3)
            cell.spinRange = 8
            cell.scale = 0.11
            cell.scaleRange = 0.05
            cell.scaleSpeed = -0.02
            cell.alphaSpeed = 0
            cell.redSpeed = Float.random(in: -0.15...0.15)
            cell.greenSpeed = Float.random(in: -0.15...0.15)
            cell.blueSpeed = Float.random(in: -0.15...0.15)
            cell.yAcceleration = 90 + CGFloat(index) * 35
            cell.xAcceleration = CGFloat.random(in: -70...70)
            cells.append(cell)
        }

        let layer = CAEmitterLayer()
        layer.emitterPosition = point
        layer.emitterShape = .point
        layer.renderMode = .additive
        layer.birthRate = 1
        layer.emitterCells = cells
        return layer
    }

    private static let palette: [CGColor] = [
        CGColor(srgbRed: 1.00, green: 0.30, blue: 0.44, alpha: 1),   // 亮粉红
        CGColor(srgbRed: 1.00, green: 0.72, blue: 0.12, alpha: 1),   // 金色
        CGColor(srgbRed: 0.16, green: 0.88, blue: 0.98, alpha: 1),   // 青蓝
        CGColor(srgbRed: 0.20, green: 0.95, blue: 0.55, alpha: 1),   // 亮绿
        CGColor(srgbRed: 0.68, green: 0.38, blue: 1.00, alpha: 1),   // 亮紫
        CGColor(srgbRed: 1.00, green: 0.52, blue: 0.86, alpha: 1),   // 糖果粉
        CGColor(srgbRed: 1.00, green: 0.62, blue: 0.25, alpha: 1),   // 暖橙
        CGColor(srgbRed: 0.42, green: 0.68, blue: 1.00, alpha: 1)    // 天空蓝
    ]

    /// 高清实心圆点（256px）：发射器会通过 cell.color 染色，边缘清晰不透明。
    private static let sparkImage: CGImage = {
        let size = 256
        let space = CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(
            data: nil,
            width: size,
            height: size,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return FireworksView.plainSparkImage()
        }
        context.setShouldAntialias(true)
        context.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
        let radius = CGFloat(size) * 0.40
        context.fillEllipse(
            in: CGRect(
                x: CGFloat(size) / 2 - radius,
                y: CGFloat(size) / 2 - radius,
                width: radius * 2,
                height: radius * 2
            )
        )
        return context.makeImage() ?? FireworksView.plainSparkImage()
    }()

    /// 高清六角星光（256px）：和圆点混用，让烟花更有层次。
    private static let starImage: CGImage = {
        let size = 256
        let space = CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(
            data: nil,
            width: size,
            height: size,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return FireworksView.plainSparkImage()
        }
        let center = CGFloat(size) / 2
        let outer = CGFloat(size) * 0.47
        let inner = outer * 0.32
        let spikes = 6
        let path = CGMutablePath()
        for index in 0..<(spikes * 2) {
            let angle = CGFloat(index) * .pi / CGFloat(spikes) - .pi / 2
            let radius = index % 2 == 0 ? outer : inner
            let point = CGPoint(
                x: center + radius * cos(angle),
                y: center + radius * sin(angle)
            )
            if index == 0 {
                path.move(to: point)
            } else {
                path.addLine(to: point)
            }
        }
        path.closeSubpath()
        context.setShouldAntialias(true)
        context.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
        context.addPath(path)
        context.fillPath()
        return context.makeImage() ?? FireworksView.plainSparkImage()
    }()

    private static func plainSparkImage() -> CGImage {
        let size = 64
        let space = CGColorSpaceCreateDeviceRGB()
        let context = CGContext(
            data: nil,
            width: size,
            height: size,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        context.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
        context.fillEllipse(in: CGRect(x: 1, y: 1, width: size - 2, height: size - 2))
        return context.makeImage()!
    }
}
