import UIKit

/// Two-marble "rubber bumper" island. Same public API as before.
public final class AmbientIslandView: UIView {
    private let idleW: CGFloat = 90, activeW: CGFloat = 156, capH: CGFloat = 34
    private let viewW: CGFloat = 156, viewH: CGFloat = 40
    private let period: CGFloat = 1.06
    private let minDisplayMs: TimeInterval = 0.6

    private let fillColor = UIColor(red: 24/255, green: 24/255, blue: 32/255, alpha: 0.95)
    private let strokeColor = UIColor.white.withAlphaComponent(0.19)
    private let inkColor = UIColor(red: 242/255, green: 242/255, blue: 246/255, alpha: 1)
    private let emberColor = UIColor(red: 235/255, green: 130/255, blue: 80/255, alpha: 1)

    public private(set) var isLoading: Bool = false
    private var isHeroCentered = false
    private var loadStartTime: TimeInterval = 0
    private var pendingExitWorkItem: DispatchWorkItem?

    // physics (points)
    private var capW: CGFloat = 90, velW: CGFloat = 0
    private var bL: CGFloat = 0, vBL: CGFloat = 0, bR: CGFloat = 0, vBR: CGFloat = 0
    private var rec: CGFloat = 0, vRec: CGFloat = 0
    private var leftRipple: CGFloat = 0, rightRipple: CGFloat = 0, centerImpact: CGFloat = 0
    private var blend: CGFloat = 0, clock: CGFloat = 0, lastPhase: CGFloat = 0, phase: CGFloat = 0

    private var displayLink: CADisplayLink?
    private var lastTimestamp: CFTimeInterval = 0

    public init() {
        super.init(frame: CGRect(x: 0, y: 0, width: 156, height: 40))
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
        clipsToBounds = false
    }

    public override var intrinsicContentSize: CGSize { CGSize(width: viewW, height: viewH) }

    deinit { displayLink?.invalidate() }

