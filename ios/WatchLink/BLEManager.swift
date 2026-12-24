import Foundation
import CoreBluetooth
import UserNotifications
import UIKit

/// iPhone работает как BLE-периферия:
///  1. Рекламирует «solicitation» сервиса ANCS. Часы (BLE-центр) находят iPhone,
///     подключаются, спариваются и сами читают уведомления/звонки iOS через ANCS.
///  2. Поднимает собственный сервис (UART-подобный) для обмена текстом с часами.
///
/// Протокол (строки, разделённые "\n", UTF-8):
///   часы -> телефон:  PING | FIND | MSG:текст | BAT:процент
///   телефон -> часы:  PONG | MSG:текст | BAT:процент
final class BLEManager: NSObject, ObservableObject, CBPeripheralManagerDelegate, UNUserNotificationCenterDelegate {

    static let serviceUUID = CBUUID(string: "6E400001-B5A3-F393-E0A9-E50E24DCCA9E")
    static let watchToPhoneUUID = CBUUID(string: "6E400002-B5A3-F393-E0A9-E50E24DCCA9E") // запись часами
    static let phoneToWatchUUID = CBUUID(string: "6E400003-B5A3-F393-E0A9-E50E24DCCA9E") // notify
    static let ancsUUID = CBUUID(string: "7905F431-B5CE-4E99-A40F-4B1E122D00D0")

    @Published var status = "Запуск…"
    @Published var watchConnected = false
    @Published var watchBattery = "—"
    @Published var log: [String] = []

    private var manager: CBPeripheralManager!
    private var toWatch: CBMutableCharacteristic?
    private var fromWatch: CBMutableCharacteristic?
    private var pending: [Data] = []
    private var inbox = ""
    private var subscribedCentral: CBCentral?

    override init() {
        super.init()
        UIDevice.current.isBatteryMonitoringEnabled = true
        UNUserNotificationCenter.current().delegate = self
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
        manager = CBPeripheralManager(delegate: self, queue: nil)
        NotificationCenter.default.addObserver(
            forName: UIDevice.batteryLevelDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.sendBattery() }
    }

    // MARK: - Публичный API

    func send(_ text: String) {
        guard let toWatch = toWatch else { return }
        let data = Data((text + "\n").utf8)
        let chunk = max(20, subscribedCentral?.maximumUpdateValueLength ?? 20)
        var offset = 0
        while offset < data.count {
            let end = min(offset + chunk, data.count)
            pending.append(data.subdata(in: offset..<end))
            offset = end
        }
        flush(toWatch)
        addLog("→ \(text)")
    }

    func sendMessage(_ text: String) { send("MSG:" + text) }

    // MARK: - CBPeripheralManagerDelegate

    func peripheralManagerDidUpdateState(_ peripheral: CBPeripheralManager) {
        switch peripheral.state {
        case .poweredOn:
            setupService()
        case .poweredOff:
            status = "Bluetooth выключен"
        case .unauthorized:
            status = "Нет разрешения на Bluetooth (Настройки → WatchLink)"
        case .unsupported:
            status = "BLE не поддерживается"
        default:
            status = "Bluetooth недоступен"
        }
    }

    private func setupService() {
        let tx = CBMutableCharacteristic(type: Self.phoneToWatchUUID,
                                         properties: [.notify],
                                         value: nil,
                                         permissions: [.readable])
        let rx = CBMutableCharacteristic(type: Self.watchToPhoneUUID,
                                         properties: [.write, .writeWithoutResponse],
                                         value: nil,
                                         permissions: [.writeable])
        let service = CBMutableService(type: Self.serviceUUID, primary: true)
        service.characteristics = [tx, rx]
        toWatch = tx
        fromWatch = rx
        manager.removeAllServices()
        manager.add(service)
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didAdd service: CBService, error: Error?) {
        if let error = error {
            status = "Ошибка сервиса: \(error.localizedDescription)"
            return
        }
        manager.startAdvertising([
            CBAdvertisementDataLocalNameKey: "WatchLink",
            CBAdvertisementDataSolicitedServiceUUIDsKey: [Self.ancsUUID]
        ])
    }

    func peripheralManagerDidStartAdvertising(_ peripheral: CBPeripheralManager, error: Error?) {
        if let error = error {
            status = "Ошибка рекламы: \(error.localizedDescription)"
        } else if !watchConnected {
            status = "Жду часы…"
        }
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, central: CBCentral,
                           didSubscribeTo characteristic: CBCharacteristic) {
        subscribedCentral = central
        watchConnected = true
        status = "Часы подключены"
        addLog("Часы подключились")
        sendBattery()
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, central: CBCentral,
                           didUnsubscribeFrom characteristic: CBCharacteristic) {
        subscribedCentral = nil
        watchConnected = false
        status = "Жду часы…"
        addLog("Часы отключились")
        // После отключения iOS может перестать рассылать рекламу — запускаем заново,
        // чтобы часы снова смогли найти iPhone.
        restartAdvertising()
    }

    func restartAdvertising() {
        guard manager.state == .poweredOn, toWatch != nil else { return }
        manager.stopAdvertising()
        manager.startAdvertising([
            CBAdvertisementDataLocalNameKey: "WatchLink",
            CBAdvertisementDataSolicitedServiceUUIDsKey: [Self.ancsUUID]
        ])
    }

    func peripheralManagerIsReady(toUpdateSubscribers peripheral: CBPeripheralManager) {
        if let toWatch = toWatch { flush(toWatch) }
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didReceiveWrite requests: [CBATTRequest]) {
        for request in requests {
            if let value = request.value, let text = String(data: value, encoding: .utf8) {
                inbox += text
            }
        }
        if let first = requests.first {
            manager.respond(to: first, withResult: .success)
        }
        while let range = inbox.range(of: "\n") {
            let line = String(inbox[inbox.startIndex..<range.lowerBound])
            inbox.removeSubrange(inbox.startIndex...range.lowerBound)
            handle(line.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }

    // MARK: - Логика

    private func handle(_ line: String) {
        guard !line.isEmpty else { return }
        addLog("← \(line)")
        if line == "PING" {
            send("PONG")
        } else if line == "FIND" {
            notify(title: "Часы ищут телефон", body: "Нажмите, чтобы открыть WatchLink")
        } else if line.hasPrefix("MSG:") {
            notify(title: "Сообщение с часов", body: String(line.dropFirst(4)))
        } else if line.hasPrefix("BAT:") {
            watchBattery = String(line.dropFirst(4)) + "%"
        }
    }

    private func sendBattery() {
        guard watchConnected else { return }
        let level = UIDevice.current.batteryLevel
        guard level >= 0 else { return }
        send("BAT:\(Int(level * 100))")
    }

    private func flush(_ characteristic: CBMutableCharacteristic) {
        while let first = pending.first {
            if manager.updateValue(first, for: characteristic, onSubscribedCentrals: nil) {
                pending.removeFirst()
            } else {
                break // дождёмся peripheralManagerIsReady
            }
        }
    }

    private func notify(title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }

    private func addLog(_ text: String) {
        DispatchQueue.main.async {
            self.log.insert(text, at: 0)
            if self.log.count > 100 { self.log.removeLast() }
        }
    }

    // Показывать уведомления, даже когда приложение открыто
    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }
}
