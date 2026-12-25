import Darwin

/// macOS GUI apps normally start with a soft limit of 256 open files, which a
/// large Downloads folder can exhaust.
enum ProcessDescriptorLimit {
    static let desiredSoftLimit: rlim_t = 8_192

    static var current: Int {
        var limit = rlimit()
        guard getrlimit(RLIMIT_NOFILE, &limit) == 0 else { return 256 }
        return Int(clamping: limit.rlim_cur)
    }

    /// Never lowers an existing limit. Callers must still respect `current`,
    /// because the hard limit may not allow the desired value.
    static func raise() {
        var limit = rlimit()
        guard getrlimit(RLIMIT_NOFILE, &limit) == 0 else { return }
        let target = min(desiredSoftLimit, limit.rlim_max)
        guard limit.rlim_cur < target else { return }
        limit.rlim_cur = target
        _ = setrlimit(RLIMIT_NOFILE, &limit)
    }
}
