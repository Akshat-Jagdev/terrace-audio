import AVFoundation
import CoreAudio
import os

let calibrationLog = Logger(subsystem: "local.akshat.TerraceAudio", category:"Calibration")
func report(_ text:String) { NSLog("%@",text); calibrationLog.notice("\(text, privacy: .public)") }

// A dedicated input avoids switching the Bluetooth devices into headset mode.
final class MacMic: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable {
    private let session = AVCaptureSession()
    private let queue = DispatchQueue(label:"local.terrace.mic")
    private let lock = NSLock()
    private var data = [Float]()
    static func find() throws -> AVCaptureDevice {
        let available = AVCaptureDevice.DiscoverySession(deviceTypes:[.microphone],mediaType:.audio,position:.unspecified)
        guard let mic = available.devices.first(where: {
            $0.isConnected && UInt32(bitPattern:$0.transportType) == kAudioDeviceTransportTypeBuiltIn
        }) else { throw Failure("No built-in microphone available. Open the Mac lid and retry.") }
        return mic
    }
    func open() async throws {
        let input = try AVCaptureDeviceInput(device: Self.find())
        let output = AVCaptureAudioDataOutput()
        output.audioSettings = [AVFormatIDKey:kAudioFormatLinearPCM, AVSampleRateKey:48000,
            AVNumberOfChannelsKey:1, AVLinearPCMBitDepthKey:32, AVLinearPCMIsFloatKey:true,
            AVLinearPCMIsBigEndianKey:false, AVLinearPCMIsNonInterleaved:false]
        output.setSampleBufferDelegate(self, queue:queue)
        guard session.canAddInput(input) else { throw Failure("Cannot open the Mac microphone.") }
        session.addInput(input)
        guard session.canAddOutput(output) else { throw Failure("Cannot read the Mac microphone.") }
        session.addOutput(output)
        session.startRunning()
        guard session.isRunning else { throw Failure("Mac microphone did not start. Check microphone access.") }
    }
    func close() {
        if session.isRunning { session.stopRunning() }
        _ = take()
    }
    func captureOutput(_ output:AVCaptureOutput, didOutput buffer:CMSampleBuffer, from connection:AVCaptureConnection) {
        guard let block = CMSampleBufferGetDataBuffer(buffer),
              let fmt = CMSampleBufferGetFormatDescription(buffer),
              let audio = CMAudioFormatDescriptionGetStreamBasicDescription(fmt)?.pointee,
              audio.mSampleRate == 48000, audio.mBytesPerFrame == 4, audio.mChannelsPerFrame == 1,
              audio.mFormatFlags & kAudioFormatFlagIsFloat != 0 else { return }
        let n = CMBlockBufferGetDataLength(block)
        guard n > 0 && n % 4 == 0 else { return }
        var values = [Float](repeating:0,count:n/4)
        guard CMBlockBufferCopyDataBytes(block,atOffset:0,dataLength:n,destination:&values) == noErr else { return }
        lock.lock(); defer { lock.unlock() }
        if data.count < 144000 { data.append(contentsOf:values) }
    }
    func take() -> [Float] {
        lock.lock(); defer { lock.unlock() }
        let result = data
        data = []
        return result
    }
}

