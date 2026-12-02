import Flutter
import UIKit
import CoreBluetooth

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
        manager.connectAndInspect { logOutput in
          result(logOutput)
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
  private var writeCharacteristics: [CBCharacteristic] = []
  private var inspectionLogs: [String] = []
  private var isConnecting = false

  override init() {
    super.init()
    centralManager = CBCentralManager(delegate: self, queue: nil)
  }

  func connectAndInspect(completion: @escaping (String) -> Void) {
    guard centralManager.state == .poweredOn else {
      completion("Bluetooth未起動 (state: \(centralManager.state.rawValue))")
      return
    }

    inspectionLogs.removeAll()
    writeCharacteristics.removeAll()
    isConnecting = false

    // すでに接続中ならそのままサービス探索をやり直す
    if let existing = connectedPeripheral, existing.state == .connected {
      inspectionLogs.append("既存接続済み: \(existing.name ?? "Buds2") -> サービス再探索")
      existing.discoverServices(nil)
      DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
        completion(self.inspectionLogs.joined(separator: "\n"))
      }
      return
    }

    inspectionLogs.append("Buds2 をスキャン中...")
    centralManager.scanForPeripherals(
      withServices: nil,
      options: [CBCentralManagerScanOptionAllowDuplicatesKey: false]
    )

    // 4秒待って接続とGATTダンプの結果を返す
    DispatchQueue.main.asyncAfter(deadline: .now() + 4.0) { [weak self] in
      guard let self = self else { return }
      self.centralManager.stopScan()
      if self.connectedPeripheral == nil {
        self.inspectionLogs.append("タイムアウト: Buds2のBLEアドバタイズを捕捉できず")
      }
      completion(self.inspectionLogs.joined(separator: "\n"))
    }
  }

  func centralManagerDidUpdateState(_ central: CBCentralManager) {}

  func centralManager(
    _ central: CBCentralManager,
    didDiscover peripheral: CBPeripheral,
    advertisementData: [String : Any],
    rssi RSSI: NSNumber
  ) {
    let advName = advertisementData[CBAdvertisementDataLocalNameKey] as? String
    let name = peripheral.name ?? advName ?? ""

    if name.localizedCaseInsensitiveContains("Buds2") && !isConnecting {
      isConnecting = true
      centralManager.stopScan()
      inspectionLogs.append("検出: \(name) (RSSI: \(RSSI)) -> 接続試行中...")
      connectedPeripheral = peripheral
      peripheral.delegate = self
      centralManager.connect(peripheral, options: nil)
    }
  }

  func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
    inspectionLogs.append("BLE接続成功！サービス探索開始...")
    peripheral.discoverServices(nil)
  }

  func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
    inspectionLogs.append("BLE接続失敗: \(error?.localizedDescription ?? "不明なエラー")")
    isConnecting = false
  }

  func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
    if let error = error {
      inspectionLogs.append("Service探索エラー: \(error.localizedDescription)")
      return
    }
    guard let services = peripheral.services else {
      inspectionLogs.append("Serviceなし")
      return
    }
    inspectionLogs.append("Service数: \(services.count)")
    for service in services {
      inspectionLogs.append("[Service] \(service.uuid.uuidString)")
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
      var props: [String] = []
      if char.properties.contains(.read) { props.append("R") }
      if char.properties.contains(.write) { props.append("W") }
      if char.properties.contains(.writeWithoutResponse) { props.append("WnR") }
      if char.properties.contains(.notify) { props.append("N") }

      inspectionLogs.append("  └ Char: \(char.uuid.uuidString) [\(props.joined(separator: ","))]")

      if char.properties.contains(.write) || char.properties.contains(.writeWithoutResponse) {
        writeCharacteristics.append(char)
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
    let status = writeToAllWritable(data: packet)
    let hex = packet.map { String(format: "%02X", $0) }.joined(separator: " ")
    return "\(status) | \(hex)"
  }

  func sendNoiseControlPacket(mode: UInt8) -> String {
    let packet = buildBudsPacket(msgId: 0x78, payload: [mode])
    let status = writeToAllWritable(data: packet)
    let hex = packet.map { String(format: "%02X", $0) }.joined(separator: " ")
    return "\(status) | \(hex)"
  }

  private func writeToAllWritable(data: Data) -> String {
    guard let peripheral = connectedPeripheral, !writeCharacteristics.isEmpty else {
      return "未接続またはW特性なし(数:\(writeCharacteristics.count))"
    }
    var targets: [String] = []
    for char in writeCharacteristics {
      let type: CBCharacteristicWriteType = char.properties.contains(.write) ? .withResponse : .withoutResponse
      peripheral.writeValue(data, for: char, type: type)
      targets.append(char.uuid.uuidString)
    }
    return "書込完了(\(targets.joined(separator: ",")))"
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