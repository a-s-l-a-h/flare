import UIKit

/// Top-right flush neon spinner island. Full-screen, non-interactive layer.
/// Idle: hidden. Loading: slides out flush from the right edge below the status bar and spins.
/// Boot: centered pill -> right edge -> up to the dock -> tucks away.
/// Public API (unchanged): setupInitialHeroState(), flyToTop(), setLoading(_:).
public final class AmbientIslandView: UIView {

    private let activeW: CGFloat = 46, activeH: CGFloat = 34, centerW: CGFloat = 44
    private let idleW: CGFloat = 24, idleH: CGFloat = 26
    private let dockGap: CGFloat = 8
    private let minDisplay: TimeInterval = 0.6

    private let fillColor = UIColor(red: 22/255, green: 22/255, blue: 29/255, alpha: 0.96)
    private let strokeColor = UIColor.white.withAlphaComponent(0.14)
    private let neonRGB: (CGFloat, CGFloat, CGFloat) = (0, 225/255, 1)

    private enum Boot { case none, center, toRight, snap, toTop, hold }

    public private(set) var isLoading = false
    private var wantLoading = false
    private var heroCentered = false
    private var flyRequested = false
    private var loadStart: TimeInterval = 0
    private var pendingExit: DispatchWorkItem?
    private var boot: Boot = .none
    private var bootTimer: CGFloat = 0

    private var placed = false
    private var emerge: CGFloat = 0, velEmerge: CGFloat = 0
    private var capLeftX: CGFloat = 0, capCy: CGFloat = 0
    private var capW: CGFloat = 24, capH: CGFloat = 26
    private var flush: CGFloat = 1, spinClock: CGFloat = 0, activeBlend: CGFloat = 0, visAlpha: CGFloat = 0

    private var displayLink: CADisplayLink?
    private var lastTimestamp: CFTimeInterval = 0

    public init() {
        super.init(frame: .zero)
        setup()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setup()
    }

    private func setup() {
        backgroundColor = .clear
        isOpaque = false
        isUserInteractionEnabled = false
        clipsToBounds = true   // nothing may bleed past the screen edge
    }

    deinit { displayLink?.invalidate() }

