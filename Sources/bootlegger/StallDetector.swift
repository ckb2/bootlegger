/// Decides when missing audio is worth warning about.
///
/// macOS starts the tap only once Music produces sound, and Music says it is
/// playing while a stream is still buffering. So a stall is reported only after
/// it has lasted several checks in a row.
struct StallDetector {
    enum Change { case stalled, recovered }

    /// Checks run every three seconds, so this is about nine seconds.
    var checksBeforeWarning = 3
    private var stalledChecks = 0
    private var reported = false

    mutating func update(isStalled: Bool, isFlowing: Bool) -> Change? {
        guard isStalled else {
            stalledChecks = 0
            guard reported, isFlowing else { return nil }
            reported = false
            return .recovered
        }
        stalledChecks += 1
        guard !reported, stalledChecks >= checksBeforeWarning else { return nil }
        reported = true
        return .stalled
    }
}
