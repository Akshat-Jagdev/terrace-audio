import SwiftUI
import CoreAudio

struct Failure: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}
let systemID = AudioObjectID(kAudioObjectSystemObject)
let output = kAudioObjectPropertyScopeOutput
let defaultKey = kAudioHardwarePropertyDefaultOutputDevice
let terraceUID = "local.akshat.TerraceAudio.pair.v1"
func address(_ key: UInt32, _ scope: UInt32 = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
    .init(mSelector: key, mScope: scope, mElement: 0)
}
func read<T>(_ id: UInt32, _ key: UInt32, _ initial: T) throws -> T {
    var a = address(key), value = initial, size = UInt32(MemoryLayout<T>.size)
    let code = withUnsafeMutablePointer(to: &value) {
        AudioObjectGetPropertyData(id, &a, 0, nil, &size, $0)
    }
    guard code == 0 else { throw Failure("Cannot read audio settings (\(code)).") }
    return value
}
func setDefault(_ id: UInt32, _ selector:UInt32 = defaultKey) throws {
    var a = address(selector), value = id
    let code = AudioObjectSetPropertyData(systemID, &a, 0, nil, 4, &value)
    guard code == 0 else { throw Failure("Choose the output manually in Sound settings (\(code)).") }
}
func listIDs(_ id: UInt32, _ key: UInt32) throws -> [UInt32] {
    var a = address(key), n: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(id,&a,0,nil,&n) == 0 else { throw Failure("Cannot list audio devices.") }
    if n == 0 { return [] }
    var ids = [UInt32](repeating: 0, count: Int(n)/4)
    guard AudioObjectGetPropertyData(id,&a,0,nil,&n,&ids) == 0 else { throw Failure("Audio devices changed. Refresh and retry.") }
    return Array(ids.prefix(Int(n)/4))
}
func channels(_ id: UInt32) -> Int {
    var a = address(kAudioDevicePropertyStreamConfiguration,output), n: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(id,&a,0,nil,&n) == 0, n > 0 else { return 0 }
    let p = UnsafeMutableRawPointer.allocate(byteCount: Int(n), alignment: 16)
    defer { p.deallocate() }
    guard AudioObjectGetPropertyData(id,&a,0,nil,&n,p) == 0 else { return 0 }
    return UnsafeMutableAudioBufferListPointer(p.assumingMemoryBound(to: AudioBufferList.self)).reduce(0) { $0 + Int($1.mNumberChannels) }
}
struct Speaker: Identifiable {
    let id: UInt32
    let uid, name: String
    let count: Int
    let rate: Double
}
func outputs() throws -> [Speaker] {
    try listIDs(systemID,kAudioHardwarePropertyDevices).compactMap { id in
        let count = channels(id)
        guard count > 0, let uid = try? read(id,kAudioDevicePropertyDeviceUID,"" as CFString),
              let name = try? read(id,kAudioObjectPropertyName,"" as CFString),
              let rate = try? read(id,kAudioDevicePropertyNominalSampleRate,0.0) else { return nil }
        return Speaker(id:id,uid:uid as String,name:name as String,count:count,rate:rate)
    }
}
func member(_ s: Speaker, _ drift: Bool, _ ms: Int) -> [String:Any] {
    [kAudioSubDeviceUIDKey:s.uid, kAudioSubDeviceDriftCompensationKey: drift ? 1 : 0,
     kAudioSubDeviceExtraOutputLatencyKey: Int((Double(ms)*s.rate/1000).rounded())]
}
struct MeasuredProfile: Decodable {
    let a,b:String
    let cuts:[Double]
    let offsets:[Int]
    let gain:Double
}
final class Pair: ObservableObject {
    @Published var suggestion:Int?
    var suggestionIDs = [String]()

