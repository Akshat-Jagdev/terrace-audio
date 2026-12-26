import AVFoundation
import Accelerate

// A half-second logarithmic sweep, 80 Hz to 10 kHz. Its steady envelope carries far more
// energy than a system sound at the same peak, so it beats voices without overloading the mic.
let sweepBands = [0..<5664,5664..<17137,17137..<24000] // up to 250 Hz, 2.5 kHz, 10 kHz
let sweep:[Float] = {
    let n=24000, seconds=0.5, low=80.0, rate=seconds/log(10000/low)
    return (0..<n).map { i in
        let fade=min(1,Double(min(i,n-1-i))/240)
        return Float(0.85*fade*sin(2*Double.pi*low*rate*(exp(Double(i)/48000/rate)-1)))
    }
}()
let echoWindow = 3120 // 65 ms of direct sound and early reflections
func correlate(_ x:[Float],_ ref:[Float]) -> [Float] {
    var c=[Float](repeating:0,count:max(0,x.count-ref.count+1))
    if !c.isEmpty { vDSP_conv(x,1,ref,1,&c,1,vDSP_Length(c.count),vDSP_Length(ref.count)) }
    return c
}
// Response of one speaker per band, with uncorrelated noise removed by the matched filter.
func analyzeSweep(_ data:[Float]) throws -> Reading {
    let index=try outdoorIndex(data,sweep)
    var bands=[Double](), contrast=[Double]()
    for band in sweepBands {
        let part=Array(sweep[band]), before=240
        let from=index+band.lowerBound-before, to=from+echoWindow+part.count
        guard index-part.count>=echoWindow, to<=data.count else {
            throw Failure("Incomplete test sound. Retry with both speakers connected.")
        }
        let heard=Double(vDSP.meanSquare(correlate(Array(data[from..<to]),part)))
        let noise=Double(vDSP.meanSquare(correlate(Array(data[0..<index]),part)))
        let pad=[Float](repeating:0,count:before)
        let own=Double(vDSP.meanSquare(correlate(pad+part+[Float](repeating:0,count:echoWindow-before),part)))
        bands.append(10*log10(max(heard-noise,1e-15)/own))
        contrast.append(10*log10(max(heard,1e-15)/max(noise,1e-15)))
    }
    guard contrast[1]>10 else {
        throw Failure("Test masked by background sound. Preview both and raise Test level gradually.")
    }
    return Reading(level:bands[1],bands:bands,clear:contrast.map{$0>10},contrastDB:contrast)
}
// Compare loudness only over bands heard in every reading. Weights approximate
// K-weighted music with equal energy per octave.
func commonLevels(_ readings:[Reading]) -> [Reading] {
    let weights=[1.3,3.3,4.4]
    let used=(0..<3).filter { j in readings.allSatisfy{$0.clear[j]} }
    return readings.map { r in
        var r=r
        r.level=10*log10(used.reduce(0){$0+weights[$1]*pow(10,r.bands[$1]/10)}/used.reduce(0){$0+weights[$1]})
        return r
    }
}

// Emphasize changes in the waveform so sustained fan noise and low voices
// contribute less to the match. Require a distinct, normalized peak.
func outdoorIndex(_ samples:[Float],_ ref:[Float]) throws -> Int {
    func difference(_ a:[Float]) -> [Float] {
        var b = a
        for i in 1..<a.count { b[i] = a[i]-a[i-1] }
        b[0]=0
        return b
    }
    let x=difference(samples), y=difference(ref)
    let n=x.count-y.count+1
    guard n>2400 else {throw uncertain}
    var scores=[Float](repeating:0,count:n)
    vDSP_conv(x,1,y,1,&scores,1,vDSP_Length(n),vDSP_Length(y.count))
    var peak:Float=0, pos:vDSP_Length=0
    vDSP_maxmgvi(scores,1,&peak,&pos,vDSP_Length(n))
    let i=Int(pos)
    let scale=sqrt(vDSP.sumOfSquares(y)*vDSP.sumOfSquares(Array(x[i..<i+y.count])))
    // The direct sound can be weaker than a reflection just after it. Use the first strong arrival.
    let arrival=(max(0,i-1440)...i).first{scores[$0]>0.5*peak} ?? i
    for k in max(0,i-2400)..<min(n,i+2401) {scores[k]=0}
    guard peak>0.000001, peak>0.05*scale,
          peak>6*vDSP.rootMeanSquare(scores), peak>1.35*vDSP.maximumMagnitude(scores) else {
        throw Failure("Test masked by background sound. Preview both and raise Test level gradually.")
    }
    return arrival
}

func confirmRepeat(_ first:Reading,_ second:Reading) throws {
    guard abs(first.level-second.level)<2.5 else {
        throw Failure("Speaker level changed between passes. Retry during a gap in conversation.")
    }
}

func checkOutdoor() throws {
    var seed:UInt32=12
    func random() -> Double { seed=1664525 &* seed &+ 1013904223; return Double(seed)/Double(UInt32.max)-0.5 }
    // Fan hum, broadband exhaust and a voice-like modulated harmonic series. Synthetic, not a recording.
    func noise(_ level:Double) -> [Float] {
        let phase=random()*6
        return (0..<120000).map { i in
            let t=Double(i)/48000, w=2*Double.pi*t
            let syllable=max(0,sin(w*3.5+phase))
            let voice=(1...18).reduce(0.0){$0+sin(w*140*Double($1)+3*sin(w*4)+phase)/Double($1)}
            return Float(level*(0.6*sin(w*90)+0.3*sin(w*180)+0.8*random()+0.6*syllable*voice))
        }
    }
    func add(_ x:inout [Float],_ at:Int,_ gain:Float) {
        // Second path is stronger than the direct one, third is late.
        for (delay,g) in [(0,Float(1)),(620,1.2),(2900,0.5)] {
            for i in sweep.indices where at+delay+i<x.count { x[at+delay+i]+=gain*g*sweep[i] }
        }
    }
    for _ in 0..<5 { precondition((try? signedGap(noise(0.1),sweep,1,outdoor:true)) == nil) }
    for direction in [-1,1] {
        for clipped in [false,true] {
            for trim in [-60,0,37] {
                var x=noise(0.05)
                let gain:Float=clipped ? 2.5:0.06
                add(&x,14000,gain)
                add(&x,14000+48*(separation+direction*trim),gain*0.6)
                if clipped { x=x.map{max(-1,min(1,$0))} }
                let gap=try signedGap(x,sweep,direction,outdoor:true)
                precondition(abs(gap-trim)<=1)
            }
        }
    }
    func reading(_ gain:Float) throws -> Reading {
        var x=noise(0.05); add(&x,20000,gain); return try analyzeSweep(x)
    }
    let r=commonLevels([try reading(0.2),try reading(0.1),try reading(0.2),try reading(0.1)])
    try confirmRepeat(r[0],r[2]); try confirmRepeat(r[1],r[3])
    precondition((try? confirmRepeat(r[0],r[1])) == nil)
    let gap=(r[0].level-r[1].level+r[2].level-r[3].level)/2
    precondition(abs(gap-6.02)<1)
    precondition(overloaded([0,-0.95]) && !overloaded([0.5,-0.5]))
    print("Outdoor sweep: noise rejected, timing within 1 ms in noise, echoes and clipping, 6.02 dB gap read as",gap)
}
