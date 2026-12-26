import CoreAudio
import Foundation

func muted(_ speaker:Speaker, set value:Bool? = nil) throws -> Bool {
    var a=address(kAudioDevicePropertyMute,output), flag:UInt32=0, n:UInt32=4
    if let value {
        flag=value ? 1:0
        guard AudioObjectSetPropertyData(speaker.id,&a,0,nil,n,&flag)==0 else {throw Failure("Speaker mute unavailable.")}
        return value
    }
    guard AudioObjectGetPropertyData(speaker.id,&a,0,nil,&n,&flag)==0 else {throw Failure("Speaker mute unavailable.")}
    return flag != 0
}

struct LevelLink {
    var previous:Float
    var ratio:Float
    var lastFollower:Float
    init(master:Float,follower:Float){
        previous=master
        ratio=master>0.001 ? follower/master : 1
        lastFollower=follower
    }
    mutating func change(_ master:Float) -> Float? {
        guard abs(master-previous)>0.0001 else {return nil}
        previous=master
        let desired=min(1,max(0,master*ratio))
        lastFollower=desired
        return desired
    }
    mutating func rebase(_ actual:Float){
        if previous>0.001 {ratio=actual/previous}
        lastFollower=actual
    }
}

// The system changes B through Control Center, media keys or AppleScript.
// A is written only in response to a B change. Local balance changes rebase
// the ratio. Rounding of Bluetooth steps never accumulates across key presses.
final class VolumeLink {
    let a:Speaker, b:Speaker
    var levels:LevelLink
    var lastMute:Bool
    var followerMutedByUs=false
    var changed=Date.distantPast
    var timer:DispatchSourceTimer?
    var onIssue:((String)->Void)?
    var onChange:(()->Void)?
    var issue=""
    init(_ a:Speaker,_ b:Speaker) throws {
        self.a=a; self.b=b
        levels=try LevelLink(master:hardware(b),follower:hardware(a))
        lastMute=false
    }
    func begin(){
        let t=DispatchSource.makeTimerSource(queue:.main)
        t.schedule(deadline:.now(),repeating:.milliseconds(50),leeway:.milliseconds(8))
        t.setEventHandler { [weak self] in self?.tick() }
        timer=t
        t.resume()
    }
    func end(){
        timer?.cancel()
        timer=nil
        if followerMutedByUs, (try? muted(a))==true, (try? muted(b))==false { _ = try? muted(a,set:false) }
    }
    func warn(_ text:String){
        if text != issue {issue=text; onIssue?(text)}
    }
    func tick(){
        do {
            guard try read(systemID,defaultKey,UInt32(0))==b.id else {return}
            let current=try hardware(b)
            let silent=try muted(b)
            if silent, !lastMute, try !muted(a) {
                _=try muted(a,set:true)
                followerMutedByUs=true
            }
            if let value=levels.change(current) {
                _=try hardware(a,level:value)
                changed=Date()
                onChange?()
                report(String(format:"Mac volume %.3f, linked A %.3f",current,value))
            } else if Date().timeIntervalSince(changed)>0.65 {
                let actual=try hardware(a)
                if abs(actual-levels.lastFollower)>0.012 {
                    levels.rebase(actual)
                    onChange?()
                }
            }
            if !silent && lastMute && followerMutedByUs {
                _=try muted(a,set:false)
                followerMutedByUs=false
            }
            if lastMute != silent { report("Mac mute \(silent)") }
            lastMute=silent
            warn("")
        } catch { warn(error.localizedDescription) }
    }
}
func checkLink() {
    var link=LevelLink(master:1,follower:60/127)
    precondition(link.change(1)==nil)
    precondition(abs(link.change(0.5)!-30/127)<0.0001)
    precondition(link.change(0)==0)
    precondition(abs(link.change(1)!-60/127)<0.0001)
    link.rebase(0.8)
    precondition(link.change(0.5)==0.4)
    print("System volume ratio, zero, restore and balance passed")
}
