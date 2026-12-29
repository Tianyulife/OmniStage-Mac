import Foundation

@main struct SchedulingTest {
    static func main() {
        for role in AudioScheduling.allCases {
            let done = DispatchSemaphore(value: 0)
            let worker = Thread {
                let status = role.enable()
                print(status)
                guard status.contains(" verified ") else { exit(1) }
                done.signal()
            }
            worker.qualityOfService = .userInteractive
            worker.start()
            precondition(done.wait(timeout: .now() + 3) == .success)
        }
    }
}
