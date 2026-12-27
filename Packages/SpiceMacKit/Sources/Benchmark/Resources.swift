import Darwin

/// What the process has used until now.
struct Resources {
    /// Hardly depends on what else the Mac is doing, unlike the time.
    let instructions: UInt64
    /// Memory as Activity Monitor counts it.
    let footprint: UInt64
    /// Its highest value.
    let peakFootprint: UInt64

    static var now: Resources {
        var usage = rusage_info_v4()
        let usageResult = withUnsafeMutablePointer(to: &usage) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0) }
        }
        precondition(usageResult == 0)
        return Resources(
            instructions: usage.ri_instructions, footprint: usage.ri_phys_footprint,
            peakFootprint: usage.ri_lifetime_max_phys_footprint)
    }
}

/// Seconds since an arbitrary moment.
enum Clock {
    static var wall: Double { Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1e9 }
    /// Work of this thread only: without the time spent waiting, or while others run.
    static var thread: Double { Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)) / 1e9 }
}

extension [Double] {
    /// `fraction` goes from 0 to 1.
    func percentile(_ fraction: Double) -> Double {
        let sorted = sorted()
        return sorted.isEmpty ? 0 : sorted[Swift.min(sorted.count - 1, Int((Double(sorted.count - 1) * fraction).rounded()))]
    }

    var median: Double { percentile(0.5) }
}