    public override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil { stopLink() } else if isBusy() { startLink() }
    }

    // MARK: - Public API (unchanged)

    public func setupInitialHeroState() {
        isHeroCentered = true
        DispatchQueue.main.async { [weak self] in
            guard let self = self, let superview = self.superview else { return }
            let height = superview.bounds.height > 0 ? superview.bounds.height : UIScreen.main.bounds.height
            self.transform = CGAffineTransform(translationX: 0, y: (height / 2) - 50)
                .scaledBy(x: 1.15, y: 1.15)
            self.setLoading(true)
        }
    }

    public func flyToTop() {
        guard isHeroCentered else { return }
        isHeroCentered = false

        UIView.animate(withDuration: 0.52, delay: 0, usingSpringWithDamping: 0.85, initialSpringVelocity: 0.5, options: .curveEaseOut, animations: {
            self.transform = .identity
        }) { _ in
            self.stopLoadingGracefully()
        }
    }

    public func setLoading(_ loading: Bool) {
        if isLoading == loading { return }
        pendingExitWorkItem?.cancel()
        pendingExitWorkItem = nil

        if loading {
            isLoading = true
            loadStartTime = Date().timeIntervalSince1970
            clock = 0
            lastPhase = 0
            startLink()
        } else {
            if isHeroCentered { return }
            let elapsed = Date().timeIntervalSince1970 - loadStartTime
            if elapsed < minDisplayMs {
                let item = DispatchWorkItem { [weak self] in self?.stopLoadingGracefully() }
                pendingExitWorkItem = item
                DispatchQueue.main.asyncAfter(deadline: .now() + (minDisplayMs - elapsed), execute: item)
            } else {
                stopLoadingGracefully()
            }
        }
    }

    private func stopLoadingGracefully() {
        isLoading = false
        startLink()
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
        let target = isLoading ? activeW : idleW
        return isLoading || blend > 0.01 || abs(capW - target) > 0.1 || abs(velW) > 0.5
            || abs(bL) > 0.01 || abs(bR) > 0.01 || abs(rec) > 0.01
            || abs(vBL) > 0.5 || abs(vBR) > 0.5 || abs(vRec) > 0.5
            || leftRipple > 0.01 || rightRipple > 0.01 || centerImpact > 0.01
    }

    private func spr(_ vel: CGFloat, _ val: CGFloat, _ k: CGFloat, _ damp: CGFloat, _ dt: CGFloat) -> CGFloat {
        return (vel + (0 - val) * k * dt) * exp(-damp * dt)
    }

    private func step(_ dt: CGFloat) {
        let targetW = isLoading ? activeW : idleW
        velW = (velW + (targetW - capW) * 220 * dt) * exp(-22 * dt)
        capW += velW * dt

        vBL = spr(vBL, bL, 390, 14, dt); bL += vBL * dt
        vBR = spr(vBR, bR, 390, 14, dt); bR += vBR * dt
        vRec = spr(vRec, rec, 320, 18, dt); rec += vRec * dt

        leftRipple = max(0, leftRipple - dt * 4.5)
        rightRipple = max(0, rightRipple - dt * 4.5)
        centerImpact = max(0, centerImpact - dt * 5.2)

        blend += ((isLoading ? 1 : 0) - blend) * min(1, dt * 11)
        if isLoading || blend > 0.05 { clock += dt }

        if isLoading || blend > 0.15 {
            let p = clock.truncatingRemainder(dividingBy: period) / period
            phase = p
            if lastPhase < 0.23 && p >= 0.23 { vBR = 122; vRec = 48; rightRipple = 1 }
            if lastPhase < 0.50 && p >= 0.50 { centerImpact = 1 }
            if lastPhase < 0.73 && p >= 0.73 { vBL = 122; vRec = -48; leftRipple = 1 }
            if p < lastPhase { centerImpact = 1 }
            lastPhase = p
        }
    }

    // MARK: - Drawing

    public override func draw(_ rect: CGRect) {
        guard let ctx = UIGraphicsGetCurrentContext() else { return }
        let cy = bounds.midY
        let tb = bL + bR
        let w = capW - tb * 0.08
        let h = capH - tb * 0.24
        let cx = bounds.midX + rec
        let x = cx - w / 2, y = cy - h / 2

        ctx.saveGState()
        let path = capsulePath(x: x, y: y, w: w, h: h, bl: bL, br: bR)
        fillColor.setFill(); path.fill()
        strokeColor.setStroke(); path.lineWidth = 1; path.stroke()
        path.addClip()
        drawBumper(ctx, x: x, w: w, cx: cx, cy: cy)
        ctx.restoreGState()
    }

    private func capsulePath(x: CGFloat, y: CGFloat, w: CGFloat, h: CGFloat, bl: CGFloat, br: CGFloat) -> UIBezierPath {
        let cy = y + h / 2, r = h / 2, k: CGFloat = 0.55228
        let leftX = x - bl, rightX = x + w + br
        let p = UIBezierPath()
        p.move(to: CGPoint(x: x + r, y: y))
        p.addLine(to: CGPoint(x: x + w - r, y: y))
        p.addCurve(to: CGPoint(x: rightX, y: cy),
                   controlPoint1: CGPoint(x: x + w - r + r * k, y: y), controlPoint2: CGPoint(x: rightX, y: cy - r * k))
        p.addCurve(to: CGPoint(x: x + w - r, y: y + h),
                   controlPoint1: CGPoint(x: rightX, y: cy + r * k), controlPoint2: CGPoint(x: x + w - r + r * k, y: y + h))
        p.addLine(to: CGPoint(x: x + r, y: y + h))
        p.addCurve(to: CGPoint(x: leftX, y: cy),
                   controlPoint1: CGPoint(x: x + r - r * k, y: y + h), controlPoint2: CGPoint(x: leftX, y: cy + r * k))
        p.addCurve(to: CGPoint(x: x + r, y: y),
                   controlPoint1: CGPoint(x: leftX, y: cy - r * k), controlPoint2: CGPoint(x: x + r - r * k, y: y))
        p.close()
        return p
    }

    private func drawBumper(_ ctx: CGContext, x: CGFloat, w: CGFloat, cx: CGFloat, cy: CGFloat) {
        let p = phase
        let rActive: CGFloat = 5.1, rIdle: CGFloat = 3.1
        let maxDist = (w / 2) - rActive - 6.5

        // idle wordmark
        let ta = max(0, 1 - blend * 2.4)
        if ta > 0.01 {
            let attrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 12, weight: .medium),
                .foregroundColor: UIColor.white.withAlphaComponent(0.92 * ta)
            ]
            let str = "Flare" as NSString
            let size = str.size(withAttributes: attrs)
            str.draw(at: CGPoint(x: x + 29 + blend * 8, y: cy - size.height / 2), withAttributes: attrs)
        }

        var lx = cx - rActive - 0.5, rx = cx + rActive + 0.5
        var sxL: CGFloat = 1, syL: CGFloat = 1, sxR: CGFloat = 1, syR: CGFloat = 1

        if p < 0.5 {
            if p < 0.23 {
                let u = p / 0.23, t = pow(u, 0.72)
                rx = (cx + rActive + 0.5) + t * (maxDist - rActive)
                sxR = 1 + 0.18 * (1 - u); syR = 1 / sqrt(sxR)
            } else if p < 0.29 {
                let u = (p - 0.23) / 0.06, sq = sin(u * .pi)
                rx = cx + maxDist + sq * 1.4; sxR = 1 - 0.38 * sq; syR = 1 + 0.34 * sq
            } else {
                let u = (p - 0.29) / 0.21, t = 1 - pow(u, 1.55)
                rx = (cx + rActive + 0.5) + t * (maxDist - rActive)
                sxR = 1 + 0.16 * u; syR = 1 / sqrt(sxR)
            }
            if p < 0.10 { lx -= sin((p / 0.10) * .pi) * 1.6 }
        } else {
            if p < 0.73 {
                let u = (p - 0.50) / 0.23, t = pow(u, 0.72)
                lx = (cx - rActive - 0.5) - t * (maxDist - rActive)
                sxL = 1 + 0.18 * (1 - u); syL = 1 / sqrt(sxL)
            } else if p < 0.79 {
                let u = (p - 0.73) / 0.06, sq = sin(u * .pi)
                lx = cx - maxDist - sq * 1.4; sxL = 1 - 0.38 * sq; syL = 1 + 0.34 * sq
            } else {
                let u = (p - 0.79) / 0.21, t = 1 - pow(u, 1.55)
                lx = (cx - rActive - 0.5) - t * (maxDist - rActive)
                sxL = 1 + 0.16 * u; syL = 1 / sqrt(sxL)
            }
            if p < 0.60 { rx += sin(((p - 0.50) / 0.10) * .pi) * 1.6 }
        }

        let idleDotX = x + 18
        let emberX = idleDotX + (lx - idleDotX) * blend
        let emberR = rIdle * (1 - blend) + rActive * blend
        let emberSx = 1 + (sxL - 1) * blend, emberSy = 1 + (syL - 1) * blend

        // ripples
        if blend > 0.1 {
            if centerImpact > 0.02 {
                let prog = 1 - centerImpact
                let rp = UIBezierPath(arcCenter: CGPoint(x: cx, y: cy), radius: 3 + prog * 9, startAngle: 0, endAngle: .pi * 2, clockwise: true)
                inkColor.withAlphaComponent(centerImpact * blend * 0.28).setStroke(); rp.lineWidth = 1.1; rp.stroke()
            }
            if leftRipple > 0.02 {
                let prog = 1 - leftRipple
                let rp = UIBezierPath(arcCenter: CGPoint(x: x + 4, y: cy), radius: 5 + prog * 10, startAngle: -0.9, endAngle: 0.9, clockwise: true)
                emberColor.withAlphaComponent(leftRipple * blend * 0.42).setStroke(); rp.lineWidth = 1.2; rp.stroke()
            }
            if rightRipple > 0.02 {
                let prog = 1 - rightRipple
                let rp = UIBezierPath(arcCenter: CGPoint(x: x + w - 4, y: cy), radius: 5 + prog * 10, startAngle: .pi - 0.9, endAngle: .pi + 0.9, clockwise: true)
                inkColor.withAlphaComponent(rightRipple * blend * 0.34).setStroke(); rp.lineWidth = 1.2; rp.stroke()
            }
        }

        if blend > 0.03 {
            drawMarble(ctx, x: rx, y: cy, r: rActive * min(1, blend * 1.15), sx: sxR, sy: syR, color: inkColor, alpha: blend)
        }
        drawMarble(ctx, x: emberX, y: cy, r: emberR, sx: emberSx, sy: emberSy, color: emberColor, alpha: 1)
    }

    private func drawMarble(_ ctx: CGContext, x: CGFloat, y: CGFloat, r: CGFloat, sx: CGFloat, sy: CGFloat, color: UIColor, alpha: CGFloat) {
        guard r > 0.2, alpha > 0.01 else { return }
        ctx.saveGState()
        ctx.setAlpha(alpha)
        UIColor(white: 0, alpha: 0.35).setFill()
        ctx.fillEllipse(in: CGRect(x: x - r * sx * 0.72, y: y + r + 2.2 - 1.3, width: r * sx * 1.44, height: 2.6))
        ctx.translateBy(x: x, y: y)
        ctx.scaleBy(x: sx, y: sy)
        color.setFill()
        ctx.fillEllipse(in: CGRect(x: -r, y: -r, width: r * 2, height: r * 2))
        UIColor(white: 1, alpha: 0.34).setFill()
        let sr = r * 0.28
        ctx.fillEllipse(in: CGRect(x: -r * 0.28 - sr, y: -r * 0.3 - sr, width: sr * 2, height: sr * 2))
        ctx.restoreGState()
    }
}