import Foundation
import CoreBluetooth

/// 羽包厂商 SDK 的配对会话（queryDevice → 读 model → 必要时 setModel）。
///
/// 只做「读/写密码」这一件事，绝不发别的设置命令 —— 就算帧层还没校准，
/// 最坏情况是泵不回应，不会把泵写坏或锁死。
final class EquilSDKSession {

    enum SessionError: LocalizedError {
        case timeout
        case connectFailed(String)
        case noDevice(String)
        case wrongPassword(UInt32)
        case rejected(String)

        var errorDescription: String? {
            switch self {
            case .timeout: return "超时：泵没有回应（帧层或通道可能不对）"
            case .connectFailed(let s): return "连接失败：\(s)"
            case .noDevice(let s): return s
            case .wrongPassword(let m): return "泵里存的密码是 \(String(format: "%06u", m))，和输入的不一致"
            case .rejected(let s): return s
            }
        }
    }

    private let ble: EquilBLEManager
    private let log: (String) -> Void
    private let parser = EquilSDK.FrameReader()

    private var seq: UInt8 = 1
    private var password: String = ""
    private var expectedSerial: String = ""
    private var device: EquilSDK.DeviceEntity?
    private var completion: ((Result<String, SessionError>) -> Void)?
    private var timeoutWork: DispatchWorkItem?
    private var finished = false
    private var phase = "connect"

    init(ble: EquilBLEManager, log: @escaping (String) -> Void) {
        self.ble = ble
        self.log = log
    }

    func start(serial: String, password: String, target: CBPeripheral?, timeout: TimeInterval = 20,
               completion: @escaping (Result<String, SessionError>) -> Void) {
        self.password = password
        self.expectedSerial = serial.uppercased()
        self.completion = completion
        self.finished = false
        self.device = nil
        self.parser.reset()
        self.seq = 1
        self.phase = "connect"

        let work = DispatchWorkItem { [weak self] in
            self?.finish(.failure(.timeout))
        }
        timeoutWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout, execute: work)

        ble.onReady = { [weak self] in
            guard let self, !self.finished else { return }
            self.ble.onReady = nil
            self.log("SDK：notify 已启用，通道 \(self.ble.channel == 1 ? "FFE0/FFE1" : "F000/F001")")
            self.sendQuery()
        }
        ble.onNotify = { [weak self] data in
            self?.handleNotify(data)
        }
        ble.onDisconnected = { [weak self] err in
            guard let self, !self.finished else { return }
            if let err {
                self.finish(.failure(.connectFailed(err.localizedDescription)))
            }
        }

        if let target {
            if ble.isConnected {
                ble.disconnect()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                    self?.ble.connect(target)
                }
            } else {
                ble.connect(target)
            }
        } else {
            // 句柄失效：按名字重新扫描由上层负责，这里直接报错
            finish(.failure(.connectFailed("设备句柄失效，请回上一步重新扫描")))
        }
    }

    func cancel() {
        finish(.failure(.timeout), silent: true)
    }

    // MARK: - 发送

    private func nextSeq() -> UInt8 {
        defer {
            seq = seq >= 0x3F ? 1 : seq + 1
        }
        return seq
    }

    private func send(_ message: EquilSDK.Message, note: String) {
        var m = message
        m.sequence = nextSeq()
        let body = EquilSDK.body(m)
        let frame = EquilSDK.frame(body)
        log("SDK 发（\(note)）body=\(EquilSDK.hex(body))")
        log("SDK 发（\(note)）frame=\(EquilSDK.hex([UInt8](frame)))")
        let packets = slice(frame)
        ble.send(packets: packets)
    }

    /// 按当前 MTU 切片；SDK 自己也是按 BLE 包长切的。
    private func slice(_ frame: Data) -> [Data] {
        let mtu = ble.currentPeripheral?.maximumWriteValueLength(for: .withResponse) ?? 20
        let size = max(1, min(mtu, 62)) // SDK 侧 DrvUART_Write 上限 0x3e
        var out: [Data] = []
        var offset = 0
        let bytes = [UInt8](frame)
        while offset < bytes.count {
            let end = min(offset + size, bytes.count)
            out.append(Data(bytes[offset..<end]))
            offset = end
        }
        return out
    }

    private func sendQuery() {
        phase = "query"
        device = nil
        send(.init(operation: EquilSDK.Message.opGet, data: [0, 0]), note: "queryDevice")
    }

    private func sendPassword(_ pwd: UInt32) {
        guard let device else { return }
        phase = "setModel"
        let data = device.bytes(model: pwd)
        log("SDK：把密码写进泵（\(pwd)），实体=\(EquilSDK.hex(data))")
        send(.init(operation: EquilSDK.Message.opSet, data: data), note: "setModel")
    }

    // MARK: - 接收

    private func handleNotify(_ data: Data) {
        guard !finished else { return }
        log("SDK 收：\(EquilSDK.hex([UInt8](data)))")
        let bodies = parser.feed(data)
        for body in bodies {
            log("SDK 解帧：\(EquilSDK.hex(body))")
            guard let msg = EquilSDK.parse(body) else {
                log("SDK：body 太短，忽略")
                continue
            }
            log("SDK 报文：src=\(msg.sourcePort) tgt=\(msg.targetPort) op=\(msg.operation) seq=\(msg.sequence) len=\(msg.declaredLength) data=\(EquilSDK.hex(msg.data))")
            handle(msg)
        }
    }

    private func handle(_ msg: EquilSDK.Parsed) {
        switch phase {
        case "query":
            guard let entity = EquilSDK.deviceEntity(in: msg.data) else {
                // 还没拿到设备实体，继续等
                return
            }
            device = entity
            let sn = entity.serial
            log("SDK：读到设备 SN=\(sn) model=\(entity.model) version=\(entity.version) capacity=\(entity.capacity)")
            if !expectedSerial.isEmpty, sn.uppercased() != expectedSerial {
                log("SDK：回包 SN 与广播名不一致（\(sn) vs \(expectedSerial)），仍继续")
            }
            guard let pwd = UInt32(password), password.count == 6 else {
                finish(.failure(.rejected("密码必须是 6 位数字")))
                return
            }
            if entity.model == 0 {
                log("SDK：泵里没有密码（model=0），写入 \(password)")
                sendPassword(pwd)
            } else if entity.model == pwd {
                log("SDK：泵里已有密码且一致 —— 视为已绑定")
                finish(.success("泵里已存同一密码（mode=已绑定）"))
            } else {
                finish(.failure(.wrongPassword(entity.model)))
            }

        case "setModel":
            // 设置完成后回包一般是确认帧；再读一次设备确认 model 已变
            log("SDK：setModel 收到回包 op=\(msg.operation) data=\(EquilSDK.hex(msg.data))")
            phase = "verify"
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                self?.sendQuery()
            }

        case "verify":
            guard let entity = EquilSDK.deviceEntity(in: msg.data) else { return }
            if entity.model == UInt32(password) {
                log("SDK：验证通过，泵里 model=\(entity.model)")
                finish(.success("配对成功（已写入 \(password)）"))
            } else {
                finish(.failure(.rejected("写入后读取到的密码是 \(entity.model)，与输入不一致")))
            }

        default:
            break
        }
    }

    // MARK: - 收尾

    private func finish(_ result: Result<String, SessionError>, silent: Bool = false) {
        guard !finished else { return }
        finished = true
        timeoutWork?.cancel()
        ble.onReady = nil
        ble.onNotify = nil
        ble.onDisconnected = nil
        if !silent {
            completion?(result)
        }
        completion = nil
    }
}
