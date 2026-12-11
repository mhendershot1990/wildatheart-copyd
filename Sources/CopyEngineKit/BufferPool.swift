import Dispatch
import Foundation

/// wah-copyd (M2): one reusable, page-aligned I/O buffer.
///
/// The copy/verify loops read into these with `read(2)` and write from them
/// with `write(2)`, instead of `FileHandle.read(upToCount:)`, which allocated a
/// fresh autoreleased `NSData` per chunk. On the Swift-concurrency / GCD
/// threads the engine runs on, those autorelease pools were not drained until
/// a whole file finished, so copying a 3 GB file kept every one of its 8 MiB
/// chunks alive — the measured 6.7 GB peak on a 7 GB card.
public final class ChunkBuffer: @unchecked Sendable {
    public let capacity: Int
    public let pointer: UnsafeMutableRawPointer
    /// Valid bytes after the last fill.
    public var count = 0

    init(capacity: Int) {
        self.capacity = capacity
        self.pointer = UnsafeMutableRawPointer.allocate(byteCount: capacity, alignment: Int(getpagesize()))
    }

    deinit {
        pointer.deallocate()
    }

    public var bytes: UnsafeRawBufferPointer {
        UnsafeRawBufferPointer(start: pointer, count: count)
    }
}

/// wah-copyd (M2): a process-wide budget for copy/verify buffers.
///
/// Every in-flight file acquires all the buffers it needs up front
/// (read-ahead pair, plus one per destination for parallel verify) and returns
/// them when it finishes. When the budget is exhausted, further files simply
/// wait — so peak buffer memory is bounded by `budgetBytes` no matter how
/// many jobs × files × destinations are configured.
///
/// Acquisition is all-or-nothing, and a holder never asks for more while
/// holding, so there is no deadlock. A request larger than the whole budget
/// is still granted when nothing else is in use (it would otherwise never
/// run), which keeps a misconfigured chunk size slow rather than stuck.
///
/// Memory pressure: on a system `warning` the effective budget halves; on
/// `critical` it drops to a single file's worth, until pressure returns to
/// normal. Observers (e.g. wah-copyd's event stream) are told about changes.
public final class BufferPool: @unchecked Sendable {
    public enum Pressure: String, Sendable {
        case normal, warning, critical
    }

    public static let shared = BufferPool(budgetBytes: defaultBudget)

    /// min(1 GiB, 10% of physical memory), never below 64 MiB.
    public static var defaultBudget: Int {
        let tenth = Int(ProcessInfo.processInfo.physicalMemory / 10)
        return max(64 << 20, min(1 << 30, tenth))
    }

    public let budgetBytes: Int
    private let condition = NSCondition()
    private var inUseBytes = 0
    private var free: [Int: [ChunkBuffer]] = [:]
    private var freeBytes = 0
    private var pressure: Pressure = .normal
    private var observers: [@Sendable (Pressure) -> Void] = []
    private var pressureSource: DispatchSourceMemoryPressure?

    /// High-water mark of bytes handed out (tests and diagnostics).
    public private(set) var peakInUseBytes = 0

    public init(budgetBytes: Int, watchMemoryPressure: Bool = true) {
        self.budgetBytes = budgetBytes
        if watchMemoryPressure { startPressureWatch() }
    }

    deinit {
        pressureSource?.cancel()
    }

    private var effectiveBudget: Int {
        switch pressure {
        case .normal: budgetBytes
        case .warning: budgetBytes / 2
        case .critical: 0  // only the "nothing else in use" escape hatch admits work
        }
    }

    /// Blocks until `count` buffers of `size` bytes fit in the budget.
    public func acquire(count: Int, size: Int) -> [ChunkBuffer] {
        let request = count * size
        condition.lock()
        while inUseBytes > 0, inUseBytes + request > effectiveBudget {
            condition.wait()
        }
        inUseBytes += request
        peakInUseBytes = max(peakInUseBytes, inUseBytes)
        var buffers: [ChunkBuffer] = []
        buffers.reserveCapacity(count)
        for _ in 0..<count {
            if let reused = free[size]?.popLast() {
                freeBytes -= size
                reused.count = 0
                buffers.append(reused)
            } else {
                buffers.append(ChunkBuffer(capacity: size))
            }
        }
        condition.unlock()
        return buffers
    }

    public func release(_ buffers: [ChunkBuffer]) {
        condition.lock()
        for buffer in buffers {
            inUseBytes -= buffer.capacity
            // Keep idle buffers for reuse only while under budget and calm;
            // otherwise give the memory back to the system.
            if pressure == .normal, freeBytes + inUseBytes + buffer.capacity <= budgetBytes {
                free[buffer.capacity, default: []].append(buffer)
                freeBytes += buffer.capacity
            }
        }
        condition.broadcast()
        condition.unlock()
    }

    public var currentPressure: Pressure {
        condition.lock()
        defer { condition.unlock() }
        return pressure
    }

    public func addPressureObserver(_ observer: @escaping @Sendable (Pressure) -> Void) {
        condition.lock()
        observers.append(observer)
        condition.unlock()
    }

    /// Applies a pressure level (called by the system source; public for tests).
    public func setPressure(_ level: Pressure) {
        condition.lock()
        let changed = level != pressure
        pressure = level
        if level != .normal {
            free.removeAll()
            freeBytes = 0
        }
        let toNotify = changed ? observers : []
        condition.broadcast()
        condition.unlock()
        for observer in toNotify { observer(level) }
    }

    private func startPressureWatch() {
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.normal, .warning, .critical], queue: .global())
        source.setEventHandler { [weak self, weak source] in
            guard let self, let event = source?.data else { return }
            if event.contains(.critical) {
                self.setPressure(.critical)
            } else if event.contains(.warning) {
                self.setPressure(.warning)
            } else {
                self.setPressure(.normal)
            }
        }
        source.resume()
        pressureSource = source
    }
}

// MARK: - POSIX I/O helpers

enum PosixIO {
    /// Reads until `buffer` is full or EOF; retries EINTR. Sets `buffer.count`.
    static func fill(_ buffer: ChunkBuffer, from fd: Int32) throws {
        var total = 0
        while total < buffer.capacity {
            let n = read(fd, buffer.pointer + total, buffer.capacity - total)
            if n > 0 {
                total += n
            } else if n == 0 {
                break
            } else if errno != EINTR {
                buffer.count = total
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }
        buffer.count = total
    }

    /// Writes all `count` bytes; retries EINTR and short writes.
    static func writeAll(_ fd: Int32, _ pointer: UnsafeRawPointer, _ count: Int) throws {
        var written = 0
        while written < count {
            let n = write(fd, pointer + written, count - written)
            if n > 0 {
                written += n
            } else if n < 0, errno == EINTR {
                continue
            } else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }
    }

    /// Files at least this large bypass the unified buffer cache (`F_NOCACHE`):
    /// copying a multi-GB card otherwise fills RAM with cached pages, and a
    /// verify re-read should come from the media, not from cache.
    static let noCacheThreshold: Int64 = 16 << 20

    static func setNoCache(_ fd: Int32) {
        _ = fcntl(fd, F_NOCACHE, 1)
    }
}
