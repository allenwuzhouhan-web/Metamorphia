import AppKit
import SwiftUI

/// The Siri "working" cluster: six soft-edged orbs on a tipped ring that
/// turns towards the viewer, each swelling and brightening as it comes
/// round the near side. Sits in the send button's slot for the whole run;
/// clicking it stops.
///
/// Core Animation owns the motion, not SwiftUI: the orbit runs in the
/// render server, so the ring keeps turning even when the main thread is
/// busy mid-turn — the exact condition that froze the transaction-driven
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
    private var orbs: [CALayer] = []

    private static let orbCount = 6
    /// One full lap of the ring — Siri's own cadence.
    private static let spinPeriod: CFTimeInterval = 1.8
    /// Orbit and swell are baked into one keyframe per orb, so the curve is
    /// resampled this many times a lap. At 20ms a step the linear segments
    /// between samples are far below a frame's worth of movement.
    private static let sampleCount = 96
    /// Laps the swell makes round the ring per lap of the orbs themselves.
    /// The orbit stays a flat, head-on circle — what keeps it from settling
    /// into a hexagon is this wave running through it at its own rate, not
    /// any tilt or perspective.
    private static let swellLaps: Double = 2

    /// A whisper of the Apple Intelligence spectrum, laid round the ring in
    /// hue order so neighbours never clash. It lives in the orb's falloff
    /// only — every core stays white, which is what keeps this legible at
    /// 24pt against the black panel.
    private static let tints: [NSColor] = [
        NSColor(srgbRed: 0.36, green: 0.62, blue: 1.00, alpha: 1),
        NSColor(srgbRed: 0.52, green: 0.52, blue: 1.00, alpha: 1),
        NSColor(srgbRed: 0.74, green: 0.46, blue: 0.98, alpha: 1),
        NSColor(srgbRed: 1.00, green: 0.48, blue: 0.82, alpha: 1),
        NSColor(srgbRed: 1.00, green: 0.56, blue: 0.56, alpha: 1),
        NSColor(srgbRed: 1.00, green: 0.72, blue: 0.44, alpha: 1),
    ]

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

    // MARK: - Geometry

    /// Radius of the ring the orbs travel.
    private var orbitRadius: CGFloat { diameter * 0.28 }
    /// The orb layer is twice the ball it draws: the outer half is where the
    /// edge dissolves, so nothing is ever cut off square.
    private var orbLayerSize: CGFloat { diameter * 0.54 }

    private func buildRing() {
        guard let hostLayer = layer else { return }
        ring.frame = CGRect(x: 0, y: 0, width: diameter, height: diameter)
        hostLayer.addSublayer(ring)

        let size = orbLayerSize
        for index in 0..<Self.orbCount {
            let orb = CALayer()
            orb.bounds = CGRect(x: 0, y: 0, width: size, height: size)
            orb.position = CGPoint(x: diameter / 2, y: diameter / 2)

            let tint = Self.tints[index % Self.tints.count]
            let paleTint = tint.blended(withFraction: 0.45, of: .white) ?? tint
            let body = CAGradientLayer()
            body.type = .radial
            body.frame = orb.bounds
            // A bright core dissolving the whole way out: there is no rim at
            // all, so there is no edge to cut. The long falloff doubles as
            // the bloom around the ball, which is why the orb needs no
            // shadow layer and never clips.
            body.colors = [
                NSColor.white.cgColor,
                NSColor.white.withAlphaComponent(0.94).cgColor,
                paleTint.withAlphaComponent(0.52).cgColor,
                tint.withAlphaComponent(0.16).cgColor,
                tint.withAlphaComponent(0).cgColor,
            ]
            body.locations = [0, 0.26, 0.50, 0.72, 1]
            body.startPoint = CGPoint(x: 0.5, y: 0.5)
            body.endPoint = CGPoint(x: 1, y: 1)
            orb.addSublayer(body)

            // The specular glint, sitting up and to the left of the core the
            // way a lit sphere's does. Small, offset, and the one hard-ish
            // value in the orb — it is what makes the soft shape read as glass.
            let glint = CAGradientLayer()
            glint.type = .radial
            glint.bounds = CGRect(x: 0, y: 0, width: size * 0.38, height: size * 0.38)
            glint.position = CGPoint(x: size * 0.43, y: size * 0.58)
            glint.colors = [
                NSColor.white.withAlphaComponent(0.95).cgColor,
                NSColor.white.withAlphaComponent(0.35).cgColor,
                NSColor.white.withAlphaComponent(0).cgColor,
            ]
            glint.locations = [0, 0.45, 1]
            glint.startPoint = CGPoint(x: 0.5, y: 0.5)
            glint.endPoint = CGPoint(x: 1, y: 1)
            orb.addSublayer(glint)

            ring.addSublayer(orb)
            orbs.append(orb)
        }
    }

    /// Where orb `index` sits, and how big and bright it is, `progress` of
    /// the way through a lap. The ring is a plain circle seen head-on; all
    /// the life comes from a swell travelling round it faster than the orbs
    /// do, so the ball being magnified keeps handing off to its neighbour.
    private func sample(index: Int, progress: Double) -> (position: CGPoint, scale: CGFloat, opacity: CGFloat) {
        let phase = Double(index) / Double(Self.orbCount) * 2 * .pi
        let angle = phase - 2 * .pi * progress

        // The whole cluster draws one slow breath a lap, which keeps the
        // orbit from reading as a fixed track the orbs are pinned to.
        let radius = orbitRadius * (1 + 0.05 * CGFloat(sin(2 * .pi * progress)))

        // Whole laps only, or the wave would not land where it started and
        // the loop would show a seam.
        let swell = CGFloat((1 + sin(phase - 2 * .pi * Self.swellLaps * progress)) / 2)

        return (
            position: CGPoint(
                x: diameter / 2 + cos(angle) * Double(radius),
                y: diameter / 2 + sin(angle) * Double(radius)
            ),
            scale: 0.66 + 0.62 * swell,
            // Never below half: an orb faded further than that stops glowing
            // and starts looking like a grey disc.
            opacity: 0.52 + 0.48 * swell
        )
    }

    // MARK: - Lifecycle

    override func layout() {
        super.layout()
        ring.position = CGPoint(x: bounds.midX, y: bounds.midY)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let window else { return }
        let scale = window.backingScaleFactor
        ring.contentsScale = scale
        for orb in orbs {
            orb.contentsScale = scale
            orb.sublayers?.forEach { $0.contentsScale = scale }
        }
        // CA drops animations whenever a layer leaves the tree (state flips
        // recreate this control), so reinstall on every attach.
        restartAnimations()
    }

    private func restartAnimations() {
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            installStillPulse()
            return
        }

        for (index, orb) in orbs.enumerated() {
            orb.removeAllAnimations()

            var positions: [NSValue] = []
            var scales: [NSNumber] = []
            var opacities: [NSNumber] = []
            var depths: [NSNumber] = []
            // The closing sample repeats the opening one so the loop joins
            // without a seam.
            for step in 0...Self.sampleCount {
                let frame = sample(index: index, progress: Double(step) / Double(Self.sampleCount))
                positions.append(NSValue(point: frame.position))
                scales.append(NSNumber(value: Double(frame.scale)))
                opacities.append(NSNumber(value: Double(frame.opacity)))
                // The swelling orb passes in front of its neighbours rather
                // than under them. Only the ordering matters, and scale
                // already tracks where the wave is.
                depths.append(NSNumber(value: Double(frame.scale) * 10))
            }

            let group = CAAnimationGroup()
            group.animations = [
                keyframe("position", values: positions),
                keyframe("transform.scale", values: scales),
                keyframe("opacity", values: opacities),
                keyframe("zPosition", values: depths),
            ]
            group.duration = Self.spinPeriod
            group.repeatCount = .infinity
            orb.add(group, forKey: "orbit")

            // Resting state, so a dropped animation leaves the cluster laid
            // out rather than stacked at the centre.
            let rest = sample(index: index, progress: 0)
            orb.position = rest.position
            orb.opacity = Float(rest.opacity)
        }
    }

    private func keyframe(_ keyPath: String, values: [Any]) -> CAKeyframeAnimation {
        let animation = CAKeyframeAnimation(keyPath: keyPath)
        animation.values = values
        animation.calculationMode = .linear
        animation.duration = Self.spinPeriod
        return animation
    }

    /// Reduced motion: the ring holds its shape and only breathes in
    /// brightness, staggered round the circle.
    private func installStillPulse() {
        for (index, orb) in orbs.enumerated() {
            orb.removeAllAnimations()
            let rest = sample(index: index, progress: 0)
            orb.position = rest.position
            orb.setValue(rest.scale, forKeyPath: "transform.scale")

            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 0.30
            fade.toValue = 1.0
            fade.duration = Self.spinPeriod
            fade.autoreverses = true
            fade.repeatCount = .infinity
            fade.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            fade.timeOffset = Double(index) / Double(Self.orbCount) * Self.spinPeriod * 2
            orb.add(fade, forKey: "pulse")
        }
    }
}
