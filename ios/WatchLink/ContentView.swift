import SwiftUI

struct ContentView: View {
    @EnvironmentObject var ble: BLEManager
    @State private var text = ""

    var body: some View {
        NavigationView {
            VStack(spacing: 16) {
                HStack {
                    Circle()
                        .fill(ble.watchConnected ? Color.green : Color.orange)
                        .frame(width: 12, height: 12)
                    Text(ble.status)
                    Spacer()
                    Text("Часы: \(ble.watchBattery)")
                        .foregroundColor(.secondary)
                }

                HStack {
                    TextField("Сообщение на часы", text: $text)
                        .textFieldStyle(.roundedBorder)
                    Button("Отправить") {
                        guard !text.isEmpty else { return }
                        ble.sendMessage(text)
                        text = ""
                    }
                    .disabled(!ble.watchConnected)
                }

                Text("Уведомления и звонки iPhone часы получают сами (ANCS). При первом подключении подтвердите сопряжение на iPhone и на часах.")
                    .font(.footnote)
                    .foregroundColor(.secondary)

                List(Array(ble.log.enumerated()), id: \.offset) { item in
                    Text(item.element).font(.system(.footnote, design: .monospaced))
                }
                .listStyle(.plain)
            }
            .padding()
            .navigationTitle("WatchLink")
        }
    }
}
