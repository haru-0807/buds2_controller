import Flutter
import UIKit
import ObjectiveC.runtime

class SceneDelegate: FlutterSceneDelegate {
  private var budsManager: BudsClassicRfcommManager?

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

    budsManager = BudsClassicRfcommManager(channel: channel)

    channel.setMethodCallHandler { [weak self] (call: FlutterMethodCall, result: @escaping FlutterResult) in
      guard let self = self, let manager = self.budsManager else { return }

      switch call.method {
      case "scanAndConnect":
        manager.connectClassicAndInspect()
        result("Classic BT 探索・RFCOMM検証開始...")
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

class BudsClassicRfcommManager: NSObject {
  private let channel: FlutterMethodChannel
  private var btManagerInstance: AnyObject?
  private var targetDevice: NSObject?
  private var logBuffer: [String] = []

  init(channel: FlutterMethodChannel) {
    self.channel = channel
    super.init()
    loadPrivateBluetoothManager()
  }

  private func pushLog(_ line: String) {
    DispatchQueue.main.async {
      self.logBuffer.append(line)
      if self.logBuffer.count > 18 {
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

  func connectClassicAndInspect() {
    logBuffer.removeAll()
    targetDevice = nil

    guard let btMgr = btManagerInstance else {
      pushLog("[エラー] BluetoothManagerロード失敗")
      return
    }

    // ペアリング済みデバイス一覧から Buds2 を取得
    let pairedSel = NSSelectorFromString("pairedDevices")
    guard btMgr.responds(to: pairedSel),
          let devices = btMgr.perform(pairedSel)?.takeUnretainedValue() as? [NSObject] else {
      pushLog("[エラー] pairedDevices取得失敗")
      return
    }

    pushLog("[Classic] ペアリング済機器数: \(devices.count)")

    for dev in devices {
      let name = (dev.value(forKey: "name") as? String) ?? "不明"
      let addr = (dev.value(forKey: "address") as? String) ?? "?"
      let conn = (dev.value(forKey: "connected") as? Bool) ?? false
      pushLog(" - \(name) (\(addr)) conn=\(conn)")

      if name.localizedCaseInsensitiveContains("Buds") {
        targetDevice = dev
        if !conn {
          let connSel = NSSelectorFromString("connectDevice:")
          if btMgr.responds(to: connSel) {
            btMgr.perform(connSel, with: dev)
            pushLog("   -> 接続要求を送信しました（数秒待って再タップ）")
          }
        }
      }
    }

    guard let device = targetDevice else {
      pushLog("[警告] ペアリング一覧にBudsが見つかりません")
      return
    }

    // BluetoothDeviceクラスが持つサービス・RFCOMM関連メソッドを検査
    let devClass: AnyClass = object_getClass(device)!
    var methodCount: UInt32 = 0
    if let methods = class_copyMethodList(devClass, &methodCount) {
      var interesting: [String] = []
      for i in 0..<Int(methodCount) {
        let selName = NSStringFromSelector(method_getName(methods[i]))
        if selName.localizedCaseInsensitiveContains("service") ||
           selName.localizedCaseInsensitiveContains("rfcomm") ||
           selName.localizedCaseInsensitiveContains("uuid") ||
           selName.localizedCaseInsensitiveContains("channel") ||
           selName.localizedCaseInsensitiveContains("connect") {
          interesting.append(selName)
        }
      }
      free(methods)
      pushLog("[Device API]: \(interesting.joined(separator: ", "))")
    }

    // 接続中サービスビットマスク（connectedServices）の確認
    let svcSel = NSSelectorFromString("connectedServices")
    if device.responds(to: svcSel) {
      let val = device.value(forKey: "connectedServices")
      pushLog("[ConnectedServices]: \(String(describing: val))")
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
    let hex = packet.map { String(format: "%02X", $0) }.joined(separator: " ")
    return "EQ(\(preset)) パケット準備完了 | \(hex)"
  }

  func sendNoiseControlPacket(mode: UInt8) -> String {
    let packet = buildBudsPacket(msgId: 0x78, payload: [mode])
    let hex = packet.map { String(format: "%02X", $0) }.joined(separator: " ")
    return "ANC(\(mode)) パケット準備完了 | \(hex)"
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