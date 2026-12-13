#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// The monotonic clock behind `HeartbeatEvent.monotonicNanoseconds`.
///
/// An external watchdog decides staleness by subtracting an event's
/// `monotonicNanoseconds` from the current reading of the **same** clock on
/// the same host. Readings are not comparable across hosts or reboots.
///
/// | Platform | Clock | System sleep |
/// |---|---|---|
/// | Darwin | `CLOCK_UPTIME_RAW` (`mach_absolute_time` in nanoseconds) | Not counted |
/// | Linux | `CLOCK_MONOTONIC` | Not counted |
///
/// Do not compare against Darwin's `CLOCK_MONOTONIC`: it keeps counting while
/// the machine sleeps, so the difference grows with every sleep since boot.
public enum HeartbeatClock {

    /// Read the current value of the heartbeat clock in nanoseconds.
    public static func now() throws(HeartbeatClockError) -> UInt64 {
#if canImport(Darwin)
        let nanoseconds = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        guard nanoseconds != 0 else {
            throw .unavailable(errno: errno)
        }
        return nanoseconds
#elseif canImport(Glibc) || canImport(Musl)
        var time = timespec()
        guard clock_gettime(CLOCK_MONOTONIC, &time) == 0 else {
            throw .unavailable(errno: errno)
        }
        return UInt64(time.tv_sec) * 1_000_000_000 + UInt64(time.tv_nsec)
#else
#error("HeartbeatClock has no monotonic clock implementation for this platform.")
#endif
    }
}

/// Failure to read the heartbeat clock.
public enum HeartbeatClockError: Error, Sendable, Equatable {
    /// The system clock call failed with the given `errno`.
    case unavailable(errno: Int32)
}
