import Flutter
import UIKit
import CoreBluetooth

@main
@objc class AppDelegate: FlutterAppDelegate {
  private var budsManager: BudsBluetoothManager?

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    let controller : FlutterViewController = window?.rootViewController as! FlutterViewController
    let channel = FlutterMethodChannel(name: "com.haruto.buds2/control",
                                       binaryMessenger: controller.binaryMessenger)

    budsManager = BudsBluetoothManager()

    channel.setMethodCallHandler({
      [weak self] (call: FlutterMethodCall, result: @escaping FlutterResult) -> Void in
      guard let self = self, let manager = self.budsManager else { return }

      switch call.method {
      case "scanAndConnect":
        manager.startScan { status in
          result(status)
        }
      case "setEQ":
        if let args = call.arguments as? [String: Any],
           let presetIndex = args["preset"] as? UInt8 {
          let hexDump = manager.sendEQPacket(preset: presetIndex)
          result("EQ送信完了 (Preset: \(presetIndex)) -> \(hexDump)")
        } else {
          result(FlutterError(code: "INVALID_ARGS", message: "presetが必要です", details: nil))
        }
      case "setNoiseControl":
        if let args = call.arguments as? [String: Any],
           let mode = args["mode"] as? UInt8 {
          let hexDump = manager.sendNoiseControlPacket(mode: mode)
          result("ANC切替送信完了 (Mode: \(mode)) -> \(hexDump)")
        } else {
          result(FlutterError(code: "INVALID_ARGS", message: "modeが必要です", details: nil))
        }
      default:
        result(FlutterMethodNotImplemented)
      }
    })

    GeneratedPluginRegistrant.register(with: self)
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }
}

class BudsBluetoothManager: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate {
  private var centralManager: CBCentralManager!
  private var connectedPeripheral: CBPeripheral?
  private var writeCharacteristic: CBCharacteristic?
  private var statusCallback: ((String) -> Void)?

  override init() {
    super.init()
    centralManager = CBCentralManager(delegate: self, queue: nil)
  }

  func startScan(completion: @escaping (String) -> Void) {
    self.statusCallback = completion
    if centralManager.state == .poweredOn {
      // システム設定で既に接続済みのデバイスも検索対象にする
      centralManager.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
      completion("スキャン開始... Buds2を探しています")
    } else {
      completion("Bluetoothがオフか権限がありません (state: \(centralManager.state.rawValue))")
    }
  }

  func centralManagerDidUpdateState(_ central: CBCentralManager) {
    if central.state == .poweredOn {
      print("Bluetooth Powered On")
    }
  }

  func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral, advertisementData: [String : Any], rssi RSSI: NSNumber) {
    if let name = peripheral.name, name.contains("Buds2") {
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

  func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
    guard let characteristics = service.characteristics else { return }
    for char in characteristics {
      if char.properties.contains(.write) || char.properties.contains(.writeWithoutResponse) {
        writeCharacteristic = char
      }
    }
  }

  // Galaxy Buds2 プロトコルパケット構築
  // [SOM: 0xFD] [Type/Length: 2bytes] [MsgID: 1byte] [Payload...] [CRC16: 2bytes] [EOM: 0xDD]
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
    // 0x86 = EQUALIZER (0:標準, 1:低音強調, 2:ソフト, 3:ダイナミック, 4:クリア, 5:高音強調)
    let packet = buildBudsPacket(msgId: 0x86, payload: [preset])
    writeToBuds(data: packet)
    return packet.map { String(format: "%02X", $0) }.joined(separator: " ")
  }

  func sendNoiseControlPacket(mode: UInt8) -> String {
    // 0x78 = SET_NOISE_CONTROLS (0:オフ, 1:ANCオン, 2:外音取り込み)
    let packet = buildBudsPacket(msgId: 0x78, payload: [mode])
    writeToBuds(data: packet)
    return packet.map { String(format: "%02X", $0) }.joined(separator: " ")
  }

  private func writeToBuds(data: Data) {
    guard let peripheral = connectedPeripheral, let char = writeCharacteristic else {
      print("未接続のためパケット生成のみ実行")
      return
    }
    let type: CBCharacteristicWriteType = char.properties.contains(.write) ? .withResponse : .withoutResponse
    peripheral.writeValue(data, for: char, type: type)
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