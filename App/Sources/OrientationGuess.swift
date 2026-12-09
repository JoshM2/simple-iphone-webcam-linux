import CoreMotion

/// Guesses how the phone is being held from one accelerometer reading.
/// This uses gravity rather than UIDevice orientation, so it still works with Rotation Lock on.
enum OrientationGuess {
    private static let motion = CMMotionManager()

    /// Calls `completion` on the main queue with the rotation matching how the phone is held,
    /// or nil if it is lying (nearly) flat or has no accelerometer.
    static func current(_ completion: @escaping (RotationChoice?) -> Void) {
        guard motion.isAccelerometerAvailable else { return completion(nil) }
        var done = false
        motion.accelerometerUpdateInterval = 0.05
        motion.startAccelerometerUpdates(to: .main) { data, _ in
            guard !done else { return }
            done = true
            motion.stopAccelerometerUpdates()
            guard let g = data?.acceleration else { return completion(nil) }
            completion(rotation(x: g.x, y: g.y))
        }
    }

    /// `x` and `y` are gravity along the screen's width and height, in g; it pulls toward the lowest edge.
    static func rotation(x: Double, y: Double) -> RotationChoice? {
        // Lying flat (or close to it), gravity is mostly into the screen: no way to tell which edge is down.
        guard (x * x + y * y).squareRoot() > 0.4 else { return nil }
        if abs(y) >= abs(x) { return y < 0 ? .r90 : .r270 }
        return x < 0 ? .r0 : .r180
    }
}