    @Published var devices = [Speaker]()
    @Published var first = ""; @Published var second = ""; @Published var message = ""
    @Published var tone = false; @Published var busy = false
    @Published var progress = 0
    @Published var previewing = false
    @Published var outdoor = true
    @Published var testLevel = 0.25
    @Published var quality = ""
    @Published var profile:Profile?
    var shots = 0
    var cancelled = false
    var launched = false
    @Published var offset = 0
    @Published var active: UInt32 = 0
    var previous: UInt32 = 0
    func refresh() {
        do {
            let all = try outputs()

            devices = all.filter { s in
                let t = try? read(s.id,kAudioDevicePropertyTransportType,UInt32(0))
                return t == kAudioDeviceTransportTypeBluetooth || t == kAudioDeviceTransportTypeBluetoothLE
            }
            if !devices.contains(where: {$0.uid == first}) { first = devices.first?.uid ?? "" }
            if second == first || !devices.contains(where: {$0.uid == second}) {
                second = devices.first(where: {$0.uid != first})?.uid ?? ""
            }
            message = 
                devices.count < 2 ? "Connect both Bluetooth speakers, then click Refresh." : "Set both volumes low before starting."
        } catch { message = error.localizedDescription }
    }
    @Published var bass=0.0
    @Published var mid=0.0
    @Published var high=0.0
    @Published var useProfile=true
    @Published var routeStatus=""
    @Published var linkError=""
    @Published var verified=false
    var link:VolumeLink?
    var worker:Task<Int32,Never>?
    var previousSystem:UInt32=0
    var changedSystem=false
    var stopping=false
    var lastSignals:[UInt64]=[0,0]
    var lastFrames:UInt64=0
    var lastReport=""
    var lastLive=Date.distantPast
    var linkedProfile:Profile? {
        useProfile && profile?.uids == [first,second] ? profile : nil
    }
    func applyEQ(_ override:Profile? = nil) {
        guard active != 0 else {return}
        let selected=override ?? linkedProfile
        let cuts=selected?.cuts ?? [Double](repeating:0,count:6)
        updateFilters(bass,mid,high,cuts,selected?.residual ?? 0)
    }
    func liveTrim(){
        guard tone && !busy && currentDelay() != offset else {return}
        verified=false
        keepStream(Int32(offset))
    }
    func start() throws {
        guard worker==nil, let a=devices.first(where:{$0.uid==first}),
              let b=devices.first(where:{$0.uid==second}),a.id != b.id, a.count==2,b.count==2 else {
            throw Failure("Select two stereo outputs and check that the Mac mic is selected.")
        }
        let volume=try VolumeLink(a,b)
        previous=try read(systemID,defaultKey,UInt32(0))
        previousSystem=try read(systemID,kAudioHardwarePropertyDefaultSystemOutputDevice,UInt32(0))
        stopping=false
        verified=false
        linkError=""
        lastSignals=[0,0]; lastFrames=0; lastLive = .distantPast
        lastReport=""
        active=b.id
        routeStatus="Starting mixer…"
        do {
            try setDefault(b.id)
            changedSystem=previousSystem==previous && previousSystem != b.id
            if changedSystem {try setDefault(b.id,kAudioHardwarePropertyDefaultSystemOutputDevice)}
            let task=try launchStream(b.id,a.id)
            worker=task
            volume.onIssue={ [weak self] error in self?.linkError=error }
            volume.onChange={ [weak self] in
                if let p=self, p.busy {p.cancelled=true; p.message="Volume changed. Calibration cancelled."}
            }
            link=volume
            Task { @MainActor in
                let result=await task.value
                let requested=self.stopping
                self.worker=nil
                self.cleanup()
                if !requested && !self.busy {
                    self.message = result == -5 ? "Mac output changed. Pair stopped." : "Mixer stopped (\(result)). Check System Audio Recording access and reconnect."
                }
            }
            Task { @MainActor in
                while self.active != 0 && !self.stopping && probeState.status() == -2 {
                    try? await Task.sleep(nanoseconds:50000000)
                }
                guard self.active != 0 && !self.stopping && self.worker != nil else {return}
                self.applyEQ()
                keepStream(Int32(self.offset))
                volume.begin()
                self.tone=true
                self.message="Use Mac volume keys or Control Center. Keep \(b.name) selected."
                report("Native volume link started. A \(a.name), B \(b.name), trim \(self.offset) ms")
            }
        } catch { cleanup(); throw error }
    }
    func updateMeters() {
        guard tone, !stopping, !busy else {return}
        let nowFrames=renderedFrames()
        let totals=[signalFrames(0),signalFrames(1)]
        let flowing=totals[0]>lastSignals[0] && totals[1]>lastSignals[1]
        if flowing {lastLive=Date()}
        let label:String
        if nowFrames==lastFrames {label="Waiting for output"}
        else if filterVersion()==0 { label="Preparing EQ" }
        else if Date().timeIntervalSince(lastLive)<1.0 {label="Audio on both outputs"}
        else {label="Waiting for audio"}
        lastFrames=nowFrames; lastSignals=totals
        routeStatus="\(label) · EQ \(filterVersion()>0 ? "on" : "pending") · \(currentDelay()) ms \(verified ? "verified" : "unverified")"
        if routeStatus != lastReport {
            report("\(routeStatus) · processed frames \(totals)")
            lastReport=routeStatus
        }
    }
    func restoreOutput() {
        if active==0 {return}
        if (try? read(systemID,defaultKey,UInt32(0)))==active && previous != 0 && previous != active {
            try? setDefault(previous)
        }
        if changedSystem && (try? read(systemID,kAudioHardwarePropertyDefaultSystemOutputDevice,UInt32(0)))==active {
            try? setDefault(previousSystem,kAudioHardwarePropertyDefaultSystemOutputDevice)
        }
        changedSystem=false
    }
    func cleanup() {
        link?.end(); link=nil
        restoreOutput()
        tone=false; stopping=false; active=0
        routeStatus=""; linkError=""; verified=false
    }
    func stop() throws {
        stopping=true
        link?.end()
        restoreOutput()
        probeState.stop()
        if worker==nil {cleanup()}
        message="Pair stopped."
    }
    func run(_ action: () throws -> Void) {
        do { try action() } catch { message = error.localizedDescription }
    }
}
struct Panel: View {
    @ObservedObject var pair: Pair
    @AppStorage("ChannelMode") var channelMode = 1
    var body: some View {
        VStack(alignment:.leading,spacing:10) {
            HStack {
                Label("Terrace Audio",systemImage:"hifispeaker.2.fill").font(.title.bold())
                Spacer()
                Button("Bluetooth") { NSWorkspace.shared.open(URL(string:"x-apple.systempreferences:com.apple.BluetoothSettings")!) }
                Button("Refresh") { pair.refresh() }.disabled(pair.active != 0 || pair.busy)
            }
            Group {
                Picker("A · linked speaker",selection:$pair.first) { choices }
                Picker("B · Mac volume",selection:$pair.second) { choices }
            }.disabled(pair.active != 0 || pair.busy || pair.previewing)
            HStack {
                Button(pair.active == 0 ? "Start pair" : "Stop pair") {
                    pair.run { if pair.active==0 {try pair.start()} else {try pair.stop()} }
                }.disabled(pair.busy || pair.previewing || (pair.active==0 && (pair.first.isEmpty || pair.second.isEmpty || pair.first==pair.second)))
                Text(pair.routeStatus).font(.callout).foregroundStyle(.secondary)
            }
            if !pair.linkError.isEmpty {Text(pair.linkError).foregroundStyle(.orange)}
            Text("Use the Mac volume keys or Sound slider for both speakers. Keep B selected as the Mac output.").font(.callout).fixedSize(horizontal:false,vertical:true)
            Divider()
            VolumePanel(pair:pair)
            TonePanel(pair:pair)
            Picker("Sound",selection:$channelMode) {
                Text("Stereo · A left, B right").tag(1)
                Text("Stereo · B left, A right").tag(2)
                Text("Full mix on both").tag(0)
            }.onChange(of:channelMode,initial:true) { _,mode in setChannels(Int32(mode)) }
            if let profile = pair.linkedProfile {
                Text(profile.summary + String(format:" EQ lowers %@ by %.1f dB.",profile.residual>0 ? "A" : "B",abs(profile.residual))).font(.caption)
            }
            Divider()
            Group {
                HStack {
                    Text("Timing trim").font(.headline)
                    Spacer()
                    Text("\(pair.offset) ms").monospacedDigit()
                    Stepper("Trim",value:$pair.offset,in:-500...500).labelsHidden()
                    Button("Reset") {pair.offset=0}
                }
                Slider(value:Binding(get:{Double(pair.offset)},set:{pair.offset=Int($0)}),in:-500...500,step:1)
                Text("Positive delays A. Negative delays B. Pause music before calibration.").font(.caption)
                HStack {
                    Toggle("Outdoor",isOn:$pair.outdoor)
                        .onChange(of:pair.outdoor) { _,enabled in
                            if enabled { pair.testLevel = min(pair.testLevel,0.25) }
                        }
                    Text("Stronger tests · Preview both at low level first.").font(.caption)
                }
                if pair.outdoor {
                    Text("Keep the Mac at your listening spot (15+ ft), sheltered from wind.").font(.caption)
                }
                HStack {
                    Text("Test level")
                    Slider(value:$pair.testLevel,in:0.05...1,step:0.05)
                    Text("\(Int((100*pair.testLevel).rounded()))%").monospacedDigit().frame(width:42)
                    Button("Preview A") { Task { await pair.preview(pair.first) } }.disabled(pair.first.isEmpty)
                    Button("Preview B") { Task { await pair.preview(pair.second) } }.disabled(pair.second.isEmpty)
                }
            }.disabled(pair.busy || pair.previewing)
            HStack {
                Button("Match loudness") { Task { await pair.calibrate(levelsOnly:true) } }
                    .disabled(!pair.tone || pair.busy || pair.previewing)
                Button("Verify timing only") { Task { await pair.calibrate(timingOnly:true) } }
                    .disabled(!pair.tone || pair.busy || pair.previewing)
                Button("Auto-calibrate") { Task { await pair.calibrate() } }
                    .disabled(!pair.tone || pair.busy || pair.previewing)
                if pair.busy {Button("Cancel"){pair.cancelled=true}}
                if !pair.busy, let t=pair.suggestion, pair.suggestionIDs==[pair.first,pair.second] {
                    Button("Try \(t) ms"){pair.offset=t; pair.verified=false; pair.message="Estimated timing applied. EQ retained."}
                }
            }
            if !pair.quality.isEmpty {Text(pair.quality).font(.caption)}
            if pair.busy {ProgressView(value:Double(pair.progress),total:12)}
            Text(pair.message).font(.callout).fixedSize(horizontal:false,vertical:true).frame(minHeight:30,alignment:.topLeading)
        }.padding(20).frame(width:555).onAppear {
            if !pair.launched {pair.launched=true; pair.refresh()}
        }
        .onChange(of:pair.offset){_,_ in pair.liveTrim()}
        .onReceive(Timer.publish(every:0.4,on:.main,in:.common).autoconnect()){_ in pair.updateMeters()}
        .onDisappear {pair.cancelled=true; pair.run(pair.stop)}
        .onReceive(NotificationCenter.default.publisher(for:NSApplication.willTerminateNotification)) { _ in pair.cancelled=true; pair.run(pair.stop) }
    }
    @ViewBuilder var choices: some View {
        Text("Select speaker").tag("")
        ForEach(pair.devices) { Text($0.name).tag($0.uid) }
    }
}
@main struct Terrace: App {
    @StateObject var pair: Pair
    init() {
        let controller = Pair()
        _pair = StateObject(wrappedValue:controller)
        if let index = CommandLine.arguments.firstIndex(of:"--restore-profile"), CommandLine.arguments.count>index+1 {
            let url = URL(fileURLWithPath:CommandLine.arguments[index+1])
            Task { @MainActor in
                try? await Task.sleep(nanoseconds:900000000)
                controller.refresh()
                guard let data = try? Data(contentsOf:url),
                      let settings = try? JSONDecoder().decode(MeasuredProfile.self,from:data),
                      let adjustment = stableTrim(settings.offsets),
                      let a = controller.devices.first(where:{$0.name==settings.a}),
                      let b = controller.devices.first(where:{$0.name==settings.b}),
                      settings.cuts.count==6,settings.cuts.allSatisfy({(-4...0).contains($0)}),
                      abs(settings.gain)<=18,!controller.busy,!controller.tone else { return }
                controller.first=a.uid
                controller.second=b.uid
                controller.offset=adjustment
                controller.profile=Profile(uids:[a.uid,b.uid],cuts:settings.cuts,residual:settings.gain,summary:"Previous volume and tone measurements.")
                controller.run {try controller.start()}
                if CommandLine.arguments.contains("--check-timing") {
                    for _ in 0..<900 {
                        guard controller.active != 0 else {return}
                        if controller.tone && filterVersion()>0 {break}
                        try? await Task.sleep(nanoseconds:100000000)
                    }
                    guard controller.tone, !controller.busy else {return}
                    // Allow system volume and mute verification to finish before recording.
                    for _ in 0..<2400 {
                        if controller.active == 0 || controller.busy {return}
                        if FileManager.default.fileExists(atPath:url.deletingLastPathComponent().appendingPathComponent("timing-start-12").path) {break}
                        try? await Task.sleep(nanoseconds:100000000)
                    }
                    guard FileManager.default.fileExists(atPath:url.deletingLastPathComponent().appendingPathComponent("timing-start-12").path) else {return}
                    await controller.calibrate(timingOnly:true)
                }
            }
        }
        if CommandLine.arguments.contains("--check") {
            checkLink()
            do { try testCalibration() } catch { fatalError(error.localizedDescription) }
            let linked = ratios([0.25,0.5],fallback:[1,1])
            precondition(linked == [0.5,1] && ratios([0,0],fallback:linked)==linked)
            let test = Speaker(id:1,uid:"demo",name:"test",count:2,rate:44100)
            precondition(member(test,true,20)[kAudioSubDeviceExtraOutputLatencyKey] as? Int == 882)
            let p = Pair()
            p.refresh()
            print("Timing conversion passed. Bluetooth outputs:",p.devices.count,p.message)
            exit(0)
        }
    }
    var body: some Scene {
        Window("Terrace Audio",id:"main") { Panel(pair:pair) }.windowResizability(.contentSize)
    }
}