    public override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil { stopLink() } else if isBusy() { startLink() }
    }

    // MARK: - Public API

    /// Boot: neon pill centered until flyToTop() is called.
    public func setupInitialHeroState() {
        pendingExit?.cancel(); pendingExit = nil
        heroCentered = true
        flyRequested = false
        boot = .center
        bootTimer = 0
        wantLoading = false
        isLoading = false
        emerge = 1; velEmerge = 0
        spinClock = 0
        flush = 0
        placed = true
        capW = centerW; capH = activeH
        capLeftX = bounds.width / 2 - centerW / 2
        capCy = bounds.height / 2
        startLink()
    }

    /// Content ready: right edge -> flush -> up to the dock -> tuck away.
    public func flyToTop() {
        guard heroCentered else { return }
        heroCentered = false
        flyRequested = true
        startLink()
    }

    public func setLoading(_ loading: Bool) {
        if boot != .none { wantLoading = loading; return }
        pendingExit?.cancel(); pendingExit = nil
        if isLoading == loading { return }

        if loading {
            isLoading = true
            loadStart = Date().timeIntervalSince1970
            spinClock = 0
            startLink()
        } else {
            let elapsed = Date().timeIntervalSince1970 - loadStart
            if elapsed < minDisplay {
                let item = DispatchWorkItem { [weak self] in
                    self?.isLoading = false
                    self?.pendingExit = nil
                    self?.startLink()
                }
                pendingExit = item
                DispatchQueue.main.asyncAfter(deadline: .now() + (minDisplay - elapsed), execute: item)
            } else {
                isLoading = false
                startLink()
            }
        }
    }

    // MARK: - Frame loop

    private final class LinkProxy: NSObject {
        weak var target: AmbientIslandView?
        init(_ t: AmbientIslandView) { target = t }
        @objc func tick(_ link: CADisplayLink) { target?.tick(link) }
    }

    private func startLink() {
        guard displayLink == nil, window != nil else { setNeedsDisplay(); return }
        lastTimestamp = 0
        let link = CADisplayLink(target: LinkProxy(self), selector: #selector(LinkProxy.tick(_:)))
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    private func stopLink() {
        displayLink?.invalidate()
        displayLink = nil
    }

    fileprivate func tick(_ link: CADisplayLink) {
        let dt: CGFloat = lastTimestamp == 0 ? 1.0 / 60.0 : CGFloat(min(link.timestamp - lastTimestamp, 0.05))
        lastTimestamp = link.timestamp
        step(dt)
        setNeedsDisplay()
        if !isBusy() { stopLink() }
    }

    private func isBusy() -> Bool {
        return boot != .none || isLoading || emerge > 0.02 || abs(velEmerge) > 0.05 || activeBlend > 0.01
    }

    private func easeOutCubic(_ t: CGFloat) -> CGFloat { 1 - pow(1 - t, 3) }
    private func easeInOutCubic(_ t: CGFloat) -> CGFloat {
        t < 0.5 ? 4 * t * t * t : 1 - pow(-2 * t + 2, 3) / 2
    }

    private func step(_ dt: CGFloat) {
        let vw = bounds.width, vh = bounds.height
        let dockY = safeAreaInsets.top + dockGap + activeH / 2
        let centerLeftX = vw / 2 - centerW / 2
        let flushLeftX = vw - activeW
        let midY = vh / 2

        if !placed { capLeftX = vw + 20; capCy = dockY; placed = true }

        if boot != .none {
            bootTimer += dt
            spinClock += dt
            emerge = 1; velEmerge = 0
            visAlpha = 1

            switch boot {
            case .center:
                capLeftX = centerLeftX; capCy = midY; capW = centerW; capH = activeH; flush = 0
                if flyRequested && bootTimer >= 0.95 { boot = .toRight; bootTimer = 0 }
            case .toRight:
                let u = min(1, bootTimer / 0.42), e = easeOutCubic(u)
                capLeftX = centerLeftX + (flushLeftX - centerLeftX) * e
                capCy = midY
                capW = centerW + (activeW - centerW) * e
                capH = activeH
                flush = max(0, (e - 0.45) / 0.55)
                if u >= 1 { boot = .snap; bootTimer = 0 }
            case .snap:
                capLeftX = flushLeftX; capCy = midY; capW = activeW; capH = activeH; flush = 1
                if bootTimer >= 0.11 { boot = .toTop; bootTimer = 0 }
            case .toTop:
                let u = min(1, bootTimer / 0.46), e = easeInOutCubic(u)
                capLeftX = flushLeftX
                capCy = midY + (dockY - midY) * e
                capW = activeW; capH = activeH; flush = 1
                if u >= 1 { boot = .hold; bootTimer = 0 }
            case .hold:
                capLeftX = flushLeftX; capCy = dockY; capW = activeW; capH = activeH; flush = 1
                if bootTimer >= 0.35 {
                    boot = .none
                    flyRequested = false
                    isLoading = wantLoading
                    if isLoading { loadStart = Date().timeIntervalSince1970 }
                }
            case .none:
                break
            }
            activeBlend += (1 - activeBlend) * min(1, dt * 18)
            return
        }

        let target: CGFloat = isLoading ? 1 : 0
        let stiff: CGFloat = target == 1 ? 195 : 175
        let damp: CGFloat = target == 1 ? 19 : 22
        velEmerge = (velEmerge + (target - emerge) * stiff * dt) * exp(-damp * dt)
        emerge += velEmerge * dt

        if isLoading || emerge > 0.08 { spinClock += dt }

        let ce = max(0, min(1.12, emerge))
        let tW = idleW + (activeW - idleW) * ce
        let tH = idleH + (activeH - idleH) * ce
        let hiddenLeftX = vw + 20
        let tLeft = hiddenLeftX + (flushLeftX - hiddenLeftX) * emerge

        capW += (tW - capW) * min(1, dt * 22)
        capH += (tH - capH) * min(1, dt * 22)
        capLeftX += (tLeft - capLeftX) * min(1, dt * 26)
        capCy += (dockY - capCy) * min(1, dt * 22)
        flush = 1

        visAlpha = max(0, min(1, (emerge - 0.08) / 0.28))
        let tb: CGFloat = emerge < 0.22 ? 0 : min(1, (emerge - 0.22) / 0.45)
        activeBlend += (tb - activeBlend) * min(1, dt * 16)
    }

    // MARK: - Drawing

    private func morphCapsule(x: CGFloat, y: CGFloat, w: CGFloat, h: CGFloat, fl: CGFloat) -> UIBezierPath {
        let rL = min(w, h) / 2
        let rR = rL * (1 - fl)
        let rightX = fl > 0.05 ? max(x + w, x + w + fl * 4) : x + w
        let p = UIBezierPath()
        p.move(to: CGPoint(x: x + rL, y: y))
        if rR < 0.5 {
            p.addLine(to: CGPoint(x: rightX, y: y))
            p.addLine(to: CGPoint(x: rightX, y: y + h))
        } else {
            p.addLine(to: CGPoint(x: rightX - rR, y: y))
            p.addArc(withCenter: CGPoint(x: rightX - rR, y: y + rR), radius: rR,
                     startAngle: -.pi / 2, endAngle: 0, clockwise: true)
            p.addLine(to: CGPoint(x: rightX, y: y + h - rR))
            p.addArc(withCenter: CGPoint(x: rightX - rR, y: y + h - rR), radius: rR,
                     startAngle: 0, endAngle: .pi / 2, clockwise: true)
        }
        p.addLine(to: CGPoint(x: x + rL, y: y + h))
        p.addArc(withCenter: CGPoint(x: x + rL, y: y + h - rL), radius: rL,
                 startAngle: .pi / 2, endAngle: .pi, clockwise: true)
        p.addArc(withCenter: CGPoint(x: x + rL, y: y + rL), radius: rL,
                 startAngle: .pi, endAngle: .pi * 1.5, clockwise: true)
        p.close()
        return p
    }

    private func neon(_ a: CGFloat) -> UIColor {
        UIColor(red: neonRGB.0, green: neonRGB.1, blue: neonRGB.2, alpha: max(0, min(1, a)))
    }

    public override func draw(_ rect: CGRect) {
        guard visAlpha > 0.004, let ctx = UIGraphicsGetCurrentContext() else { return }
        let x = capLeftX, y = capCy - capH / 2

        ctx.saveGState()
        ctx.setAlpha(visAlpha)

        let path = morphCapsule(x: x, y: y, w: capW, h: capH, fl: flush)
        fillColor.setFill(); path.fill()

        strokeColor.setStroke()
        if flush > 0.95 {
            let r = capH / 2
            let rightEdge = max(bounds.width + 4, x + capW)
            let open = UIBezierPath()
            open.move(to: CGPoint(x: rightEdge, y: y))
            open.addLine(to: CGPoint(x: x + r, y: y))
            open.addArc(withCenter: CGPoint(x: x + r, y: y + r), radius: r,
                        startAngle: -.pi / 2, endAngle: .pi / 2, clockwise: false)
            open.addLine(to: CGPoint(x: rightEdge, y: y + capH))
            open.lineWidth = 1
            open.stroke()
        } else {
            path.lineWidth = 1
            path.stroke()
        }

        if activeBlend > 0.01 {
            ctx.saveGState()
            path.addClip()
            let centerOrbX = x + capW / 2
            let flushOrbX = x + min(capW * 0.44, capH * 0.56)
            let orbX = centerOrbX + (flushOrbX - centerOrbX) * flush
            drawNeonSpinner(ctx, cx: orbX, cy: capCy)
            ctx.restoreGState()
        }
        ctx.restoreGState()
    }

    private func drawNeonSpinner(_ ctx: CGContext, cx: CGFloat, cy: CGFloat) {
        let pulse = 0.5 + 0.5 * sin(CGFloat(CACurrentMediaTime()) * 4.2)
        let a = activeBlend
        let c = CGPoint(x: cx, y: cy)

        let colors = [neon((0.34 + 0.10 * pulse) * a).cgColor, neon(0.11 * a).cgColor, neon(0).cgColor] as CFArray
        if let g = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0, 0.55, 1]) {
            ctx.drawRadialGradient(g, startCenter: c, startRadius: 1, endCenter: c, endRadius: 13.5, options: [])
        }

        let spinR: CGFloat = 8.6
        let ring = UIBezierPath(arcCenter: c, radius: spinR, startAngle: 0, endAngle: .pi * 2, clockwise: true)
        neon(0.16 * a).setStroke(); ring.lineWidth = 1.8; ring.stroke()

        let start = spinClock * 5.2
        let arc = UIBezierPath(arcCenter: c, radius: spinR, startAngle: start, endAngle: start + .pi * 0.92, clockwise: true)
        arc.lineCapStyle = .round
        neon(0.95 * a).setStroke(); arc.lineWidth = 1.9; arc.stroke()

        let orbR = 3.6 + pulse * 0.35
        neon(a).setFill()
        UIBezierPath(arcCenter: c, radius: orbR, startAngle: 0, endAngle: .pi * 2, clockwise: true).fill()
        UIColor(white: 1, alpha: 0.72 * a).setFill()
        UIBezierPath(arcCenter: c, radius: orbR * 0.42, startAngle: 0, endAngle: .pi * 2, clockwise: true).fill()
    }
}