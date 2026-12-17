import Foundation

/// An analytic spring in the `response` / `dampingRatio` form.
///
/// Recovered from PrimoDock 0.12.0's `SpringValue` (`0x1002d7f74` initialiser,
/// `0x1003d…` step): the struct is `{value, velocity, target, response, dampingRatio}`
/// and `isSettled` is `|value - target| < 0.001 && |velocity| < 0.01`. `response` is the
/// period in seconds and `dampingRatio` is zeta, so `omega = 2 * pi / response` — the
/// same parameterisation SwiftUI's `.spring(response:dampingFraction:)` uses, and not a
/// stiffness/damping/mass triple.
public struct SpringValue: Equatable, Sendable {
    public var value: Double
    public var velocity: Double
    public var target: Double
    public var response: Double
    public var dampingRatio: Double

    /// `isSettled` thresholds, read as `0x3F50624DD2F1A9FC` (0.001) and
    /// `0x3F847AE147AE147B` (0.01).
    public static let settledDistance = 0.001
    public static let settledVelocity = 0.01

    public init(value: Double, target: Double? = nil, response: Double, dampingRatio: Double) {
        self.value = value
        self.velocity = 0
        self.target = target ?? value
        self.response = response
        self.dampingRatio = dampingRatio
    }

    public var isSettled: Bool {
        abs(value - target) < Self.settledDistance && abs(velocity) < Self.settledVelocity
    }

    /// Snap to the target and stop. Used when the pointer leaves the bar so the next
    /// hover does not start from a half-finished spring.
    public mutating func settle() { value = target; velocity = 0 }

    /// Advance the closed-form solution by `dt` seconds.
    public mutating func step(_ dt: Double) {
        guard dt > 0, dt.isFinite, response > 0 else { return }
        let omega = 2 * Double.pi / response
        let zeta = max(0, dampingRatio)
        let x0 = value - target
        let v0 = velocity
        var x: Double
        var v: Double
        if zeta < 1 {
            let damped = omega * (1 - zeta * zeta).squareRoot()
            let decay = exp(-zeta * omega * dt)
            let cosT = cos(damped * dt), sinT = sin(damped * dt)
            let a = x0
            let b = (v0 + zeta * omega * x0) / damped
            x = decay * (a * cosT + b * sinT)
            v = decay * ((b * damped - zeta * omega * a) * cosT + (-a * damped - zeta * omega * b) * sinT)
        } else if zeta == 1 {
            let decay = exp(-omega * dt)
            let c = v0 + omega * x0
            x = decay * (x0 + c * dt)
            v = decay * (v0 - omega * c * dt)
        } else {
            let root = omega * (zeta * zeta - 1).squareRoot()
            let r1 = -zeta * omega + root
            let r2 = -zeta * omega - root
            let c2 = (v0 - r1 * x0) / (r2 - r1)
            let c1 = x0 - c2
            let e1 = exp(r1 * dt), e2 = exp(r2 * dt)
            x = c1 * e1 + c2 * e2
            v = c1 * r1 * e1 + c2 * r2 * e2
        }
        guard x.isFinite, v.isFinite else { settle(); return }
        value = target + x
        velocity = v
    }
}

/// `DockLens`: the pointer position and the magnification strength, each smoothed by a
/// spring, driving the same raised-cosine window as `DockMagnification`.
///
/// Defaults are the ones stored at `0x1005f6470` and `0x1005f6480`:
/// `x` = (response 0.16, dampingRatio 0.82), `amount` = (response 0.24, dampingRatio 0.72).
public struct DockLens: Equatable, Sendable {
    public var x: SpringValue
    public var amount: SpringValue
    /// Whether the pointer is currently considered to be on the bar.
    public private(set) var isFollowing = false

    public static let response = 0.16
    public static let dampingRatio = 0.82
    public static let amountResponse = 0.24
    public static let amountDampingRatio = 0.72

    public init() {
        x = SpringValue(value: 0, response: Self.response, dampingRatio: Self.dampingRatio)
        amount = SpringValue(value: 0, response: Self.amountResponse, dampingRatio: Self.amountDampingRatio)
    }

    /// Point at the bar, or `nil` once the pointer leaves it.
    public mutating func follow(pointerX: Double?) {
        if let pointerX {
            // The very first sample must not animate in from a stale position.
            if !isFollowing { x.value = pointerX; x.velocity = 0 }
            isFollowing = true
            x.target = pointerX
            amount.target = 1
        } else {
            isFollowing = false
            amount.target = 0
        }
    }

    public mutating func step(_ dt: Double) {
        x.step(dt)
        amount.step(dt)
    }

    public var isSettled: Bool { x.isSettled && amount.isSettled }

    /// Stop both springs where they are and jump to the resting state.
    public mutating func rest() {
        isFollowing = false
        amount.target = 0
        amount.settle()
        x.settle()
    }

    /// `DockLens.scale(center:metrics:)`. The same raised-cosine window as
    /// `DockMagnification.scale`, scaled by the smoothed strength.
    public func scale(center: Double, metrics: DockMetrics) -> Double {
        let strength = min(max(amount.value, 0), 1)
        guard strength > 0 else { return 1 }
        return 1 + (DockMagnification.scale(distance: center - x.value, metrics: metrics) - 1) * strength
    }

    /// `DockLens.rawDisplacement(center:metrics:)`.
    public func rawDisplacement(center: Double, metrics: DockMetrics) -> Double {
        DockMagnification.displacement(distance: center - x.value, metrics: metrics)
    }

    /// `DockLens.displacement(center:separators:metrics:)`.
    ///
    /// A separator is a hard boundary: a tile left of one is never pushed past it, which
    /// is what keeps a spacer group from collapsing into its neighbour.
    public func displacement(center: Double, separators: [Double], metrics: DockMetrics) -> Double {
        let strength = min(max(amount.value, 0), 1)
        guard strength > 0 else { return 0 }
        var value = rawDisplacement(center: center, metrics: metrics) * strength
        for separator in separators {
            if center < separator { value = min(value, separator - center) }
            else if center > separator { value = max(value, separator - center) }
        }
        return value
    }

    /// `DockLens.anchor(separators:metrics:)`: which separator the lens is measured from.
    /// With no separators the lens is anchored on the pointer itself.
    public func anchor(separators: [Double], metrics: DockMetrics) -> Double {
        guard !separators.isEmpty else { return x.value }
        return separators.min { abs($0 - x.value) < abs($1 - x.value) } ?? x.value
    }
}
