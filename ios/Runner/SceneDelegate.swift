import Flutter
import UIKit
import CoreBluetooth
import ObjectiveC.runtime

class SceneDelegate: FlutterSceneDelegate {
  private var budsManager: BudsRealtimeManager?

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

    budsManager = BudsRealtimeManager(channel: channel)

    channel.setMethodCallHandler { [weak self] (call: FlutterMethodCall, result: @escaping FlutterResult) in
      guard let self = self, let manager = self.budsManager else { return }

      switch call.method {
      case "scanAndConnect":
        manager.startConnectionFlow()
        result("探索・接続プロセス開始...")
      case "setEQ":
        if let args = call.arguments as? [String: Any],
           let presetIndex = args["preset"] as? Int {
          let res = manager.sendEQPacket(preset: UInt8(presetIndex))
          result(res)
        } else {
          result(FlutterError(code: "INVALID_ARGS", message: "presetが必要です", details: nil))
        }
      case "setNoiseControl":
        if let args = call.arguments as? [String: Any],
           let mode = args["mode"] as? Int {
          let res = manager.sendNoiseControlPacket(mode: UInt8(mode))
          result(res)
        } else {
          result(FlutterError(code: "INVALID_ARGS", message: "modeが必要です", details: nil))
        }
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }
}

class BudsRealtimeManager: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate {
  private let channel: FlutterMethodChannel
  private var centralManager: CBCentralManager!
  private var connectedPeripheral: CBPeripheral?
  private var writeCharacteristics: [CBCharacteristic] = []
  private var btManagerInstance: AnyObject?
  private var logBuffer: [String] = []

  init(channel: FlutterMethodChannel) {
    self.channel = channel
    super.init()
    centralManager = CBCentralManager(delegate: self, queue: nil)
    loadPrivateBluetoothManager()
  }

  private func pushLog(_ line: String) {
    DispatchQueue.main.async {
      self.logBuffer.append(line)
      if self.logBuffer.count > 12 {
        self.logBuffer.removeFirst()
      }
      self.channel.invokeMethod("onLog", arguments: self.logBuffer.joined(separator: "\n"))
    }
  }

  private func loadPrivateBluetoothManager() {
    let path = "/System/Library/PrivateFrameworks/BluetoothManager.framework/BluetoothManager"
    if dlopen(path, RTLD_NOW) != nil {
      if let cls = NSClassFromString("BluetoothManager") as? NSObject.Type {
        let sel = NSSelectorFromString("sharedInstance")
        if cls.responds(to: sel), let unmanaged = cls.perform(sel) {
          btManagerInstance = unmanaged.takeUnretainedValue()
        }
      }
    }
  }

  func startConnectionFlow() {
    logBuffer.removeAll()
    writeCharacteristics.removeAll()

    // 1. Classic Bluetooth (BluetoothManager) のペアリング済み・接続済み一覧を取得
    if let btMgr = btManagerInstance {
      let pairedSel = NSSelectorFromString("pairedDevices")
      if btMgr.responds(to: pairedSel),
         let devices = btMgr.perform(pairedSel)?.takeUnretainedValue() as? [NSObject] {
        for dev in devices {
          let name = (dev.value(forKey: "name") as? String) ?? ""
          if name.localizedCaseInsensitiveContains("Buds") {
            let addr = (dev.value(forKey: "address") as? String) ?? "?"
            let connected = (dev.value(forKey: "connected") as? Bool) ?? false
            pushLog("[Classic] \(name) (\(addr)) conn=\(connected)")
            // 未接続ならClassic側も接続要求を送る
            if !connected {
              let connSel = NSSelectorFromString("connectDevice:")
              if btMgr.responds(to: connSel) {
                btMgr.perform(connSel, with: dev)
                pushLog("[Classic] 接続コマンド送信")
              }
            }
          }
        }
      }
    }

    // 2. BLE側スキャン（タイムアウトで打ち切らず接続完了まで待機）
    guard centralManager.state == .poweredOn else {
      pushLog("[BLE] Bluetooth未起動 state=\(centralManager.state.rawValue)")
      return
    }

    if let existing = connectedPeripheral, existing.state == .connected {
      pushLog("[BLE] 既に接続済み -> Service探索")
      existing.discoverServices(nil)
      return
    }

    pushLog("[BLE] Buds2をスキャン開始...")
    centralManager.scanForPeripherals(
      withServices: nil,
      options: [CBCentralManagerScanOptionAllowDuplicatesKey: false]
    )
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
    if name.localizedCaseInsensitiveContains("Buds2") {
      centralManager.stopScan()
      connectedPeripheral = peripheral
      peripheral.delegate = self
      pushLog("[BLE] 検出: \(name) -> 接続要求中...")
      centralManager.connect(peripheral, options: nil)
    }
  }

  func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
    pushLog("[BLE] 接続完了！Service探索中...")
    peripheral.discoverServices(nil)
  }

  func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
    pushLog("[BLE] 接続失敗: \(error?.localizedDescription ?? "unknown")")
  }

  func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
    if let error = error {
      pushLog("[BLE] Serviceエラー: \(error.localizedDescription)")
      return
    }
    guard let services = peripheral.services else {
      pushLog("[BLE] Service 0件")
      return
    }
    pushLog("[BLE] Services(\(services.count)): \(services.map { $0.uuid.uuidString }.joined(separator: ","))")
    for s in services {
      peripheral.discoverCharacteristics(nil, for: s)
    }
  }

  func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
    guard let chars = service.characteristics else { return }
    for c in chars {
      var flags: [String] = []
      if c.properties.contains(.read) { flags.append("R") }
      if c.properties.contains(.write) { flags.append("W") }
      if c.properties.contains(.writeWithoutResponse) { flags.append("WnR") }
      if c.properties.contains(.notify) { flags.append("N") }
      pushLog(" └ \(service.uuid.uuidString)/\(c.uuid.uuidString) [\(flags.joined(separator: ","))]")

      if c.properties.contains(.write) || c.properties.contains(.writeWithoutResponse) {
        writeCharacteristics.append(c)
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
    return writePacket(packet, label: "EQ(\(preset))")
  }

  func sendNoiseControlPacket(mode: UInt8) -> String {
    let packet = buildBudsPacket(msgId: 0x78, payload: [mode])
    return writePacket(packet, label: "ANC(\(mode))")
  }

  private func writePacket(_ packet: Data, label: String) -> String {
    let hex = packet.map { String(format: "%02X", $0) }.joined(separator: " ")
    guard let peripheral = connectedPeripheral, !writeCharacteristics.isEmpty else {
      return "\(label) 未接続(W特性:\(writeCharacteristics.count)) | \(hex)"
    }
    for c in writeCharacteristics {
      let type: CBCharacteristicWriteType = c.properties.contains(.write) ? .withResponse : .withoutResponse
      peripheral.writeValue(packet, for: c, type: type)
    }
    return "\(label) 送信完了(\(writeCharacteristics.count)箇所) | \(hex)"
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