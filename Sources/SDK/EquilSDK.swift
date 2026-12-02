import Foundation

/// 羽包（AAPS 3.1 tking 版）里厂商 SDK 的**帧层 + 报文层**复刻。
///
/// 和 AAPS 4.0 那套（16 字节分包 + CRC8 + AES）完全不是一回事：
/// - 帧：`2D 2D <body> 2D 2D`，body 里出现 0x2D(SOF) / 0x2F(ESC) 时前面垫一个 0x2F。
///   这两个字节来自 `libjni_interface.so` 的 `DrvUART_Initialize`：
///   `strh w10, [x8,#0x1b8]`，w10 = 0x2F2D（低字节 SOF=0x2D，高字节 ESC=0x2F）。
/// - 报文：12 字节头 + 数据，CRC16/Modbus（初值 0xFFFF、不取反），只覆盖「长度(2)+数据」。
/// - 实体：`EntityDevice` 20 字节 = ID(6) + endian(1) + type(1) + model(4) + version(4) + capacity(4)，
///   其中 `model` 就是泵里存的密码（6 位数字）。
enum EquilSDK {

    static func hex(_ bytes: [UInt8]) -> String {
        bytes.map { String(format: "%02X", $0) }.joined(separator: " ")
    }

    static let sof: UInt8 = 0x2D
    static let esc: UInt8 = 0x2F

    // MARK: - CRC16 / Modbus（与 libjni_interface.so 的表逐项一致）

    private static let crcTable: [UInt16] = {
        (0..<256).map { i -> UInt16 in
            var crc = UInt16(i)
            for _ in 0..<8 {
                if crc & 1 != 0 {
                    crc = (crc >> 1) ^ 0xA001
                } else {
                    crc >>= 1
                }
            }
            return crc
        }
    }()

    static func crc16(_ bytes: [UInt8], initial: UInt16 = 0xFFFF) -> UInt16 {
        var crc = initial
        for b in bytes {
            crc = (crc >> 8) ^ crcTable[Int((crc ^ UInt16(b)) & 0xFF)]
        }
        return crc
    }

    static func crc16(_ data: Data, initial: UInt16 = 0xFFFF) -> UInt16 {
        crc16([UInt8](data), initial: initial)
    }

    // MARK: - 帧

    /// 整帧打包：双 SOF 开头、body 逐字节转义、双 SOF 结尾。
    static func frame(_ body: [UInt8]) -> Data {
        var out: [UInt8] = [sof, sof]
        out.reserveCapacity(body.count + 8)
        for b in body {
            if b == sof || b == esc { out.append(esc) }
            out.append(b)
        }
        out.append(sof)
        out.append(sof)
        return Data(out)
    }

    /// 流式解帧：一次 notify 可能只有半帧，也可能两帧粘在一起。
    final class FrameReader {
        private var buf: [UInt8] = []

        func feed(_ data: Data) -> [[UInt8]] {
            buf.append(contentsOf: data)
            var out: [[UInt8]] = []

            while true {
                // 找帧头（两个连续 SOF）
                var start = -1
                var i = 0
                while i + 1 < buf.count {
                    if buf[i] == sof, buf[i + 1] == sof { start = i; break }
                    i += 1
                }
                guard start >= 0 else {
                    // 没有帧头，留最后一个字节（可能是半个帧头）
                    if buf.count > 1 { buf.removeFirst(buf.count - 1) }
                    break
                }
                if start > 0 { buf.removeFirst(start) }

                var body: [UInt8] = []
                var j = 2
                var ended = false
                while j < buf.count {
                    let b = buf[j]
                    if b == esc {
                        guard j + 1 < buf.count else { break }
                        body.append(buf[j + 1])
                        j += 2
                        continue
                    }
                    if b == sof, j + 1 < buf.count, buf[j + 1] == sof {
                        j += 2
                        ended = true
                        break
                    }
                    body.append(b)
                    j += 1
                }
                if ended {
                    out.append(body)
                    buf.removeFirst(j)
                } else {
                    break // 半帧，等后续 notify
                }
            }
            return out
        }

        func reset() { buf.removeAll() }
    }

    // MARK: - 报文

    struct Message {
        var address: UInt8 = 0
        var sourcePort: UInt8 = 0
        var targetPort: UInt8 = 0
        var operation: UInt8
        var sequence: UInt8 = 0
        var data: [UInt8]

        /// operation 常量（来自 EntityMessage）
        static let opSet: UInt8 = 1
        static let opGet: UInt8 = 2
        static let opNotify: UInt8 = 5
        static let opAck: UInt8 = 6
    }

