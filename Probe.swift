import AVFoundation
final class ProbeState: @unchecked Sendable {
    private let lock = NSLock()
    private var code = 0
    private var running = true
    func poll(_ value:Int32)->Int32 {
        lock.lock(); defer { lock.unlock() }
        code = Int(value)
        return running ? 0:1
    }
    func stop() { lock.lock(); running = false; lock.unlock() }
    func reset() { lock.lock(); running = true; code = -2; lock.unlock() }
    func status() -> Int { lock.lock(); defer { lock.unlock() }; return code }
}
let probeState = ProbeState()
func launchStream(_ master:UInt32,_ other:UInt32) throws -> Task<Int32,Never> {
    let click = try reference()
    let outside = sweep
    probeState.reset()
    return Task.detached(priority:.userInitiated) {
        let code = terraceTone(master,other,{probeState.poll($0)},click,Int32(click.count),outside,Int32(outside.count))
        report("Stream ended \(code)")
        return code
    }
}
