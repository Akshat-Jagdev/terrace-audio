import AVFoundation
import Accelerate
import CoreAudio

let uncertain = Failure("Unclear timing. Pause other audio, balance speaker volumes and retry in a quiet spot.")
let clickURL = URL(fileURLWithPath:"/System/Library/Sounds/Pop.aiff")

func reference(_ url:URL = clickURL) throws -> [Float] {
    let file = try AVAudioFile(forReading: url)
    guard file.processingFormat.sampleRate == 48000,
          let buf = AVAudioPCMBuffer(pcmFormat:file.processingFormat,frameCapacity:AVAudioFrameCount(file.length)) else { throw uncertain }
    try file.read(into:buf)
    guard let x = buf.floatChannelData?[0] else { throw uncertain }
    let data = Array(UnsafeBufferPointer(start:x,count:Int(buf.frameLength)))
    let peak = data.indices.max { abs(data[$0]) < abs(data[$1]) } ?? 0
    let start = max(0,peak-960)
    return Array(data[start..<min(start+2400,data.count)])
}
func peaks(_ data:[Float], _ ref:[Float]) throws -> (Int,Int) {
    let n = data.count-ref.count+1
    guard n > 2400 else { throw uncertain }
    var c = [Float](repeating:0,count:n)
    vDSP_conv(data,1,ref,1,&c,1,vDSP_Length(n),vDSP_Length(ref.count))
    var peak:Float = 0, index:vDSP_Length = 0, rms:Float = 0
    vDSP_maxmgvi(c,1,&peak,&index,vDSP_Length(n))
    vDSP_rmsqv(c,1,&rms,vDSP_Length(n))
    guard peak > 0.00001, peak > rms*5 else { throw Failure("No clear test sound reached the mic. Check speaker volume and retry.") }
    for i in max(0,Int(index)-576)..<min(n,Int(index)+577) { c[i] = 0 }
    var other:Float = 0, j:vDSP_Length = 0
    vDSP_maxmgvi(c,1,&other,&j,vDSP_Length(n))
    if other < max(peak*0.19,rms*3) { return (Int(index),0) }
    return (Int(index),Int((Double(abs(Int(index)-Int(j)))/48).rounded()))
}
func gap(_ data:[Float], _ ref:[Float]) throws -> Int {
    try peaks(data,ref).1
}
// The first and second speaker occupy separate time windows. Correlate each
// independently so a strong reflection cannot stand in for the other speaker.
let separation = 1100
func signedGap(_ data:[Float], _ ref:[Float], _ direction:Int,outdoor:Bool=false) throws -> Int {
    let split = 48000
    // A sweep may start late in the first window, so let it finish.
    let firstEnd = min(data.count,split+(outdoor ? ref.count-1 : 0))
    guard data.count >= 96000 else { throw Failure("Mac mic stopped receiving samples.") }
    let noise = vDSP.rootMeanSquare(Array(data.prefix(4800)))
    func locate(_ slice:ArraySlice<Float>) throws -> Int {
        let part = Array(slice)
        if outdoor { return slice.startIndex + (try outdoorIndex(part,ref)) }
        let index = try peaks(part,ref).0
        let sound = Array(part[index..<index+ref.count])
        guard vDSP.rootMeanSquare(sound) > 3.1623*noise else {
            throw Failure("One timing sound was too quiet. Check both speakers.")
        }
        return slice.startIndex+index
    }
    let first = try locate(data[0..<firstEnd])
    let last = try locate(data[split...])
    return direction*(Int((Double(last-first)/48).rounded())-separation)
}
func agreed(_ a:Int,_ b:Int) throws -> Int {
    guard abs(a-b)<=8, max(abs(a),abs(b))<=500 else { throw uncertain }
    return Int((Double(a+b)/2).rounded())
}
func stableTrim(_ values:[Int]) -> Int? {
    guard values.count >= 3, values.allSatisfy({(-500...500).contains($0)}) else { return nil }
    let sorted = values.sorted(), n = values.count
    let median = (sorted[(n-1)/2]+sorted[n/2])/2
    guard values.filter({abs($0-median)<=12}).count*3 >= 2*n,
          values.suffix(2).allSatisfy({abs($0-median)<=18}) else { return nil }
    return -median
}
@MainActor extension Pair {
    func pause(_ ms:Int) async throws {
        try await Task.sleep(nanoseconds:UInt64(ms)*1000000)
        guard previewing || (busy && !cancelled) else { throw CancellationError() }
    }
    func preview(_ uid:String) async {
        guard !busy, !previewing, let s = devices.first(where:{$0.uid==uid}) else { return }
        previewing = true
        defer { previewing = false }
        let label = "\(s.name) · \(Int((testLevel*100).rounded()))%"
        message = "Previewing " + label
        do {
            _ = try await play(levelURL,uid,nil)
            message = "Preview played on " + label
        } catch { message = error.localizedDescription }
    }
    func play(_ url:URL, _ uid:String, _ mic:MacMic?, attenuation:Double = 0) async throws -> [Float] {
        guard let speaker = try outputs().first(where:{$0.uid == uid}) else { throw Failure("Speaker disconnected. Reconnect both speakers and retry.") }
        let engine = AVAudioEngine()
        guard let au = engine.outputNode.audioUnit else {throw Failure("Audio output unavailable.")}
        var id = speaker.id
        let key = kAudioOutputUnitProperty_CurrentDevice
        let code = AudioUnitSetProperty(au,key,kAudioUnitScope_Global,0,&id,4)
        guard code == noErr else { throw Failure("Cannot open \(speaker.name) (\(code)).") }
        let player = AVAudioPlayerNode()
        let file = try AVAudioFile(forReading:url)
        engine.attach(player)
        engine.connect(player,to:engine.mainMixerNode,format:file.processingFormat)
        let buffer = try testBuffer(file,testLevel,attenuation,outdoor:outdoor)
        engine.prepare()
        try engine.start()
        defer { player.stop(); engine.stop() }
        try await pause(950)
        var size:UInt32 = 4
        guard engine.isRunning, AudioUnitGetProperty(au,key,kAudioUnitScope_Global,0,&id,&size) == noErr,
              id == speaker.id, try outputs().contains(where:{$0.uid == uid && $0.id == id}) else {
            throw Failure("Output changed while connecting to \(speaker.name). Reconnect and retry.")
        }
        _ = mic?.take()
        try await pause(350)
        let background = mic?.take() ?? []
        if mic != nil {
            guard background.count >= 9600 else { throw Failure("Insufficient microphone data before test.") }
            guard shots < 16 else { throw uncertain }
            shots += 1
        }
        player.scheduleBuffer(buffer,at:nil,options:[],completionHandler:nil)
        player.play()
        for _ in 0..<(url == levelURL ? 15:18) { try await pause(100) }
        guard let mic else { return [] }
        let data = Array(background.suffix(9600)) + mic.take()
        report("Probe \(progress+1) samples \(data.count) peak \(data.map{abs($0)}.max() ?? 0) engine \(engine.isRunning)")
        guard engine.isRunning else { throw Failure("Bluetooth output interrupted. Reconnect and retry.") }
        guard data.count > 24000 else { throw Failure("No samples from Mac microphone. Check microphone permission.") }
        progress += 1
        return data
    }
    func levels(_ speakers:[Speaker], _ mic:MacMic, _ ref:[Float], _ adjustment:Double = 0) async throws -> [Reading] {
        var readings = [Reading](), retried = false
        let start = progress
        while readings.count < speakers.count {
            let index = readings.count, s = speakers[index]
            message = "Measuring \(s.name) · \(progress+1)/12"
            let cut = max(0,index==0 ? adjustment : -adjustment)
            let values = try await play(levelURL,s.uid,mic,attenuation:cut)
            // The first 200 ms precede the test, so a nearby voice there says nothing about its level.
            let played = Array(values.dropFirst(9600))
            if lowerTest(played) {
                // Both speakers must play at the same level, so repeat the pass.
                progress = start
                readings = []
                continue
            }
            guard !overloaded(played) else { throw Failure("Mic still overloaded at the lowest test level. Turn the speakers down and retry.") }
            do {
                var reading = try outdoor ? analyzeSweep(values) : analyze(values,ref)
                // Passes may use different test levels. Report the speaker's response, not the test's.
                let testDB = 20*log10(testLevel)
                reading.level -= testDB
                reading.bands = reading.bands.map{$0-testDB}
                report("Level \(progress): \(reading.level), bands \(reading.bands), above noise \(reading.contrastDB)")
                readings.append(reading)
                retried = false
            } catch {
                guard !retried else { throw error }
                retried = true
                progress -= 1
                message = "Retrying \(s.name)…"
            }
        }
        return readings
    }
    // Halve the visible Test level when the mic overloads. Never raises it.
    func lowerTest(_ samples:[Float]) -> Bool {
        guard overloaded(samples), testLevel > 0.05 else { return false }
        testLevel = max(0.05,testLevel/2)
        report("Mic overloaded, test level now \(testLevel)")
        return true
    }
    func synchronize(_ ref:[Float], _ mic:MacMic) async throws -> Int {
        var offsets = [Int](), verified = [Int]()
        var trim = offset, settled = false
        let limit = 10
        for i in 0..<limit {
            let direction = i%2==0 ? 1 : -1
            guard try read(systemID,defaultKey,UInt32(0)) == active else { throw uncertain }
            message = "Timing check \(i+1)/\(limit) · \(verified.count)/3 in sync"
            _ = mic.take()
            try await pause(180)
            let spacing = direction*separation + trim
            guard probeState.status() == 2, fireProbe(Int32(spacing)) == 1 else { throw Failure("Timing stream unavailable. Check system audio permission.") }
            shots += 2
            for _ in 0..<25 { try await pause(100) }
            progress = 4 + (i+1)*7/limit
            let samples = mic.take()
            if lowerTest(samples) {
                message = "Mic overloaded. Test level lowered."
                beginTest(Float(testLevel),outdoor ? 1 : 0)
                verified.removeAll()
                continue
            }
            guard let result = try? signedGap(samples,ref,direction,outdoor:outdoor), abs(result-trim)<=500 else {
                report("Rejected timing sample \(i+1)")
                verified.removeAll()
                continue
            }
            report("Timing \(i+1) order \(direction), trim \(trim), signed residual \(result) ms")
            if !settled { settled = true; continue } // allow Bluetooth buffers to settle
            offsets.append(result-trim)
            if abs(result)<=6 {
                verified.append(result)
                if verified.count == 3 {
                    report("Verified residuals \(verified) at trim \(trim)")
                    return trim
                }
            } else {
                verified.removeAll()
                let recent = Array(offsets.suffix(3))
                if recent.count>=2 {
                    let sorted = recent.sorted()
                    let center=sorted[sorted.count/2]
                    let cluster=sorted.filter{abs($0-center)<=18}
                    if cluster.count>=2, let first=cluster.first, let last=cluster.last {
                        let candidate = -(first+last)/2
                        if abs(candidate-trim)>=2 {trim=candidate}
                    }
                }
            }
        }

        suggestion = stableTrim(offsets)
        suggestionIDs = [first,second]
        if offsets.count < 3 { throw Failure("Too few clear timing sounds. Preview both and raise Test level gradually.") }
        throw Failure("Bluetooth timing varied. No new delay applied.")
    }
    func calibrate(timingOnly:Bool=false,levelsOnly:Bool=false) async {
        guard !busy && tone && !previewing else {return}
        busy = true
        progress = 0
        shots = 0
        suggestion=nil
        quality = ""
        var weakest = [Double](repeating:200,count:3)
        cancelled = false
        let mic = MacMic()
        defer { mic.close(); busy = false }
        let saved = offset
        let oldUse = useProfile
        let oldVerified = verified
        var startedTest=false, matchedLevels=false
        let previousProfile = profile
        var pending = profile?.uids == [first,second] ? profile : nil

        do {
            message = "Checking Mac microphone access…"
            report("Calibration started outdoor=\(outdoor) micMode=\(AVCaptureDevice.activeMicrophoneMode.rawValue) level=\(testLevel) levelsOnly=\(levelsOnly) timingOnly=\(timingOnly)")
            guard let a = devices.first(where:{$0.uid == first}),let b = devices.first(where:{$0.uid == second}),first != second else {
                throw Failure("Connect and select two speakers, then retry.")
            }
            guard await AVCaptureDevice.requestAccess(for:.audio) else {
                throw Failure("Allow Terrace Audio in Privacy & Security → Microphone, then retry.")
            }
            try await pause(50)
            message = "Opening Mac microphone…"
            try await mic.open()
            try await pause(400)
            guard mic.take().count > 1000 else { throw Failure("No mic signal. Check Mac microphone access.") }
            let ref = try outdoor ? sweep : reference()
            let probe = try outdoor ? ref : reference(levelURL)
            if !timingOnly {
            let speakers = [a,b]

            do {
                var before = try await levels(speakers,mic,probe)
                var adjustment = max(-18,min(18,before[0].level-before[1].level))
                var after = try await levels(speakers,mic,probe,outdoor ? 0 : adjustment)
                if outdoor {
                    let common = commonLevels(before+after)
                    before = Array(common[0..<2]); after = Array(common[2..<4])
                    adjustment = max(-18,min(18,before[0].level-before[1].level))
                    for i in 0...1 {
                        try confirmRepeat(before[i],after[i])
                    }
                }
                let error = after[0].level-after[1].level - (outdoor ? adjustment : 0)
                guard abs(error)<4 else { throw Failure("Level measurements inconsistent.") }
                for sample in before+after {
                    for i in 0..<3 { weakest[i] = min(weakest[i],sample.contrastDB[i]) }
                }
                let labels = zip(["Bass","Mids","Treble"],weakest).map { name,db in
                    db > 10 ? "\(name) +\(Int(db.rounded())) dB" : "\(name) too quiet"
                }
                quality = "Above background · " + labels.joined(separator:"   ")
                var matched = match(before,after,[first,second])
                matched.residual = max(-18,min(18,adjustment+error*0.5))
                report("Balance \(matched.summary) cuts \(matched.cuts) adjustment \(matched.residual)")
                if outdoor {
                    matched.summary = String(format:"Repeated gap %.1f dB before correction.",abs(matched.residual))
                }
                pending = matched
                matchedLevels = true
            } catch is CancellationError { throw CancellationError() }
            catch {
                guard !cancelled else { throw CancellationError() }
                quality = "Loudness skipped. " + error.localizedDescription
                report("Loudness skipped: " + error.localizedDescription)
            }
            }
            if levelsOnly {
                guard matchedLevels, tone, active != 0 else { message="Previous mix retained."; return }
                profile=pending
                useProfile=true
                applyEQ()
                progress=12
                message="Loudness matched. Timing unchanged."
                return
            }
            progress = 4
            guard tone,active != 0 else { throw Failure("Pair stopped.") }
            message="Starting timing checks on the live mixer…"
            if matchedLevels { useProfile=true }
            applyEQ(useProfile ? pending : nil)
            beginTest(Float(testLevel),outdoor ? 1 : 0)
            startedTest=true
            try await pause(700)
            // Only while the mixer is emitting tests, remove playback attenuation.
            if outdoor { updateFilters(0,0,0,[Double](repeating:0,count:6),0) }
            let adjustment = try await synchronize(ref,mic)

            if outdoor { applyEQ(useProfile ? pending : nil) }
            keepStream(Int32(adjustment))
            try await pause(350)
            guard [0,1].contains(probeState.status()) else { throw uncertain }
            profile = pending
            offset = adjustment
            verified=true
            progress = 12
            message = "Three checks within 6 ms. Trim \(adjustment) ms. Keep EQ on."
            report("Complete: \(message)")
        } catch {
            let reason = error is CancellationError ? "Calibration cancelled." : error.localizedDescription
            report("Calibration stopped: \(reason)")
            let retainBalance = matchedLevels && tone && !cancelled && !(error is CancellationError)
            profile=retainBalance ? pending : previousProfile
            useProfile=retainBalance ? true : oldUse
            if !retainBalance && !quality.hasPrefix("Loudness skipped") { quality="" }
            offset=saved
            verified=startedTest ? false : oldVerified
            if tone && startedTest {
                applyEQ()
                keepStream(Int32(saved))
            }
            message=reason + (retainBalance ? " Loudness matched. Previous timing retained." : (tone ? " Previous mix retained." : " Pair stopped."))
        }
    }
}
func testBuffer(_ file:AVAudioFile,_ level:Double,_ attenuation:Double,outdoor:Bool=false) throws -> AVAudioPCMBuffer {
    guard let buf = AVAudioPCMBuffer(pcmFormat:file.processingFormat,frameCapacity:AVAudioFrameCount(file.length)) else {throw uncertain}
    try file.read(into:buf)
    guard let channels = buf.floatChannelData else {throw uncertain}
    let gain = Float(min(1,max(0,level))*pow(10,-max(0,attenuation)/20))
    for c in 0..<Int(buf.format.channelCount) {
        for i in 0..<Int(buf.frameLength) {
            let sample = channels[c][i]
            channels[c][i] = gain * (outdoor ? (i<sweep.count ? sweep[i] : 0) : sample)
        }
    }
    return buf
}
func testCalibration() throws {
    func power(_ level:Double) throws -> Float {
        let b = try testBuffer(AVAudioFile(forReading:levelURL),level,0)
        return vDSP.rootMeanSquare(Array(UnsafeBufferPointer(start:b.floatChannelData![0],count:Int(b.frameLength))))
    }
    let ratio = try power(1)/power(0.25)
    precondition(abs(ratio-4)<0.001)
    print("Preview and calibration sample amplitude ratio at 100% vs 25%:",ratio)
    precondition(stableTrim([38,38,50,52,45,42]) == -43)
    precondition(stableTrim([61,69,83,77,67,63,68]) == -68)
    precondition(stableTrim([50,-50,200,0,90]) == nil)
    let r = try reference()
    var x = [Float](repeating:0,count:96000)
    x.replaceSubrange(4800..<4800+r.count,with:r)
    let single = try gap(x,r)
    precondition(single == 0)
    x.replaceSubrange(8640..<8640+r.count,with:r)
    let double = try gap(x,r)
    precondition(double == 80)
    for direction in [-1,1] {
        for d in [-240,-66,0,66,240] {
            var signal = [Float](repeating:0,count:120000)
            let i = 18000, j = i + 48*(separation+direction*d)
            signal.replaceSubrange(i..<i+r.count,with:r)
            signal.replaceSubrange(i+3168..<i+3168+r.count,with:r.map{$0*0.75})
            signal.replaceSubrange(j..<j+r.count,with:r.map{$0*0.2})
            let measured = try signedGap(signal,r,direction)
            precondition(measured == d)
        }
    }
    precondition((try? agreed(13,78)) == nil)
    precondition((try? signedGap(x,r,1)) == nil)
    let fixture = try AVAudioFile(forReading:levelURL)
    let buf = AVAudioPCMBuffer(pcmFormat:fixture.processingFormat,frameCapacity:AVAudioFrameCount(fixture.length))!
    try fixture.read(into:buf)
    let raw = Array(UnsafeBufferPointer(start:buf.floatChannelData![0],count:Int(buf.frameLength)))
    let probe = try reference(levelURL)
    let silence = [Float](repeating:0,count:20000)
    try checkOutdoor()
    let a = try analyze(silence+raw+silence,probe)
    let b = try analyze(silence+raw.map{$0*0.5}+silence,probe)
    precondition(abs(a.level-b.level-6.02)<0.1)
    precondition(a.clear.allSatisfy{$0} && a.contrastDB.allSatisfy{$0>10})
    precondition((try? analyze(silence+silence,probe)) == nil)
    print("Calibration checks passed including relative level and tone analysis")
}
