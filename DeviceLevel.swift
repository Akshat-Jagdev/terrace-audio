import CoreAudio
import AudioToolbox

func hardware(_ s:Speaker, level:Float? = nil) throws -> Float {
    let uid = try read(s.id,kAudioDevicePropertyDeviceUID,"" as CFString)
    guard uid as String == s.uid else { throw Failure("Speaker changed. Refresh first.") }
    var a=address(kAudioHardwareServiceDeviceProperty_VirtualMainVolume,output)
    var size:UInt32=4, v:Float=0
    if let level {
        guard level.isFinite else { throw Failure("Invalid volume.") }
        v=max(0,min(1,level))
        guard AudioObjectSetPropertyData(s.id,&a,0,nil,4,&v)==0 else { throw Failure("Use the volume buttons on \(s.name).") }
        return v
    }
    guard AudioObjectGetPropertyData(s.id,&a,0,nil,&size,&v)==0, (0...1).contains(v) else {
        throw Failure("Hardware volume unavailable for \(s.name).")
    }
    return v
}
