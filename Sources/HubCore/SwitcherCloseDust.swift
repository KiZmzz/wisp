import Foundation

/// The numbers behind the particle dissolve a closed card leaves behind.
///
/// They are not invented. They were measured frame by frame from a 60 fps recording of
/// Glide3 3.2.9's window switcher (3616×2160, 1808×1080 logical points, so one pixel in the
/// analysis is one point) while windows were being closed from the grid:
///
/// * The card's content is gone within one or two frames — the changed area inside the card
///   drops from 17.8% to 3.9% between frame 0 and frame 1 (16 ms) — while a field of small
///   bright specks stays behind and fades out.
/// * Those specks measure 200–340 per frame with a mean area of 8–14 px², i.e. a diameter of
///   roughly 3.2–4.2 pt (the first frame reads 23 px² ≈ 5.4 pt because the card's own edges
///   are still in the frame).
/// * They are neutral in colour (channel spread under 3/255) and *brighter* than the card
///   they came from: mean luminance 140–160 with peaks at 255.
/// * The whole event is over in 0.20 s, and it ends abruptly — the speck count falls from
///   about 250 to about a dozen between 0.183 s and 0.200 s rather than trailing off.
/// * Nothing leaves the card's own rectangle: across the event, not one speck was found
///   outside it. Closing several windows at once produces the same field per card,
///   in parallel.
///
/// Keeping these as data rather than literals inside the animation gives the behaviour a
/// test: the ranges, the particle count and the opacity curve can be asserted without
/// rendering anything.
public enum SwitcherCloseDust {
    /// How long a single speck lives, in seconds. The measured field was still ~250 specks
    /// at 0.183 s and down to a dozen at 0.200 s, which bounds a speck's life at ~0.19 s.
    public static let lifetime: ClosedRange<Double> = 0.15...0.19
    /// Speck diameter in points.
    public static let diameter: ClosedRange<Double> = 3.2...4.4
    /// Extra wait before a speck starts fading, in seconds. Short: the field appears at once.
    public static let delay: ClosedRange<Double> = 0...0.025
    /// Total outward travel of a speck, in points. Small on purpose — the field must stay
    /// inside the card it replaces.
    public static let drift: ClosedRange<Double> = 0...4
    /// Longest a single speck can stay on screen, including its delay.
    public static var maximumLifetime: Double { lifetime.upperBound + delay.upperBound }
    /// Total length of the effect, including the tail after the last speck.
    public static var duration: Double { maximumLifetime + 0.03 }
    /// The most specks one card may produce. The reference peaked at 340.
    public static let maximumParticles = 340
    /// The fewest, so a small card still reads as a dissolve rather than a fade.
    public static let minimumParticles = 90
    /// Points of card area per speck. Tuned so the switcher's real card sizes (150–260 pt
    /// wide, 112 pt tall) all land inside the measured 200–340 band rather than only the
    /// middle of it.
    public static let pointsPerParticle = 70.0

    /// How many specks a card of this size produces.
    ///
    /// Area-driven so a wide card does not look sparse next to a small one, then clamped:
    /// below `minimumParticles` the effect stops reading as dust, above `maximumParticles`
    /// it becomes a haze that costs GPU time for no visible gain.
    public static func particleCount(width: Double, height: Double) -> Int {
        guard width > 0, height > 0 else { return 0 }
        let count = Int((width * height) / pointsPerParticle)
        return min(maximumParticles, max(minimumParticles, count))
    }

    /// Opacity of a speck at a fraction of its own life, `0...1`.
    ///
    /// Front-loaded: the measured field is densest immediately and thins out, so most of the
    /// fade happens early. Clamped so callers cannot ask for more than full or less than
    /// none.
    public static func opacity(fraction: Double) -> Double {
        let t = min(max(fraction, 0), 1)
        return pow(1 - t, 1.6)
    }

    /// Whether a speck of `diameter` drifting `distance` stays inside a card of this size.
    ///
    /// The measured field never left the card, so the animation must not either: a speck may
    /// travel at most from its own position to the nearest edge, and the drift budget is
    /// capped by half the shorter side.
    public static func staysInside(card: (width: Double, height: Double), diameter: Double) -> Bool {
        let budget = min(card.width, card.height) / 2
        return diameter / 2 + drift.upperBound <= budget
    }
}

/// One speck of the dissolve, in the card's own coordinate space (origin top-left, points).
///
/// Produced as data so the field can be asserted without rendering: a test can check that
/// every speck starts and ends inside the card, that sizes and lifetimes stay in the measured
/// ranges, and that the same card always produces the same field.
public struct CloseSpeck: Equatable, Sendable {
    public let origin: CGPoint
    public let destination: CGPoint
    public let diameter: Double
    public let delay: Double
    public let life: Double

    public init(origin: CGPoint, destination: CGPoint, diameter: Double, delay: Double, life: Double) {
        self.origin = origin
        self.destination = destination
        self.diameter = diameter
        self.delay = delay
        self.life = life
    }

    /// When this speck is completely gone, relative to the start of the effect.
    public var ends: Double { delay + life }
}

extension SwitcherCloseDust {
    /// The whole field for a card of this size.
    ///
    /// `seed` keeps a card's dissolve identical between runs (and between a real close and a
    /// test); it should be derived from the card's identity, not from the clock.
    public static func specks(width: Double, height: Double, seed: UInt64) -> [CloseSpeck] {
        let count = particleCount(width: width, height: height)
        guard count > 0 else { return [] }
        var random = SplitMix64(seed: seed)
        var specks: [CloseSpeck] = []
        specks.reserveCapacity(count)
        for _ in 0..<count {
            let size = Double.random(in: self.diameter, using: &random)
            let origin = CGPoint(x: Double.random(in: 0...width, using: &random),
                                 y: Double.random(in: 0...height, using: &random))
            let distance = Double.random(in: self.drift, using: &random)
            let angle = Double.random(in: 0...(2 * .pi), using: &random)
            // The measured field never crossed the card's edges, so the destination is
            // clamped in rather than the travel being trusted.
            let half = size / 2
            let destination = CGPoint(
                x: min(max(origin.x + cos(angle) * distance, half), max(half, width - half)),
                y: min(max(origin.y + sin(angle) * distance, half), max(half, height - half)))
            specks.append(CloseSpeck(origin: origin,
                                     destination: destination,
                                     diameter: size,
                                     delay: Double.random(in: self.delay, using: &random),
                                     life: Double.random(in: self.lifetime, using: &random)))
        }
        return specks
    }
}

/// Small deterministic generator: a card's field must not change between runs.
struct SplitMix64: RandomNumberGenerator {
    private var state: UInt64
    init(seed: UInt64) { state = seed | 1 }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
