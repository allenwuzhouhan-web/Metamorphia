import AppKit
import SwiftUI

/// The Siri "working" cluster: six glassy white balls orbiting a shared
/// centre while a swell wave magnifies each in turn. Sits in the send
/// button's slot for the whole run; clicking it stops.
///
/// Core Animation owns the motion, not SwiftUI: the spin and swell run in
/// the render server, so the ring keeps turning even when the main thread
/// is busy mid-turn — the exact condition that froze the transaction-driven
/// shimmer this replaced (a TimelineView starves the same way).
struct SiriThinkingIndicator: NSViewRepresentable {
    var diameter: CGFloat = 24

    func makeNSView(context: Context) -> SiriThinkingOrbs {
        SiriThinkingOrbs(diameter: diameter)
    }

    func updateNSView(_ nsView: SiriThinkingOrbs, context: Context) {}

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: SiriThinkingOrbs, context: Context) -> CGSize? {
        CGSize(width: diameter, height: diameter)
    }
}

final class SiriThinkingOrbs: NSView {
    private let diameter: CGFloat
    private let ring = CALayer()
    private var orbs: [CAGradientLayer] = []

    private static let orbCount = 6
    /// One full lap of the ring.
    private static let spinPeriod: CFTimeInterval = 2.2
    /// One grow-shrink breath of a single ball; the per-ball stagger makes
    /// the magnified ball appear to hand off around the circle.
    private static let swellPeriod: CFTimeInterval = 1.1

    init(diameter: CGFloat) {
        self.diameter = diameter
        super.init(frame: NSRect(x: 0, y: 0, width: diameter, height: diameter))
        wantsLayer = true
        buildRing()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override var intrinsicContentSize: NSSize {
        NSSize(width: diameter, height: diameter)
    }

    private func buildRing() {
        guard let hostLayer = layer else { return }
        ring.frame = CGRect(x: 0, y: 0, width: diameter, height: diameter)
        hostLayer.addSublayer(ring)

        let orbSize = diameter * 0.30
        let radius = diameter * 0.32
        let center = CGPoint(x: diameter / 2, y: diameter / 2)

        for index in 0..<Self.orbCount {
            let angle = Double(index) / Double(Self.orbCount) * 2 * .pi
            let orb = CAGradientLayer()
            orb.type = .radial
            // Bright off-centre core fading to a translucent rim reads as
            // glass on the black panel — the core is the specular glint.
            orb.colors = [
                NSColor.white.withAlphaComponent(0.98).cgColor,
                NSColor.white.withAlphaComponent(0.60).cgColor,
                NSColor.white.withAlphaComponent(0.16).cgColor,
            ]
            orb.locations = [0, 0.55, 1]
            orb.startPoint = CGPoint(x: 0.35, y: 0.62)
            orb.endPoint = CGPoint(x: 1, y: 1)
            orb.bounds = CGRect(x: 0, y: 0, width: orbSize, height: orbSize)
            orb.cornerRadius = orbSize / 2
            orb.masksToBounds = true
            orb.position = CGPoint(
                x: center.x + cos(angle) * radius,
                y: center.y + sin(angle) * radius
            )
            ring.addSublayer(orb)
            orbs.append(orb)
        }
    }

    override func layout() {
        super.layout()
        ring.position = CGPoint(x: bounds.midX, y: bounds.midY)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let window else { return }
        let scale = window.backingScaleFactor
        ring.contentsScale = scale
        orbs.forEach { $0.contentsScale = scale }
        // CA drops animations whenever a layer leaves the tree (state flips
        // recreate this control), so reinstall on every attach.
        restartAnimations()
    }

    private func restartAnimations() {
        ring.removeAnimation(forKey: "spin")
        let spin = CABasicAnimation(keyPath: "transform.rotation.z")
        spin.fromValue = 0
        spin.toValue = -2 * Double.pi
        spin.duration = Self.spinPeriod
        spin.repeatCount = .infinity
        ring.add(spin, forKey: "spin")

        for (index, orb) in orbs.enumerated() {
            orb.removeAnimation(forKey: "swell")
            let swell = CABasicAnimation(keyPath: "transform.scale")
            swell.fromValue = 0.72
            swell.toValue = 1.30
            swell.duration = Self.swellPeriod / 2
            swell.autoreverses = true
            swell.repeatCount = .infinity
            swell.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            swell.timeOffset = Double(index) / Double(Self.orbCount) * Self.swellPeriod
            orb.add(swell, forKey: "swell")
        }
    }
}
