import SwiftUI

func ratios(_ levels:[Float], fallback:[Float]) -> [Float] {
    guard let top=levels.max(),top>0 else {return fallback}
    return levels.map{$0/top}
}
struct VolumePanel:View {
    @ObservedObject var pair:Pair
    @State private var levels:[Float] = [0,0]
    @State private var balance:[Float] = [1,1]
    @State private var ready = false
    var speakers:[Speaker] {
        [pair.first,pair.second].compactMap { uid in pair.devices.first(where:{$0.uid==uid}) }
    }
    func key(_ s:Speaker) -> String { "PlaybackLevel." + s.uid }
    func sync() {
        ready = speakers.count==2 && pair.first != pair.second
        guard ready else {return}
        levels = speakers.map { s in
            let v = (UserDefaults.standard.object(forKey:key(s)) as? NSNumber)?.floatValue ?? 1
            return min(1,max(0,v))
        }
        balance=ratios(levels,fallback:[1,1])
        setMixLevels(levels[0],levels[1])
    }
    func change(_ value:Float,_ side:Int?) {
        guard ready, speakers.count==2, pair.tone, !pair.busy else {return}
        if let side {
            levels[side]=value
            balance=ratios(levels,fallback:balance)
        } else {
            levels=balance.map{$0*value}
        }
        setMixLevels(levels[0],levels[1])
        for i in 0...1 { UserDefaults.standard.set(levels[i],forKey:key(speakers[i])) }
    }
    var master:Float {max(levels[0],levels[1])}
    func row(_ title:String, _ side:Int?) -> some View {
        let binding = Binding<Float>(get:{side.map{levels[$0]} ?? master},set:{change($0,side)})
        return HStack {
            Text(title).lineLimit(1).frame(width:158,alignment:.leading)
            Slider(value:binding,in:0...1,step:0.01).accessibilityLabel(title)
            Text("\(Int((binding.wrappedValue*100).rounded()))%").monospacedDigit().frame(width:44)
        }
    }
    var body:some View {
        VStack(alignment:.leading,spacing:5) {
            Text("Hardware volume · B controls both").font(.headline)
            if ready {
                ForEach(speakers) { s in DeviceRow(speaker:s).disabled(pair.busy || pair.previewing) }
            }
            DisclosureGroup("Mixer volume · software · \(Int((master*100).rounded()))%") {
            HStack {
                Text("Software levels")
                Spacer()
                Button("−") { change(max(0,master-0.05),nil) }.keyboardShortcut(.downArrow,modifiers:.command)
                Button("+") { change(min(1,master+0.05),nil) }.keyboardShortcut(.upArrow,modifiers:.command)
            }
            row("Both speakers",nil)
            if speakers.count==2 {
                row(speakers[0].name,0)
                row(speakers[1].name,1)
            }
            Text(pair.tone ? "100% uses the current speaker volume. Use A to adjust the speaker balance." : "Start the pair to use the mixer.").font(.caption)
            }.disabled(!ready || pair.busy || !pair.tone)
        }
        .onAppear {sync()}
        .onChange(of:speakers.map{$0.uid}) { _,_ in sync() }
    }
}

struct DeviceRow: View {
    let speaker:Speaker
    @State private var level:Float = 0
    @State private var ready = false
    @State private var note = ""
    @State private var target:Float?
    @State private var sent=Date.distantPast
    func check() {
        guard Date().timeIntervalSince(sent)>0.85 else {return}
        do {
            let actual = try hardware(speaker)
            if let wanted=target {
                note = abs(actual-wanted)>0.018 ? "Speaker reported a different level. Use its buttons." : ""
                target=nil
            }
            level=actual
            ready=true
        } catch { note=error.localizedDescription; ready=false }
    }
    func set(_ v:Float) {
        do {
            level=try hardware(speaker,level:v)
            sent=Date()
            target=level
            note=""
        } catch { note=error.localizedDescription }
    }
    var body: some View {
        VStack(alignment:.leading) {
            HStack {
                Text(speaker.name).lineLimit(1).frame(width:158,alignment:.leading)
                Button("−"){set(level-1/127)}.disabled(!ready)
                Slider(value:Binding(get:{level},set:{set($0)}),in:0...1,step:1/127).disabled(!ready).accessibilityLabel("Hardware volume "+speaker.name)
                Button("+"){set(level+1/127)}.disabled(!ready)
                Text(ready ? "\(Int((100*level).rounded()))%" : "—").monospacedDigit().frame(width:44)
            }
            if !note.isEmpty {Text(note).font(.caption)}
        }.onAppear{check()}.onReceive(Timer.publish(every:1,on:.main,in:.common).autoconnect()){_ in check()}
    }
}
