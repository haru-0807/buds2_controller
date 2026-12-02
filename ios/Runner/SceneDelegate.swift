import Flutter
import UIKit
import CoreBluetooth
import ObjectiveC.runtime

class SceneDelegate: FlutterSceneDelegate {
  private var budsManager: BudsClassicAndBleManager?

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

    budsManager = BudsClassicAndBleManager()

    channel.setMethodCallHandler { [weak self] (call: FlutterMethodCall, result: @escaping FlutterResult) in
      guard let self = self, let manager = self.budsManager else { return }

      switch call.method {
      case "scanAndConnect":
        manager.inspectClassicAndBle { logOutput in
          result(logOutput)
        }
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

class BudsClassicAndBleManager: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate {
  private var centralManager: CBCentralManager!
  private var connectedPeripheral: CBPeripheral?
  private var writeCharacteristics: [CBCharacteristic] = []
  private var btManagerInstance: AnyObject?
  private var logs: [String] = []

  override init() {
    super.init()
    centralManager = CBCentralManager(delegate: self, queue: nil)
    loadPrivateBluetoothManager()
  }

  // iOSのプライベートフレームワーク BluetoothManager.framework を動的ロード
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

  func inspectClassicAndBle(completion: @escaping (String) -> Void) {
    logs.removeAll()

    // 1. Classic Bluetooth (BluetoothManager) の接続済み・ペアリング済み機器を確認
    if let btMgr = btManagerInstance {
      logs.append("[Classic BT] BluetoothManagerロード成功")
      let connectedSel = NSSelectorFromString("connectedDevices")
      if btMgr.responds(to: connectedSel),
         let devices = btMgr.perform(connectedSel)?.takeUnretainedValue() as? [NSObject] {
        logs.append("[Classic接続済数]: \(devices.count)")
        for dev in devices {
          let name = (dev.value(forKey: "name") as? String) ?? "名称不明"
          let addr = (dev.value(forKey: "address") as? String) ?? "アドレス不明"
          let connected = (dev.value(forKey: "connected") as? Bool) ?? false
          logs.append(" - \(name) [\(addr)] connected=\(connected)")
        }
      } else {
        logs.append("[Classic接続済]: 取得メソッド応答なし")
      }
    } else {
      logs.append("[Classic BT] ロード失敗（サンドボックス制限）")
    }

    // 2. BLE側も3秒スキャンして状態ログを記録
    if centralManager.state == .poweredOn {
      centralManager.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
    }

    DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak self] in
      guard let self = self else { return }
      self.centralManager.stopScan()
      completion(self.logs.joined(separator: "\n"))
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
    if name.localizedCaseInsensitiveContains("Buds2") {
      logs.append("[BLE検出]: \(name) state=\(peripheral.state.rawValue)")
      connectedPeripheral = peripheral
      peripheral.delegate = self
      centralManager.connect(peripheral, options: nil)
    }
  }

  func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
    logs.append("[BLE接続]: 成功 -> Service探索")
    peripheral.discoverServices(nil)
  }

  func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
    logs.append("[BLE接続]: 失敗 (\(error?.localizedDescription ?? "unknown"))")
  }

  func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
    guard let services = peripheral.services else { return }
    logs.append("[BLE Services]: \(services.map { $0.uuid.uuidString }.joined(separator: ", "))")
    for s in services {
      peripheral.discoverCharacteristics(nil, for: s)
    }
  }

  func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
    guard let chars = service.characteristics else { return }
    for c in chars {
      if c.properties.contains(.write) || c.properties.contains(.writeWithoutResponse) {
        writeCharacteristics.append(c)
        logs.append("  -> W Char: \(c.uuid.uuidString)")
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
      return "\(label) 未接続 | \(hex)"
    }
    for c in writeCharacteristics {
      let type: CBCharacteristicWriteType = c.properties.contains(.write) ? .withResponse : .withoutResponse
      peripheral.writeValue(packet, for: c, type: type)
    }
    return "\(label) 送信済 | \(hex)"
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