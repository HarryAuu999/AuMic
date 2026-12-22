import SwiftUI

struct WatchMenuPanel<Switch: View, Picker: View, Notice: View>: View {
    let status: String
    let input: String
    let enabled: Bool
    let showApp: () -> Void
    @ViewBuilder let mode: () -> Switch
    @ViewBuilder let picker: () -> Picker
    @ViewBuilder let notice: () -> Notice
    private let quiet = Color(red: 86/255, green: 97/255, blue: 116/255)
    private var line: some View {
        Rectangle().fill(Color(red: 228/255, green: 232/255, blue: 239/255)).frame(height: 1)
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Text("AuMic").bold()
                Spacer()
                Circle().fill(enabled ? Color(red: 35/255, green: 132/255, blue: 87/255) : .gray).frame(width: 6, height: 6)
                Text(status).font(.system(size: 11)).foregroundStyle(quiet)
            }.padding(.horizontal, 7).padding(.top, 4).padding(.bottom, 7)
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("手表收音模式")
                    Text("当前输入 · " + input).font(.system(size: 12)).foregroundStyle(quiet)
                        .lineLimit(1).truncationMode(.middle).help(input)
                }
                Spacer()
                mode().controlSize(.small)
            }.padding(.horizontal, 7).padding(.vertical, 9)
            line
            HStack {
                Text("听写应用").fixedSize()
                Spacer()
                picker()
            }.padding(.horizontal, 7).padding(.vertical, 9)
            VStack(alignment: .leading, spacing: 5) { notice() }.padding(.horizontal, 7)
            line.padding(.top, 3)
            Button(action: showApp) {
                HStack {
                    Text("打开 AuMic")
                    Spacer()
                    Image(systemName: "arrow.up.right").foregroundStyle(quiet)
                }.padding(7).contentShape(Rectangle())
            }.buttonStyle(.plain).padding(.top, 5)
        }
        .font(.system(size: 13))
        .foregroundStyle(Color(red: 32/255, green: 38/255, blue: 51/255))
        .padding(.horizontal, 10).padding(.vertical, 9)
        .frame(width: 292)
        .background(Color.white.ignoresSafeArea())
        .environment(\.colorScheme, .light)
    }
}
