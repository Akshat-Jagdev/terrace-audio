import SwiftUI
struct TonePanel: View {
    @ObservedObject var pair:Pair
    func band(_ label:String,_ value:Binding<Double>) -> some View {
        HStack {
            Text(label).frame(width:60,alignment:.leading)
            Slider(value:value,in:-9...9,step:1)
            Text("\(Int(value.wrappedValue)) dB").monospacedDigit().frame(width:54)
        }.onChange(of:value.wrappedValue) { _,_ in pair.applyEQ() }
    }
    var body: some View {
        DisclosureGroup("Live EQ · both speakers") {
            band("Bass",$pair.bass)
            band("Mids",$pair.mid)
            band("Treble",$pair.high)
            if pair.profile?.uids == [pair.first,pair.second] {
                Toggle("Use measured tone and loudness balance",isOn:$pair.useProfile)
                    .onChange(of:pair.useProfile) { _,_ in pair.applyEQ() }
            }
        }.disabled(pair.busy)
    }
}
