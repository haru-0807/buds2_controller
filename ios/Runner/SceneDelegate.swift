import Flutter
import UIKit
import CoreBluetooth
import ExternalAccessory

class SceneDelegate: FlutterSceneDelegate {
  private var budsManager: BudsBluetoothManager?

  override func scene(
    _ scene: UIScene,
    willConnectTo session: UISceneSession,
    options connectionOptions: UIScene.ConnectionOptions
  ) {
    super.scene(scene, willConnectTo: session, options: connectionOptions)

    guard let windowScene = scene as? UIWindowScene,
          let controller = windowScene.windows.first?.rootViewController as? FlutterViewController else {
      return
    }

    let channel = FlutterMethodChannel(
      name: "com.haruto.buds2/control",
      binaryMessenger: controller.binaryMessenger
    )

    budsManager = BudsBluetoothManager()

    channel.setMethodCallHandler { [weak self] (call: FlutterMethodCall, result: @escaping FlutterResult) in
      guard let self = self, let manager = self.budsManager else { return }

      switch call.method {
      case "scanAndConnect":
        manager.diagnoseAndConnect { status in
          result(status)
        }
      case "setEQ":
        if let args = call.arguments as? [String: Any],
           let presetIndex = args["preset"] as? Int {
          let hexDump = manager.sendEQPacket(preset: UInt8(presetIndex))
          result("EQ送信 (Preset: \(presetIndex)) -> \(hexDump)")
        } else {
          result(FlutterError(code: "INVALID_ARGS", message: "presetが必要です", details: nil))
        }
      case "setNoiseControl":
        if let args = call.arguments as? [String: Any],
           let mode = args["mode"] as? Int {
          let hexDump = manager.sendNoiseControlPacket(mode: UInt8(mode))
          result("ANC送信 (Mode: \(mode)) -> \(hexDump)")
        } else {
          result(FlutterError(code: "INVALID_ARGS", message: "modeが必要です", details: nil))
        }
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }
}

class BudsBluetoothManager: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate {
  private var centralManager: CBCentralManager!
  private var connectedPeripheral: CBPeripheral?
  private var writeCharacteristic: CBCharacteristic?
  private var discoveredNames: [String] = []

  // Samsung Galaxy Buds / Generic Access 関連のサービスUUID候補
  private let targetServiceUUIDs: [CBUUID] = [
    CBUUID(string: "1800"), // Generic Access
    CBUUID(string: "180A"), // Device Information
    CBUUID(string: "180F"), // Battery Service
    CBUUID(string: "FE60"), // Samsung
    CBUUID(string: "FE61"), // Samsung
    CBUUID(string: "00001101-0000-1000-8000-00805F9B34FB") // SPP
  ]

  override init() {
    super.init()
    centralManager = CBCentralManager(delegate: self, queue: nil)
  }

  func diagnoseAndConnect(completion: @escaping (String) -> Void) {
    guard centralManager.state == .poweredOn else {
      completion("Bluetooth未起動 (state: \(centralManager.state.rawValue))")
      return
    }

    var logs: [String] = []

    // 1. ExternalAccessory (Classic SPP) の接続済み機器を確認
    let eaAccessories = EAAccessoryManager.shared().connectedAccessories
    logs.append("[EAアクセサリ数]: \(eaAccessories.count)")
    for acc in eaAccessories {
      logs.append(" - EA: \(acc.name) / Protocols: \(acc.protocolStrings)")
    }

    // 2. CoreBluetooth でシステム接続済みのデバイスを取得
    let connected = centralManager.retrieveConnectedPeripherals(withServices: targetServiceUUIDs)
    logs.append("[BLE接続済取得数]: \(connected.count)")
    for p in connected {
      let name = p.name ?? "名称なし"
      logs.append(" - BLE接続済: \(name) (\(p.identifier.uuidString.prefix(8)))")
      if name.localizedCaseInsensitiveContains("Buds") {
        connectedPeripheral = p
        p.delegate = self
        centralManager.connect(p, options: nil)
        logs.append("   -> Buds2を検出！サービス探索開始")
      }
    }

    // 3. 周囲のBLEアドバタイズも同時に3秒間スキャン
    discoveredNames.removeAll()
    centralManager.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])

    DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
      guard let self = self else { return }
      self.centralManager.stopScan()
      logs.append("[周辺BLE検出数]: \(self.discoveredNames.count)")
      if !self.discoveredNames.isEmpty {
        logs.append(" - 周辺: \(self.discoveredNames.joined(separator: ", "))")
      }
      completion(logs.joined(separator: "\n"))
    }
  }

  func centralManagerDidUpdateState(_ central: CBCentralManager) {}

  func centralManager(
    _ central: CBCentralManager,
    didDiscover peripheral: CBPeripheral,
    advertisementData: [String : Any],
    rssi RSSI: NSNumber
  ) {
    let name = peripheral.name ?? (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? "Unknown"
    if name != "Unknown" && !discoveredNames.contains(name) {
      discoveredNames.append(name)
    }
    if name.localizedCaseInsensitiveContains("Buds") && connectedPeripheral == nil {
      centralManager.stopScan()
      connectedPeripheral = peripheral
      peripheral.delegate = self
      centralManager.connect(peripheral, options: nil)
    }
  }

  func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
    peripheral.discoverServices(nil)
  }

  func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
    guard let services = peripheral.services else { return }
    for service in services {
      peripheral.discoverCharacteristics(nil, for: service)
    }
  }

  func peripheral(
    _ peripheral: CBPeripheral,
    didDiscoverCharacteristicsFor service: CBService,
    error: Error?
  ) {
    guard let characteristics = service.characteristics else { return }
    for char in characteristics {
      if char.properties.contains(.write) || char.properties.contains(.writeWithoutResponse) {
        writeCharacteristic = char
      }
    }
  }

  private func buildBudsPacket(msgId: UInt8, payload: [UInt8]) -> Data {
    var body: [UInt8] = [msgId] + payload
    let crc = crc16CCITT(data: body)
    body.append(UInt8(crc & 0xFF))
    body.append(UInt8((crc >> 8) & 0xFF))

    let length = UInt16(body.count)
    var packet: [UInt8] = [
      0xFD,
      UInt8(length & 0xFF),
      UInt8((length >> 8) & 0xFF)
    ]
    packet.append(contentsOf: body)
    packet.append(0xDD)
    return Data(packet)
  }

  func sendEQPacket(preset: UInt8) -> String {
    let packet = buildBudsPacket(msgId: 0x86, payload: [preset])
    let status = writeToBuds(data: packet)
    let hex = packet.map { String(format: "%02X", $0) }.joined(separator: " ")
    return "\(status) | \(hex)"
  }

  func sendNoiseControlPacket(mode: UInt8) -> String {
    let packet = buildBudsPacket(msgId: 0x78, payload: [mode])
    let status = writeToBuds(data: packet)
    let hex = packet.map { String(format: "%02X", $0) }.joined(separator: " ")
    return "\(status) | \(hex)"
  }

  private func writeToBuds(data: Data) -> String {
    guard let peripheral = connectedPeripheral, let char = writeCharacteristic else {
      return "未接続(Characteristicなし)"
    }
    let type: CBCharacteristicWriteType = char.properties.contains(.write) ? .withResponse : .withoutResponse
    peripheral.writeValue(data, for: char, type: type)
    return "書込実行(\(char.uuid.uuidString))"
  }

  private func crc16CCITT(data: [UInt8]) -> UInt16 {
    var crc: UInt16 = 0
    for byte in data {
      crc ^= UInt16(byte) << 8
      for _ in 0..<8 {
        if (crc & 0x8000) != 0 {
          crc = (crc << 1) ^ 0x1021
        } else {
          crc <<= 1
        }
      }
    }
    return crc
  }
}