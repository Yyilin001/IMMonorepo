import Dispatch
import NIOPosix

/// A process-wide fixed set of CPU workers for admitted streaming message RPCs.
/// Each bounded batch can register its rooms concurrently. The network loop,
/// control calls and PostgreSQL connection loops keep their own scheduling.
final class IMInboundMessageExecutor: TaskExecutor {
    private let pool: NIOThreadPool

    init(threads: Int) {
        pool = NIOThreadPool(numberOfThreads: threads)
        pool.start()
    }

    func enqueue(_ job: consuming ExecutorJob) {
        let job = UnownedJob(job)
        pool.submit { state in
            switch state {
            case .active:
                job.runSynchronously(on: self.asUnownedTaskExecutor())
            case .cancelled:
                // A child can outlive an RPC. Swift requires all previously
                // created jobs to run, including cleanup after pool shutdown.
                DispatchQueue.global().async {
                    job.runSynchronously(on: self.asUnownedTaskExecutor())
                }
            }
        }
    }

    func shutdown() async throws { try await pool.shutdownGracefully() }
}