    /// 12 字节头 + 数据。头：
    /// `addr, srcPort, totalLen, 0, seq, 0, tgtPort, op, crcLo, crcHi, lenLo, lenHi`
    static func body(_ m: Message) -> [UInt8] {
        let n = UInt16(m.data.count)
        var crc = crc16([UInt8(n & 0xFF), UInt8((n >> 8) & 0xFF)])
        crc = crc16(m.data, initial: crc)
        var out: [UInt8] = [
            m.address,
            m.sourcePort,
            UInt8((12 + m.data.count) & 0xFF),
            0,
            m.sequence,
            0,
            m.targetPort,
            m.operation,
            UInt8(crc & 0xFF),
            UInt8((crc >> 8) & 0xFF),
            UInt8(n & 0xFF),
            UInt8((n >> 8) & 0xFF)
        ]
        out.append(contentsOf: m.data)
        return out
    }

    struct Parsed {
        var address: UInt8
        var sourcePort: UInt8
        var targetPort: UInt8
        var operation: UInt8
        var sequence: UInt8
        var crc: UInt16
        var declaredLength: UInt16
        var data: [UInt8]
    }

    static func parse(_ raw: [UInt8]) -> Parsed? {
        guard raw.count >= 12 else { return nil }
        let len = UInt16(raw[10]) | (UInt16(raw[11]) << 8)
        let available = raw.count - 12
        if Int(len) <= available {
            return Parsed(address: raw[0], sourcePort: raw[1], targetPort: raw[6],
                          operation: raw[7],
                          sequence: raw[4],
                          crc: UInt16(raw[8]) | (UInt16(raw[9]) << 8),
                          declaredLength: len,
                          data: Array(raw[12..<(12 + Int(len))]))
        }
        // 长度字段对不上时，把剩下的都当数据，至少让日志能看到
        return Parsed(address: raw[0], sourcePort: raw[1], targetPort: raw[6],
                      operation: raw[7], sequence: raw[4],
                      crc: UInt16(raw[8]) | (UInt16(raw[9]) << 8),
                      declaredLength: len, data: Array(raw[12...]))
    }

    // MARK: - EntityDevice（20 字节）

    struct DeviceEntity {
        var id: [UInt8]
        var endian: UInt8
        var type: UInt8
        var model: UInt32
        var version: UInt32
        var capacity: UInt32

        var serial: String {
            id.map { String(format: "%02X", $0) }.joined()
        }

        init(id: [UInt8], endian: UInt8 = 0, type: UInt8 = 2,
             model: UInt32, version: UInt32 = 0, capacity: UInt32 = 0) {
            self.id = id
            self.endian = endian
            self.type = type
            self.model = model
            self.version = version
            self.capacity = capacity
        }

        init?(bytes: [UInt8]) {
            guard bytes.count >= 20 else { return nil }
            id = Array(bytes[0..<6])
            endian = bytes[6]
            type = bytes[7]
            model = UInt32(bytes[8]) | (UInt32(bytes[9]) << 8)
                | (UInt32(bytes[10]) << 16) | (UInt32(bytes[11]) << 24)
            version = UInt32(bytes[12]) | (UInt32(bytes[13]) << 8)
                | (UInt32(bytes[14]) << 16) | (UInt32(bytes[15]) << 24)
            capacity = UInt32(bytes[16]) | (UInt32(bytes[17]) << 8)
                | (UInt32(bytes[18]) << 16) | (UInt32(bytes[19]) << 24)
        }

        func bytes(model: UInt32? = nil, endian: UInt8? = nil) -> [UInt8] {
            var out = id
            let e = endian ?? self.endian
            out.append(e)
            out.append(type)
            let m = model ?? self.model
            for shift in stride(from: 0, through: 24, by: 8) {
                out.append(UInt8((m >> UInt32(shift)) & 0xFF))
            }
            for shift in stride(from: 0, through: 24, by: 8) {
                out.append(UInt8((version >> UInt32(shift)) & 0xFF))
            }
            for shift in stride(from: 0, through: 24, by: 8) {
                out.append(UInt8((capacity >> UInt32(shift)) & 0xFF))
            }
            return out
        }
    }

    /// 从一帧 body 的数据区里找 20 字节设备实体：尾部 20 字节最可信，
    /// 但也允许前面带 1~4 字节应答码。
    static func deviceEntity(in data: [UInt8]) -> DeviceEntity? {
        if data.count >= 20, let e = DeviceEntity(bytes: Array(data.suffix(20))),
           e.id.contains(where: { $0 != 0 }) || e.model != 0 || e.type != 0 {
            return e
        }
        if data.count >= 20, let e = DeviceEntity(bytes: Array(data.prefix(20))),
           e.id.contains(where: { $0 != 0 }) || e.model != 0 || e.type != 0 {
            return e
        }
        return nil
    }
}
