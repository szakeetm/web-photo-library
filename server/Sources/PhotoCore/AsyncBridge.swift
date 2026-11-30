import Foundation

/// Waits, on a thread that may block (a job's, a test's), for async work: AVFoundation only offers async
/// APIs for loading a duration or a frame, and the scanner, the jobs and the analysis are synchronous.
///
/// The work runs on its own dispatch queue, not Swift's shared thread pool: a caller that happens to
/// be on that pool (a test, a request) would otherwise block one of its few threads waiting for work
/// that needs one too. With enough such waits at once, every pool thread waits and nothing runs.
public enum AsyncBridge {
    final class QueueExecutor: TaskExecutor {
        let queue = DispatchQueue(label: "photo.async-bridge", qos: .userInitiated, attributes: .concurrent)
        func enqueue(_ job: consuming ExecutorJob) {
            let job = UnownedJob(job)
            let me = asUnownedTaskExecutor()
            queue.async { job.runSynchronously(on: me) }
        }
    }

    static let executor = QueueExecutor()

    public static func wait<T: Sendable>(_ work: @escaping @Sendable () async throws -> T) throws -> T {
        let result = LockedBox<Result<T, Error>?>(nil)
        let done = DispatchSemaphore(value: 0)
        Task(executorPreference: executor) {
            let r: Result<T, Error>
            do { r = .success(try await work()) } catch { r = .failure(error) }
            result.mutate { $0 = r }
            done.signal()
        }
        done.wait()
        return try result.value!.get()
    }
}
