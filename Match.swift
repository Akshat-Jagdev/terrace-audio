import AVFoundation
import Accelerate

let levelURL = URL(fileURLWithPath:"/System/Library/Sounds/Frog.aiff")
struct Reading {
    var level:Double
    var bands:[Double]
    var clear:[Bool]
    var contrastDB:[Double]
}
struct Profile {
    var uids:[String]
    var cuts:[Double]
    var residual:Double
    var summary:String
}
func energies(_ data:ArraySlice<Float>) -> [Double] {
    let width = 4096
    guard data.count >= width else { return [0,0,0] }
    guard let dft = vDSP_DFT_zop_CreateSetup(nil,vDSP_Length(width),.FORWARD) else { return [0,0,0] }; defer { vDSP_DFT_DestroySetup(dft) }
    let window = vDSP.window(ofType:Float.self,usingSequence:.hanningDenormalized,count:width,isHalfWindow:false)
    let zero = [Float](repeating:0,count:width)
    var power = [Double](repeating:0,count:3)
    var count = 0
    for i in stride(from:data.startIndex,through:data.endIndex-width,by:width/2) {
        let x = vDSP.multiply(Array(data[i..<i+width]),window)
        var real = zero, imag = zero; vDSP_DFT_Execute(dft,x,zero,&real,&imag)
        for (j,range) in [7...22,43...188,342...850].enumerated() {
            for k in range { power[j] += Double(real[k]*real[k]+imag[k]*imag[k]) }
        }
        count += 1
    }
    return power.map{$0/Double(count)}
}
// BS.1770 K-weighting at the capture rate of 48 kHz. Compare relative
// mean-square levels over the same transient, without claiming absolute SPL.
func weightedPower(_ samples:ArraySlice<Float>) -> Double {
    var s1=0.0,s2=0.0,h1=0.0,h2=0.0,total=0.0
    for sample in samples {
        let x = Double(sample)
        let y = 1.53512485958697*x + s1
        s1 = -2.69169618940638*x + 1.69065929318241*y + s2
        s2 = 1.19839281085285*x - 0.73248077421585*y
        let z = y + h1
        h1 = -2*y + 1.99004745483398*z + h2
        h2 = y - 0.99007225036621*z
        total += z*z
    }
    return total / Double(max(1,samples.count))
}
func overloaded(_ data:[Float]) -> Bool { vDSP.maximumMagnitude(data)>0.9 }
func analyze(_ data:[Float], _ ref:[Float]) throws -> Reading {
    let index = try peaks(data,ref).0
    let lo = max(0,index-1800), hi = min(data.count,index+23040)
    guard lo >= 4800, hi-lo >= 18000 else { throw Failure("Incomplete test sound. Retry with both speakers connected.") }
    let sound = data[lo..<hi]
    guard !sound.contains(where:{abs($0)>0.99}) else { throw Failure("Mic overloaded. Lower both speakers and retry.") }
    // The first 200 ms were captured before playback was scheduled.
    let quiet = data[0..<min(9600,lo)]
    let on = energies(sound), noise = energies(quiet)
    let power = zip(on,noise).map{max($0-$1,1e-12)}
    let contrastDB = zip(on,noise).map{10*log10(max(1e-15,$0)/max(1e-15,$1))}
    let clear = contrastDB.map{$0 > 10}
    guard clear[1] else { throw Failure("Midrange only \(Int(contrastDB[1].rounded())) dB above background. Need over 10 dB.") }
    let background = weightedPower(data[quiet.startIndex..<quiet.endIndex])
    let measured = weightedPower(data[lo..<hi])
    guard measured > max(1e-12,background*10) else {
        throw Failure("Test sound masked by background noise. Move away from wind and retry.")
    }
    let level = 10*log10(measured-background)
    return Reading(level:level,bands:power.map{10*log10($0)},clear:clear,contrastDB:contrastDB)
}
func match(_ before:[Reading], _ after:[Reading], _ ids:[String]) -> Profile {
    let delta = after[0].level-after[1].level
    var cuts = [Double](repeating:0,count:6)
    var used = 0
    for j in 0..<3 {
        func contrast(_ r:[Reading]) -> Double {
            (r[0].bands[j]-r[0].level)-(r[1].bands[j]-r[1].level)
        }
        let d = contrast(after)
        guard (before+after).allSatisfy({$0.clear[j]}), abs(contrast(before)-d)<3 else { continue }
        used += 1
        cuts[j+(d>0 ? 0:3)] = -min(4,abs(d)*0.7)
    }
    let balance = String(format:"Loudness gap %.1f dB. %d/3 bands measured.",abs(delta),used)
    return Profile(uids:ids,cuts:cuts,residual:max(-6,min(6,delta)),summary:balance)
}
