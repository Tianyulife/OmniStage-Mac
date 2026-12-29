import Darwin

// Only call on dedicated L2 threads. Never change a shared dispatch worker.
enum AudioScheduling: String, CaseIterable {
    case capture, relay, bridge, playback

    func enable() -> String {
        let prefix = "L2 Mach RT \(rawValue)"
        var timebase = mach_timebase_info_data_t()
        guard mach_timebase_info(&timebase) == KERN_SUCCESS, timebase.numer > 0 else {
            return "\(prefix) unavailable: timebase; retaining QoS"
        }
        func ticks(_ microseconds: UInt64) -> UInt32 {
            UInt32(microseconds * 1000 * UInt64(timebase.denom) / UInt64(timebase.numer))
        }
        // One 10 ms quantum. Leave room for Core Audio and other system work.
        let budget: UInt64
        switch self {
        case .capture: budget = 1000
        case .relay, .bridge: budget = 500
        case .playback: budget = 2000
        }
        var request = thread_time_constraint_policy_data_t(
            period: ticks(10000), computation: ticks(budget),
            constraint: ticks(budget * 2), preemptible: 1)
        let thread = pthread_mach_thread_np(pthread_self())
        let flavor = thread_policy_flavor_t(THREAD_TIME_CONSTRAINT_POLICY)
        let size = MemoryLayout.size(ofValue: request) / MemoryLayout<integer_t>.stride
        var count = mach_msg_type_number_t(size)
        let result = withUnsafeMutablePointer(to: &request) {
            $0.withMemoryRebound(to: integer_t.self, capacity: size) {
                thread_policy_set(thread, flavor, $0, count)
            }
        }
        guard result == KERN_SUCCESS else {
            return "\(prefix) rejected code=\(result); retaining QoS"
        }
        var actual = thread_time_constraint_policy_data_t()
        var isDefault: boolean_t = 0
        let read = withUnsafeMutablePointer(to: &actual) {
            $0.withMemoryRebound(to: integer_t.self, capacity: size) {
                thread_policy_get(thread, flavor, $0, &count, &isDefault)
            }
        }
        guard read == KERN_SUCCESS, isDefault == 0, actual.period == request.period,
              actual.computation == request.computation, actual.constraint == request.constraint,
              actual.preemptible == request.preemptible else {
            return "\(prefix) unverified actual=\(actual) requested=\(request) read=\(read) default=\(isDefault)"
        }
        return "\(prefix) verified budget_us=\(budget) period_us=10000"
    }
}
