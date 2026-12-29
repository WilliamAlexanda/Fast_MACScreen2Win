// ScreenStream sender (macOS 13+)
// ScreenCaptureKit -> VideoToolbox (HW, low-latency, no B-frames) -> TCP
//
// 协议 (little-endian):
//   连接建立后发送 Hello: "SSTR" u32 codec(0=H.264,1=HEVC) u32 width u32 height
//   之后每帧:            u32 payloadLen u32 flags(bit0=keyframe, bit1=心跳) u64 captureTimeUs, 然后是 Annex-B 码流
//                        心跳: payloadLen=0, flags=2；1 秒内没发过帧就发一个，接收端 3 秒收不到任何东西即判定断线并重连
//   接收端回传 ACK:       u32 type(1=解码完成,2=已显示,3=请求关键帧,4=心跳) u32 0 u64 captureTimeUs（原样回传，Mac 端用自己的时钟算延迟）
//                        Mac 端 5 秒收不到接收端任何消息即断开该连接（对方休眠/断网时不会发 FIN）

import AppKit
import CoreMedia
import CoreVideo
import IOKit.pwr_mgt
import Foundation
import Metal
import MetalPerformanceShaders
import Network
import ScreenCaptureKit
import VideoToolbox

// MARK: - 参数

struct Options {
    var port: UInt16 = 9999
    var display = 0
    var fps = 65
    var bitrateMbps = 200
    var linkMbps = 1000  // 网线速率；瞬时峰值不超过它的 90%，避免在网线上排队
    var hevc = true
    var lowLatencyRC = false // 实测 M2 上 HEVC 开启后编码反而慢一倍
    var width = 0   // 0 = 显示器原生像素分辨率
    var height = 0
    var virtualW = 0, virtualH = 0 // --virtual：创建虚拟屏（逻辑分辨率，即「看起来像」的尺寸）
    var hidpi = false               // 虚拟屏开启 HiDPI（实际像素 = 2 倍）
    var refresh = 0                 // 虚拟屏刷新率，0 = 跟 --fps 一致
    var noCap = false   // 默认超过 4K 像素数时缩到 4K（M2 编码 5K 跟不上 60fps）
    var maxInFlight = 2 // 已发送但 Windows 尚未解码完成的帧数上限，超过就丢采集帧（不会破坏参考帧链）

    // --imac：5K iMac 接收端（imac/receiver.swift）专用的分块模式
    var imac = false
    var cols = 4, rows = 4
    var motionW = 3200, motionH = 1800
    var wifiMbps = 0.0      // iMac 从 Wi-Fi 连进来时的总码率上限，0 = 连上后测速自动选；走网线不限
    var displaySet = false

    static func parse() -> Options {
        var o = Options()
        var it = CommandLine.arguments.dropFirst().makeIterator()
        while let a = it.next() {
            func next() -> String { it.next() ?? "" }
            switch a {
            case "--port": o.port = UInt16(next()) ?? o.port
            case "--display": o.display = Int(next()) ?? 0; o.displaySet = true
            case "--imac": o.imac = true
            case "--tiles":
                let p = next().split(separator: "x").compactMap { Int($0) }
                if p.count == 2, p[0] > 0, p[1] > 0, p[0] * p[1] <= 32 { o.cols = p[0]; o.rows = p[1] }
            case "--motion":
                let p = next().split(separator: "x").compactMap { Int($0) }
                if p.count == 2 { o.motionW = p[0] & ~1; o.motionH = p[1] & ~3 }
            case "--wifi-bitrate": o.wifiMbps = max(2, Double(next()) ?? o.wifiMbps)
            case "--fps": o.fps = Int(next()) ?? 60
            case "--bitrate": o.bitrateMbps = Int(next()) ?? o.bitrateMbps
            case "--link": o.linkMbps = Int(next()) ?? o.linkMbps
            case "--h264": o.hevc = false
            case "--llrc": o.lowLatencyRC = true
            case "--size":
                let p = next().split(separator: "x").compactMap { Int($0) }
                if p.count == 2 { o.width = p[0]; o.height = p[1] }
            case "--max-inflight": o.maxInFlight = max(1, Int(next()) ?? 2)
            case "--list": o.display = -1
            case "--no-cap": o.noCap = true
            case "--virtual":
                let p = next().split(separator: "x").compactMap { Int($0) }
                if p.count == 2 { o.virtualW = p[0]; o.virtualH = p[1] }
            case "--hidpi": o.hidpi = true
            case "--refresh": o.refresh = Int(next()) ?? 0
            default:
                print("""
                用法: sender [--port 9999] [--display N] [--fps 65] [--bitrate 200] [--link 1000] [--h264]
                             [--size 3840x2160] [--max-inflight 2] [--llrc] [--no-cap] [--list]
                             [--virtual 1920x1080 [--hidpi] [--refresh 65]]
                5K iMac: sender --imac [--tiles 4x4] [--motion 3200x1800] [--wifi-bitrate 30（默认测速后自动选）]   （默认 2560x1440 HiDPI 虚拟屏，iMac 连上才创建）
                """)
                exit(a == "-h" || a == "--help" ? 0 : 1)
            }
        }
        if o.imac {
            if o.virtualW == 0 && !o.displaySet { o.virtualW = 2560; o.virtualH = 1440; o.hidpi = true }
            o.noCap = true
            if !CommandLine.arguments.contains("--fps") { o.fps = 60 }
        }
        return o
    }
}

func nowUs() -> UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1000 }

// MARK: - 网络 (单客户端，新连接替换旧连接)

final class Server {
    private let queue = DispatchQueue(label: "net")
    private var listener: NWListener?
    private let port: UInt16
    private let params: NWParameters
    private var conn: NWConnection?
    private var lastRx: UInt64 = 0      // 最近一次收到接收端消息的时间
    private var lastTx: UInt64 = 0      // 最近一次发出数据的时间
    private var heartbeat: DispatchSourceTimer?
    private var sleepAssertion: IOPMAssertionID = 0

    /// 有接收端连着时阻止 Mac 因「闲置」而关屏/休眠（用户看的是 Windows 上的画面，Mac 会误以为没人在用）；
    /// 手动休眠（合盖、菜单里选睡眠）不受影响，唤醒后会自动恢复串流
    private func setKeepAwake(_ on: Bool) {
        if on && sleepAssertion == 0 {
            IOPMAssertionCreateWithName(kIOPMAssertPreventUserIdleDisplaySleep as CFString,
                                        IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                        "ScreenStream streaming to Windows" as CFString, &sleepAssertion)
        } else if !on && sleepAssertion != 0 {
            IOPMAssertionRelease(sleepAssertion)
            sleepAssertion = 0
        }
    }
    private var outstanding = 0          // 已提交编码、还没收到"解码完成"ACK 的帧数（覆盖 编码+网络+解码 整条流水线）
    private var lastAck: UInt64 = 0
    var onAck: ((UInt32, UInt64) -> Void)?
    var onDecodeUs: ((UInt32) -> Void)?     // iMac 接收端在解码 ACK 里附带的本机耗时
    private var hello = Data()
    var onClientReady: (() -> Void)?
    var onKeyRequest: (() -> Void)?
    private var greeted = false             // 当前连接发来过消息（确认是接收端，而不是端口扫描之类）
    private let onPresence: ((Bool) -> Void)?
    private var wifi = false                // 当前连接不是从有线网卡进来的
    private let probeWifi: Bool             // Wi-Fi 连接先测速再开始串流
    private var probing = false, probeLast: UInt32?
    private var probe = (t0: UInt64(0), sent: 0, acked: 0, warmT: UInt64(0), warmBytes: 0, id: UInt32(0))
    private var link = 0.0                  // 测出的带宽 Mbps，0 = 没测
    private static let probeChunk = Data((0..<65536).map { _ in UInt8.random(in: 0...255) })
    let maxInFlight: Int

    /// onPresence：接收端上线（收到它的第一条消息）/ 离线
    init(port: UInt16, maxInFlight: Int, probeWifi: Bool = false, hello: Data = Data(), onPresence: ((Bool) -> Void)? = nil) throws {
        self.maxInFlight = maxInFlight; self.probeWifi = probeWifi
        self.hello = hello; self.onPresence = onPresence
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        params = NWParameters(tls: nil, tcp: tcp)
        params.serviceClass = .interactiveVideo
        self.port = port
        try startListener()
        let hb = DispatchSource.makeTimerSource(queue: queue)
        hb.setEventHandler { [weak self] in self?.tick() }
        hb.schedule(deadline: .now() + 1, repeating: 1)
        hb.resume()
        heartbeat = hb
    }

    /// 休眠唤醒 / 网卡重新插拔后监听可能失效，失效就 1 秒后重建
    private func startListener() throws {
        let l = try NWListener(using: params, on: NWEndpoint.Port(rawValue: port)!)
        l.newConnectionHandler = { [weak self] c in self?.accept(c) }
        l.stateUpdateHandler = { [weak self, weak l] st in
            guard let self, let l, case .failed(let e) = st else { return }
            print("监听失效（\(e)），1 秒后重建")
            l.cancel()
            self.queue.asyncAfter(deadline: .now() + 1) { self.retryListener() }
        }
        l.start(queue: queue)
        listener = l
    }

    private func retryListener() {
        do { try startListener(); print("监听已恢复") } catch {
            queue.asyncAfter(deadline: .now() + 1) { self.retryListener() }
        }
    }

    /// 每秒：检测接收端是否还活着；空闲时发心跳，让接收端能区分「画面没变化」和「连接已断」
    private func tick() {
        guard let c = conn, case .ready = c.state else { return }
        if nowUs() - lastRx > 5_000_000 {
            print("接收端 5 秒无响应（可能休眠或断网），断开并等待重连")
            c.cancel()
            conn = nil
            setKeepAwake(false)
            onPresence?(false)
            return
        }
        if probing && nowUs() - probe.t0 > 4_500_000 { finishProbe() }      // 太慢或 ACK 丢了：按已收到的算
        if nowUs() - lastTx > 1_000_000 {
            var d = Data()
            d.appendLE(UInt32(0)); d.appendLE(UInt32(2)); d.appendLE(nowUs())
            c.send(content: d, completion: .idempotent)
            lastTx = nowUs()
        }
    }

    func setHello(codecHEVC: Bool, width: Int, height: Int) {
        var d = Data("SSTR".utf8)
        d.appendLE(UInt32(codecHEVC ? 1 : 0)); d.appendLE(UInt32(width)); d.appendLE(UInt32(height))
        queue.sync { hello = d }
    }

    func setHello(raw: Data) { queue.sync { hello = raw } }

    /// 在网络队列上修改回调（这时可能已经有客户端连着）
    func setHandlers(_ f: (Server) -> Void) { queue.sync { f(self) } }

    private func accept(_ c: NWConnection) {
        conn?.cancel()
        conn = c
        greeted = false; probing = false; probeLast = nil; link = 0
        outstanding = 0
        lastAck = nowUs()
        lastRx = nowUs()
        lastTx = nowUs()
        c.stateUpdateHandler = { [weak self, weak c] st in
            guard let self, let c else { return }
            switch st {
            case .ready: self.ready(c)
            case .failed, .cancelled:
                if self.conn === c { self.conn = nil; print("客户端断开"); self.onPresence?(false) }
                if self.conn == nil { self.setKeepAwake(false) }
            default: break
            }
        }
        c.start(queue: queue)
    }

    private func ready(_ c: NWConnection) {
        let p = c.currentPath
        wifi = !(p?.usesInterfaceType(.wiredEthernet) ?? true || p?.usesInterfaceType(.loopback) ?? true)
        print("客户端已连接: \(c.endpoint)\(wifi ? "（Wi-Fi）" : "")")
        setKeepAwake(true)
        c.send(content: hello, completion: .idempotent)
        readAcks(c)
        guard wifi && probeWifi else { onClientReady?(); return }
        probing = true
        probe = (nowUs(), 0, 0, 0, 0, 0)
        pumpProbe(c)
    }

    // MARK: 测速：发接收端会直接丢弃的数据（尺寸为 0 的鼠标图案），每块后面跟一个空帧，收到它的 ACK 就知道前面的都到了

    private func pumpProbe(_ c: NWConnection) {
        let dt = Double(nowUs() - probe.t0) / 1e6, n = Self.probeChunk.count
        guard dt < 1.8 else { return }
        // 在途数据约等于 0.3 秒的量：既能跑满带宽，慢网络上也不会积压太久
        let window = min(4 << 20, max(4 * n, Int(Double(probe.acked) / max(dt, 0.05) * 0.3)))
        while probe.sent - probe.acked < window {
            probe.id += 1; probe.sent += n
            var d = tiledPacket(flags: 8, ts: 0, ext: (0, 0, 0, 0), payload: n) { p in Self.probeChunk.withUnsafeBytes { p.copyMemory(from: $0.baseAddress!, byteCount: n) } }
            d.append(tiledPacket(flags: 16, ts: nowUs(), ext: (probe.id, 1 << 16, 0, 0), payload: 0) { _ in })
            c.send(content: d, completion: .idempotent)
            lastTx = nowUs()
        }
    }

    private func probeAck(_ c: NWConnection) {
        let t = nowUs(), dt = Double(t - probe.t0) / 1e6
        probe.acked += Self.probeChunk.count
        if probe.warmT == 0 && dt > 0.4 { probe.warmT = t; probe.warmBytes = probe.acked }      // 跳过 TCP 起步阶段
        pumpProbe(c)
        if probe.acked >= probe.sent { finishProbe() }
    }

    private func finishProbe() {
        let t = nowUs(), warm = probe.warmT > 0 && probe.acked - probe.warmBytes > 4 * Self.probeChunk.count
        let bytes = warm ? probe.acked - probe.warmBytes : probe.acked, us = t - (warm ? probe.warmT : probe.t0)
        link = max(1, Double(bytes * 8) / Double(max(1, us)))
        probing = false; probeLast = probe.id
        outstanding = 0; lastAck = t
        onClientReady?()
    }

    /// 接收端严格按帧号显示：测速用掉的帧号之后要接着编
    func takeProbeId() -> UInt32? { queue.sync { defer { probeLast = nil }; return probeLast } }
    var linkMbps: Double { queue.sync { link } }

    private func readAcks(_ c: NWConnection) {
        c.receive(minimumIncompleteLength: 16, maximumLength: 16) { [weak self] data, _, done, err in
            guard let self, self.conn === c else { return }
            if let d = data, d.count == 16 {
                self.lastRx = nowUs()
                if !self.greeted { self.greeted = true; self.onPresence?(true) }
                let type = d.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 0, as: UInt32.self).littleEndian }
                let extra = d.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 4, as: UInt32.self).littleEndian }
                let ts = d.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 8, as: UInt64.self).littleEndian }
                switch type {
                case 1 where self.probing: self.probeAck(c)
                case 1:
                    self.onDecodeUs?(extra)
                    self.outstanding = max(0, self.outstanding - 1); self.lastAck = nowUs()
                    self.onAck?(type, ts)
                case 2: self.onAck?(type, ts)
                case 3: self.onKeyRequest?()
                default: break // 4 = 心跳
                }
            }
            if !done && err == nil { self.readAcks(c) } else { c.cancel() }     // 对方正常退出：立刻断开，不用等 5 秒超时
        }
    }

    /// 流水线有空位就占一个位置；force=true（关键帧）时无条件占位
    func reserve(force: Bool) -> Bool {
        queue.sync {
            guard conn != nil else { return false }
            // 1 秒没有 ACK（比如丢了一个），重置计数，避免永久卡死
            if outstanding > 0 && nowUs() - lastAck > 1_000_000 { outstanding = 0; lastAck = nowUs() }
            guard force || outstanding < maxInFlight + (wifi ? wifiExtraInFlight : 0) else { return false }
            outstanding += 1
            return true
        }
    }

    /// 编码失败时归还位置
    func release() { queue.async { self.outstanding = max(0, self.outstanding - 1) } }
    var hasClient: Bool { queue.sync { conn != nil && !probing } }
    var viaWifi: Bool { queue.sync { wifi } }
    var wifiExtraInFlight = 0       // Wi-Fi 往返时间长，允许多几帧在途

    func send(_ data: Data) {
        queue.async {
            guard let c = self.conn, !self.probing else { return }
            c.send(content: data, completion: .idempotent)
            self.lastTx = nowUs()
        }
    }
}

extension Data {
    mutating func appendLE<T: FixedWidthInteger>(_ v: T) {
        Swift.withUnsafeBytes(of: v.littleEndian) { append(contentsOf: $0) }
    }
}

// MARK: - 编码器

final class Encoder {
    private var session: VTCompressionSession?
    private let hevc: Bool
    private let startCode: [UInt8] = [0, 0, 0, 1]
    var onFrame: ((Data, Bool, UInt64) -> Void)?
    var onDrop: (() -> Void)?

    init(width: Int, height: Int, fps: Int, bitrateMbps: Int, linkMbps: Int, hevc: Bool, lowLatencyRC: Bool) throws {
        self.hevc = hevc
        let codec = hevc ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264
        func make(lowLatency: Bool) -> VTCompressionSession? {
            var spec: [CFString: Any] = [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true]
            if lowLatency { spec[kVTVideoEncoderSpecification_EnableLowLatencyRateControl] = true }
            var s: VTCompressionSession?
            let st = VTCompressionSessionCreate(
                allocator: nil, width: Int32(width), height: Int32(height), codecType: codec,
                encoderSpecification: spec as CFDictionary, imageBufferAttributes: nil,
                compressedDataAllocator: nil, outputCallback: nil, refcon: nil, compressionSessionOut: &s)
            return st == noErr ? s : nil
        }
        var lowLatency = lowLatencyRC
        var s = make(lowLatency: lowLatency)
        if s == nil && lowLatency { lowLatency = false; s = make(lowLatency: false) }
        guard let s else { throw NSError(domain: "VT", code: 1, userInfo: [NSLocalizedDescriptionKey: "无法创建硬件编码器"]) }
        session = s
        print("编码器: \(hevc ? "HEVC" : "H.264") \(width)x\(height)@\(fps) 平均≤\(bitrateMbps)Mbps 峰值≤\(min(bitrateMbps * 2, linkMbps * 9 / 10))Mbps 低延迟码控=\(lowLatency)")

        let bps = bitrateMbps * 1_000_000
        // 0.1 秒窗口内的峰值：平均码率的 2 倍，但不超过网线的 90%
        let peakBps = min(bps * 2, linkMbps * 1_000_000 * 9 / 10)
        let props: [CFString: Any] = [
            kVTCompressionPropertyKey_RealTime: true,
            kVTCompressionPropertyKey_AllowFrameReordering: false,   // 无 B 帧
            kVTCompressionPropertyKey_ProfileLevel: hevc ? kVTProfileLevel_HEVC_Main_AutoLevel : kVTProfileLevel_H264_High_AutoLevel,
            kVTCompressionPropertyKey_AverageBitRate: bps,
            kVTCompressionPropertyKey_DataRateLimits: [peakBps / 8 / 10, 0.1] as CFArray,
            kVTCompressionPropertyKey_ExpectedFrameRate: fps,
            kVTCompressionPropertyKey_MaxKeyFrameInterval: fps * 600,  // TCP 无丢包，按需强制关键帧
            kVTCompressionPropertyKey_MaxFrameDelayCount: 0,
            kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality: true,
            kVTCompressionPropertyKey_MaximizePowerEfficiency: false,
            kVTCompressionPropertyKey_ColorPrimaries: kCVImageBufferColorPrimaries_ITU_R_709_2,
            kVTCompressionPropertyKey_TransferFunction: kCVImageBufferTransferFunction_ITU_R_709_2,
            kVTCompressionPropertyKey_YCbCrMatrix: kCVImageBufferYCbCrMatrix_ITU_R_709_2,
        ]
        for (k, v) in props {
            let st = VTSessionSetProperty(s, key: k, value: v as CFTypeRef)
            if st != noErr { print("  (忽略不支持的属性 \(k): \(st))") }
        }
        VTCompressionSessionPrepareToEncodeFrames(s)
    }

    func encode(_ pb: CVPixelBuffer, captureUs: UInt64, forceKey: Bool) {
        guard let session else { return }
        let pts = CMTime(value: CMTimeValue(captureUs), timescale: 1_000_000)
        let fp: CFDictionary? = forceKey ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil
        VTCompressionSessionEncodeFrame(session, imageBuffer: pb, presentationTimeStamp: pts, duration: .invalid,
                                        frameProperties: fp, infoFlagsOut: nil) { [weak self] status, _, sb in
            guard let self else { return }
            guard status == noErr, let sb else { self.onDrop?(); return }
            self.handle(sb, captureUs: captureUs)
        }
    }

    private func handle(_ sb: CMSampleBuffer, captureUs: UInt64) {
        guard let bb = CMSampleBufferGetDataBuffer(sb), let fmt = CMSampleBufferGetFormatDescription(sb) else { onDrop?(); return }
        var isKey = true
        if let att = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[CFString: Any]],
           let notSync = att.first?[kCMSampleAttachmentKey_NotSync] as? Bool {
            isKey = !notSync
        }

        var out = Data()
        out.reserveCapacity(CMBlockBufferGetDataLength(bb) + 512)
        out.append(contentsOf: [UInt8](repeating: 0, count: 16)) // header 占位
        var nalLenSize: Int32 = 4

        // 关键帧前附带 VPS/SPS/PPS
        var count = 0
        if hevc {
            CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(fmt, parameterSetIndex: 0, parameterSetPointerOut: nil,
                parameterSetSizeOut: nil, parameterSetCountOut: &count, nalUnitHeaderLengthOut: &nalLenSize)
        } else {
            CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, parameterSetIndex: 0, parameterSetPointerOut: nil,
                parameterSetSizeOut: nil, parameterSetCountOut: &count, nalUnitHeaderLengthOut: &nalLenSize)
        }
        if isKey {
            for i in 0..<count {
                var p: UnsafePointer<UInt8>?; var n = 0
                if hevc {
                    CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(fmt, parameterSetIndex: i, parameterSetPointerOut: &p,
                        parameterSetSizeOut: &n, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
                } else {
                    CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, parameterSetIndex: i, parameterSetPointerOut: &p,
                        parameterSetSizeOut: &n, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
                }
                if let p { out.append(contentsOf: startCode); out.append(p, count: n) }
            }
        }

        // AVCC(长度前缀) -> Annex-B(起始码)
        let total = CMBlockBufferGetDataLength(bb)
        var raw = [UInt8](repeating: 0, count: total)
        CMBlockBufferCopyDataBytes(bb, atOffset: 0, dataLength: total, destination: &raw)
        let ls = Int(nalLenSize)
        var off = 0
        while off + ls <= total {
            var len = 0
            for i in 0..<ls { len = (len << 8) | Int(raw[off + i]) }
            off += ls
            guard len > 0, off + len <= total else { break }
            out.append(contentsOf: startCode)
            out.append(contentsOf: raw[off..<(off + len)])
            off += len
        }

        let payload = UInt32(out.count - 16)
        out.withUnsafeMutableBytes { b in
            b.storeBytes(of: payload.littleEndian, toByteOffset: 0, as: UInt32.self)
            b.storeBytes(of: UInt32(isKey ? 1 : 0).littleEndian, toByteOffset: 4, as: UInt32.self)
            b.storeBytes(of: captureUs.littleEndian, toByteOffset: 8, as: UInt64.self)
        }
        onFrame?(out, isKey, captureUs)
    }
}

// MARK: - 采集

final class Capturer: NSObject, SCStreamOutput, SCStreamDelegate {
    let encoder: Encoder
    let server: Server
    private let lock = NSLock()
    private var lastBuffer: CVPixelBuffer?
    private var needKey = true
    private let q = DispatchQueue(label: "capture", qos: .userInteractive)
    var stream: SCStream?
    private var target: (id: CGDirectDisplayID, w: Int, h: Int, fps: Int)?
    private var restarting = false
    var beforeRestart: (() -> Void)?   // 重启采集前调用（虚拟屏借此重新确认分辨率）

    // 统计
    private var statFrames = 0, statDropped = 0, statBytes = 0, statEncUs: UInt64 = 0
    private var statDec = 0, statDecUs: UInt64 = 0, statShown = 0, statShownUs: UInt64 = 0
    private var statStart = nowUs()
    private let statTimer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "stats"))

    init(encoder: Encoder, server: Server) {
        self.encoder = encoder; self.server = server
        super.init()
        encoder.onFrame = { [weak self] data, _, capUs in
            guard let self else { return }
            server.send(data)
            self.lock.lock()
            self.statFrames += 1; self.statBytes += data.count; self.statEncUs += nowUs() - capUs
            self.lock.unlock()
        }
        encoder.onDrop = { server.release() }
        server.onAck = { [weak self] type, capUs in
            guard let self else { return }
            let lat = nowUs() &- capUs
            guard lat < 10_000_000 else { return }
            self.lock.lock()
            if type == 1 { self.statDec += 1; self.statDecUs += lat } else { self.statShown += 1; self.statShownUs += lat }
            self.lock.unlock()
        }
        // 新客户端 / 接收端解码出错：立即用最后一帧编一个关键帧（静止画面时 SCK 不出新帧）
        let sendKey: () -> Void = { [weak self] in
            guard let self else { return }
            self.q.async {
                self.lock.lock(); self.needKey = true; let pb = self.lastBuffer; self.lock.unlock()
                if let pb { self.submit(pb) }
            }
        }
        server.onClientReady = sendKey
        server.onKeyRequest = {
            print("接收端解码出错，重发关键帧")
            sendKey()
        }
        statTimer.schedule(deadline: .now() + 1, repeating: 1)
        statTimer.setEventHandler { [weak self] in self?.printStats() }
        statTimer.resume()
    }

    func start(display: SCDisplay, width: Int, height: Int, fps: Int) async throws {
        target = (display.displayID, width, height, fps)
        let filter = SCContentFilter(display: display, excludingWindows: [])
        let cfg = SCStreamConfiguration()
        cfg.width = width
        cfg.height = height
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(fps))
        cfg.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange // 直接给编码器 NV12，免转换
        cfg.colorMatrix = CGDisplayStream.yCbCrMatrix_ITU_R_709_2
        cfg.colorSpaceName = CGColorSpace.itur_709
        cfg.queueDepth = 4
        cfg.showsCursor = true
        cfg.scalesToFit = true
        let s = SCStream(filter: filter, configuration: cfg, delegate: self)
        try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: q)
        try await s.startCapture()
        stream = s
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sb.isValid,
              let att = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let raw = att.first?[.status] as? Int, SCFrameStatus(rawValue: raw) == .complete,
              let pb = CMSampleBufferGetImageBuffer(sb) else { return }
        lock.lock(); lastBuffer = pb; lock.unlock()
        submit(pb)
    }

    private func submit(_ pb: CVPixelBuffer) {
        guard server.hasClient else { return }
        lock.lock(); let force = needKey; lock.unlock()
        // 流水线（编码/网络/解码）满了就丢弃这个采集帧：在编码前丢，参考链不受影响；关键帧请求不丢
        // 注意 reserve 不能在持有 lock 时调用（网络线程的 ACK 回调也要拿 lock）
        guard server.reserve(force: force) else { lock.lock(); statDropped += 1; lock.unlock(); return }
        if force { lock.lock(); needKey = false; lock.unlock() }
        encoder.encode(pb, captureUs: nowUs(), forceKey: force)
    }

    private func printStats() {
        lock.lock()
        let dt = Double(nowUs() - statStart) / 1e6
        if statFrames > 0 || statDropped > 0 {
            let line = String(format: "发送 %5.1f fps | %6.1f Mbps | 编码 %.1f ms | →Win解码完 %.1f ms | →Win显示 %.1f ms (%.0f fps) | 丢帧 %d",
                              Double(statFrames) / dt, Double(statBytes) * 8 / dt / 1e6,
                              Double(statEncUs) / Double(max(statFrames, 1)) / 1000,
                              Double(statDecUs) / Double(max(statDec, 1)) / 1000,
                              Double(statShownUs) / Double(max(statShown, 1)) / 1000,
                              Double(statShown) / dt, statDropped)
            print(line)
        }
        statFrames = 0; statDropped = 0; statBytes = 0; statEncUs = 0; statStart = nowUs()
        statDec = 0; statDecUs = 0; statShown = 0; statShownUs = 0
        lock.unlock()
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        print("采集中断: \(error.localizedDescription)，自动重启采集")
        restart(after: 1)
    }

    /// 重启采集（采集被系统中断、系统/屏幕唤醒时调用）；失败则每秒重试，直到屏幕重新可用
    func restart(after delay: Double) {
        q.async {
            guard !self.restarting, let t = self.target else { return }
            self.restarting = true
            Task {
                try? await Task.sleep(nanoseconds: UInt64(delay * 1e9))
                try? await self.stream?.stopCapture()
                self.stream = nil
                var tries = 0
                while true {
                    self.beforeRestart?()
                    if let c = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true),
                       let d = c.displays.first(where: { $0.displayID == t.id }),
                       (try? await self.start(display: d, width: t.w, height: t.h, fps: t.fps)) != nil {
                        break
                    }
                    tries += 1
                    if tries == 1 { print("屏幕暂不可用，每秒重试…") }
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                }
                print("采集已恢复")
                self.q.async {
                    self.restarting = false
                    self.lock.lock(); self.needKey = true; self.lock.unlock() // 下一帧发关键帧
                }
            }
        }
    }
}

// MARK: - 虚拟屏（CGVirtualDisplay，macOS 未公开 API，声明见 CGVirtualDisplay.h）

/// 对象存活期间虚拟屏一直存在；对象释放或进程退出（包括关闭终端窗口）时系统自动移除
final class VirtualScreen {
    private let display: CGVirtualDisplay
    var displayID: CGDirectDisplayID { display.displayID }

    init(width: Int, height: Int, hidpi: Bool, refresh: Int) throws {
        let scale = hidpi ? 2 : 1
        let d = CGVirtualDisplayDescriptor()
        d.setDispatchQueue(DispatchQueue.main)
        d.name = "ScreenStream \(width)x\(height)\(hidpi ? " HiDPI" : "")"
        d.maxPixelsWide = UInt32(width * scale)
        d.maxPixelsHigh = UInt32(height * scale)
        // 按约 110 点/英寸 给出物理尺寸，系统据此决定默认缩放
        d.sizeInMillimeters = CGSize(width: Double(width) * 25.4 / 110, height: Double(height) * 25.4 / 110)
        d.vendorID = 0x5353
        d.productID = 0x0001
        // 同一分辨率用同一序列号，macOS 会记住它的排列位置；若同序列号的虚拟屏已存在（另一个 sender 在用）则换一个
        var created: CGVirtualDisplay?
        for k in 0..<4 where created == nil {
            d.serialNum = UInt32(width * 10000 + height + k * 100_000_000)
            created = CGVirtualDisplay(descriptor: d)
        }
        guard let vd = created else { throw err("创建虚拟屏失败") }
        display = vd

        let settings = CGVirtualDisplaySettings()
        settings.hiDPI = hidpi ? 1 : 0
        // 模式填逻辑尺寸；开启 hiDPI 后系统会自动提供 2 倍像素的 HiDPI 版本
        settings.modes = [CGVirtualDisplayMode(width: UInt(width), height: UInt(height), refreshRate: CGFloat(refresh))]
        guard vd.apply(settings) else { throw err("虚拟屏设置失败") }

        self.width = width; self.height = height; self.scale = scale
        // 新屏幕上线需要一点时间；上线后主动切到目标模式（系统默认选的不一定是 HiDPI 那个）
        guard let cur = ensureMode(tries: 40) else { throw err("虚拟屏没有切换到 \(width)x\(height)\(hidpi ? " HiDPI" : "")") }
        print("已创建虚拟屏: 看起来像 \(width)x\(height)，实际 \(cur.pixelWidth)x\(cur.pixelHeight) 像素 @\(Int(cur.refreshRate))Hz")
    }

    private var width = 0, height = 0, scale = 1

    /// 确保虚拟屏处于目标模式（创建时、以及休眠唤醒后系统可能把模式改掉时调用）
    @discardableResult
    func ensureMode(tries: Int = 10) -> CGDisplayMode? {
        let id = display.displayID
        let opts = [kCGDisplayShowDuplicateLowResolutionModes: true] as CFDictionary
        for _ in 0..<tries {
            if let cur = CGDisplayCopyDisplayMode(id), cur.width == width, cur.pixelWidth == width * scale { return cur }
            let modes = (CGDisplayCopyAllDisplayModes(id, opts) as? [CGDisplayMode]) ?? []
            if let m = modes.first(where: { $0.width == width && $0.height == height && $0.pixelWidth == width * scale }) {
                CGDisplaySetDisplayMode(id, m, nil)
            }
            usleep(100_000)
        }
        return nil
    }
}

// MARK: - 5K iMac 分块模式（--imac）
//
// M2 的 H.264 编码 5K 整帧约 35ms，跟不上 60fps；iMac 核显硬解 5K 只要约 7ms。所以：
//   - 画面切成 cols x rows 块，每块一路独立的 H.264，只编码有变化的块（SCK dirtyRects）→ 原生 5K、低延迟
//   - 变化的块太多、一帧编不完时，改发一帧缩小的整屏（motion 流），只更新变化的块；停下来后立刻用原生分辨率补清晰
//   - 鼠标不进视频，单独发位置和图案，由接收端叠加
//
// 协议 (little-endian): Hello "SSTT" u32 version(1) u32 width u32 height u32 cols u32 rows
//   包头 16 字节与普通模式相同: u32 payloadLen u32 flags u64 captureUs；flags: 1=关键帧 2=心跳(没有扩展头) 4=鼠标位置 8=鼠标图案 16=空包(该块本帧被编码器跳过)
//   扩展头 16 字节: 视频 u32 frameId, u16 streamId, u16 本帧包数, u32 motion 更新哪些块(掩码), u32 0
//                  鼠标位置 i32 x, i32 y, u32 可见, u32 0；鼠标图案 u32 w, u32 h, i32 hotX, i32 hotY（payload = 预乘 RGBA）
//   视频 payload: 关键帧先放 u32 参数集个数 + [u32 长度 + 内容]...，然后是 AVCC（4 字节长度前缀）
//   streamId = 块序号；cols*rows 和 cols*rows+1 是 motion 流的上半、下半。ACK 与普通模式相同

private func tiledPacket(flags: UInt32, ts: UInt64, ext: (UInt32, UInt32, UInt32, UInt32), payload: Int, fill: (UnsafeMutableRawPointer) -> Void) -> Data {
    var d = Data(count: 32 + payload)
    d.withUnsafeMutableBytes { b in
        b.storeBytes(of: UInt32(payload).littleEndian, toByteOffset: 0, as: UInt32.self)
        b.storeBytes(of: flags.littleEndian, toByteOffset: 4, as: UInt32.self)
        b.storeBytes(of: ts.littleEndian, toByteOffset: 8, as: UInt64.self)
        b.storeBytes(of: ext.0.littleEndian, toByteOffset: 16, as: UInt32.self)
        b.storeBytes(of: ext.1.littleEndian, toByteOffset: 20, as: UInt32.self)
        b.storeBytes(of: ext.2.littleEndian, toByteOffset: 24, as: UInt32.self)
        b.storeBytes(of: ext.3.littleEndian, toByteOffset: 28, as: UInt32.self)
        if payload > 0 { fill(b.baseAddress! + 32) }
    }
    return d
}

/// 一路 H.264（一个块，或 motion 整屏）
final class TileEncoder {
    let width: Int, height: Int
    let buffer: CVPixelBuffer       // 编码输入，GPU 拷贝进来；同一时刻只编一帧，所以一个就够
    let luma: MTLTexture, chroma: MTLTexture
    private let refs: [CVMetalTexture]
    private let session: VTCompressionSession
    var started = false             // 发过关键帧没有
    let fullMbps: Double            // 不限速时的码率
    private var mbps: Double

    init(width: Int, height: Int, fps: Int, mbps: Int, cache: CVMetalTextureCache) throws {
        self.width = width; self.height = height; fullMbps = Double(mbps); self.mbps = Double(mbps)
        var pb: CVPixelBuffer?
        CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                            [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary, kCVPixelBufferMetalCompatibilityKey: true] as CFDictionary, &pb)
        guard let pb else { throw err("创建编码缓冲失败") }
        for (k, v) in [(kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2),
                       (kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2),
                       (kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2)] {
            CVBufferSetAttachment(pb, k, v, .shouldPropagate)
        }
        buffer = pb
        guard let y = planeTexture(cache, pb, 0, write: true), let c = planeTexture(cache, pb, 1, write: true) else { throw err("创建编码纹理失败") }
        luma = y.0; chroma = c.0; refs = [y.1, c.1]

        var s: VTCompressionSession?
        let st = VTCompressionSessionCreate(allocator: nil, width: Int32(width), height: Int32(height), codecType: kCMVideoCodecType_H264,
            encoderSpecification: [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true] as CFDictionary,
            imageBufferAttributes: nil, compressedDataAllocator: nil, outputCallback: nil, refcon: nil, compressionSessionOut: &s)
        guard st == noErr, let s else { throw err("无法创建硬件编码器 \(width)x\(height) (\(st))") }
        let props: [CFString: Any] = [
            kVTCompressionPropertyKey_RealTime: true,
            kVTCompressionPropertyKey_AllowFrameReordering: false,
            kVTCompressionPropertyKey_ProfileLevel: kVTProfileLevel_H264_High_AutoLevel,
            kVTCompressionPropertyKey_AverageBitRate: mbps * 1_000_000,
            kVTCompressionPropertyKey_ExpectedFrameRate: fps,
            kVTCompressionPropertyKey_MaxKeyFrameInterval: fps * 36000,
            kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality: true,
            kVTCompressionPropertyKey_ColorPrimaries: kCVImageBufferColorPrimaries_ITU_R_709_2,
            kVTCompressionPropertyKey_TransferFunction: kCVImageBufferTransferFunction_ITU_R_709_2,
            kVTCompressionPropertyKey_YCbCrMatrix: kCVImageBufferYCbCrMatrix_ITU_R_709_2,
        ]
        for (k, v) in props { VTSessionSetProperty(s, key: k, value: v as CFTypeRef) }
        VTCompressionSessionPrepareToEncodeFrames(s)
        session = s
    }

    deinit { VTCompressionSessionInvalidate(session) }

    func setBitrate(_ m: Double) {
        guard abs(m - mbps) > mbps * 0.05 else { return }
        mbps = m
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: Int(m * 1_000_000) as CFNumber)
    }

    /// done 的参数：完整的包；nil = 这一帧被编码器丢弃或出错
    func encode(pts: CMTime, ts: UInt64, key: Bool, ext: (UInt32, UInt32, UInt32, UInt32), done: @escaping (Data?) -> Void) {
        let fp: CFDictionary? = key ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil
        let st = VTCompressionSessionEncodeFrame(session, imageBuffer: buffer, presentationTimeStamp: pts, duration: .invalid,
                                                 frameProperties: fp, infoFlagsOut: nil) { status, _, sb in
            guard status == noErr, let sb, let bb = CMSampleBufferGetDataBuffer(sb), let fmt = CMSampleBufferGetFormatDescription(sb) else { done(nil); return }
            var isKey = true
            if let att = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[CFString: Any]],
               let notSync = att.first?[kCMSampleAttachmentKey_NotSync] as? Bool { isKey = !notSync }
            var sets: [(UnsafePointer<UInt8>, Int)] = []
            if isKey {
                var count = 0
                CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, parameterSetIndex: 0, parameterSetPointerOut: nil,
                    parameterSetSizeOut: nil, parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil)
                for i in 0..<count {
                    var p: UnsafePointer<UInt8>?; var n = 0
                    CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, parameterSetIndex: i, parameterSetPointerOut: &p,
                        parameterSetSizeOut: &n, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
                    if let p { sets.append((p, n)) }
                }
            }
            let len = CMBlockBufferGetDataLength(bb)
            let head = isKey ? 4 + sets.reduce(0) { $0 + 4 + $1.1 } : 0
            done(tiledPacket(flags: isKey ? 1 : 0, ts: ts, ext: ext, payload: head + len) { p in
                var o = 0
                if isKey {
                    p.storeBytes(of: UInt32(sets.count).littleEndian, as: UInt32.self); o = 4
                    for (sp, n) in sets {
                        withUnsafeBytes(of: UInt32(n).littleEndian) { (p + o).copyMemory(from: $0.baseAddress!, byteCount: 4) }
                        (p + o + 4).copyMemory(from: sp, byteCount: n); o += 4 + n
                    }
                }
                CMBlockBufferCopyDataBytes(bb, atOffset: 0, dataLength: len, destination: p + o)
            })
        }
        if st != noErr { done(nil) }
    }
}

private func planeTexture(_ cache: CVMetalTextureCache, _ pb: CVPixelBuffer, _ plane: Int, write: Bool) -> (MTLTexture, CVMetalTexture)? {
    var t: CVMetalTexture?
    let usage: MTLTextureUsage = write ? [.shaderRead, .shaderWrite] : [.shaderRead]
    CVMetalTextureCacheCreateTextureFromImage(nil, cache, pb, [kCVMetalTextureUsage: usage.rawValue] as CFDictionary,
        plane == 0 ? .r8Unorm : .rg8Unorm, CVPixelBufferGetWidthOfPlane(pb, plane), CVPixelBufferGetHeightOfPlane(pb, plane), plane, &t)
    guard let t, let m = CVMetalTextureGetTexture(t) else { return nil }
    return (m, t)
}

final class TileStreamer: NSObject, SCStreamOutput, SCStreamDelegate {
    private let server: Server
    private let q = DispatchQueue(label: "tiles", qos: .userInteractive)   // 下面所有状态只在 q 上访问
    private let width: Int, height: Int, cols: Int, rows: Int, fps: Int
    private let tiles: [TileEncoder]
    private var motion: [TileEncoder]     // motion 分上下两半：编前半时后半在排队，前半已在传输/解码
    private let gpu: MTLCommandQueue, scaler: MPSImageBilinearScale
    private let cache: CVMetalTextureCache
    private let displayID: CGDirectDisplayID
    private var stream: SCStream?
    private var restarting = false, stopped = false
    var beforeRestart: (() -> Void)?

    private var latest: CVPixelBuffer?, latestTs: UInt64 = 0
    private var dirty: UInt32 = 0           // 有新内容、还没发出去的块
    private var stale: UInt32 = 0           // 接收端上显示的是 motion 低清内容、等着补清晰的块
    private var lastChange: [UInt64]
    private var encoding = false, needKey = true, wakeScheduled = false
    private var frameId: UInt32 = 0
    private var tileCostMs = 2.6            // 每块编码耗时（滑动平均），决定一帧最多编几块
    private let all: UInt32
    // 限速（Wi-Fi）：每发一帧就按上限算出下一帧最早能发的时刻；变化中的块均分码率，静止后再用高码率补清晰。
    // 编码器按时间戳间隔分配每帧大小，帧率一降每帧就变大、更慢；所以限速时时间戳固定按 1/60 秒递增，每帧大小按 wifiFps 算
    private let opt: Options
    private var wifiFps = 30.0              // 画面大幅变化时的目标帧率；内容简单、用不满码率时会更高
    private var capMax = 0.0, sentAt: [UInt64] = [], lat: [Double] = [], winBytes = 0, bad = 0, good = 0, needGood = 2
    private var motionBits: [Double] = [], gain = 1.0      // motion 帧实际大小；内容复杂时编码器会超预算，用 gain 压回去
    private var pts: UInt64 = 0
    private var cap = 0.0                   // Mbps，0 = 不限
    private var nextSend: UInt64 = 0, paceScheduled = false, frameBytes = 0

    // 统计
    private let statLock = NSLock()
    private var nCap = 0, nNative = 0, nMotion = 0, nTiles = 0, bytes = 0, encMs = 0.0, gpuMs = 0.0, rxMs = 0.0, dec: [Double] = [], shown: [Double] = []
    private var statStart = nowUs()
    private var timers: [DispatchSourceTimer] = []

    static func hello(width: Int, height: Int, opt: Options) throws -> Data {
        guard width % (opt.cols * 2) == 0, height % (opt.rows * 2) == 0 else { throw err("\(width)x\(height) 不能均分成 \(opt.cols)x\(opt.rows) 块") }
        var h = Data("SSTT".utf8)
        for v in [1, width, height, opt.cols, opt.rows] { h.appendLE(UInt32(v)) }
        return h
    }

    init(server: Server, displayID: CGDirectDisplayID, width: Int, height: Int, opt: Options) throws {
        let hello = try Self.hello(width: width, height: height, opt: opt)
        guard let dev = MTLCreateSystemDefaultDevice(), let gq = dev.makeCommandQueue() else { throw err("没有可用的 Metal 设备") }
        var c: CVMetalTextureCache?
        CVMetalTextureCacheCreate(nil, nil, dev, nil, &c)
        guard let cache = c else { throw err("创建纹理缓存失败") }
        self.server = server; self.displayID = displayID; self.width = width; self.height = height
        cols = opt.cols; rows = opt.rows; fps = opt.fps; self.opt = opt; gpu = gq; self.cache = cache
        scaler = MPSImageBilinearScale(device: dev)
        let n = opt.cols * opt.rows
        all = n == 32 ? .max : (1 << UInt32(n)) - 1
        lastChange = Array(repeating: 0, count: n)
        let tw = width / opt.cols, th = height / opt.rows
        tiles = try (0..<n).map { _ in try TileEncoder(width: tw, height: th, fps: opt.fps, mbps: max(20, 800 / n), cache: cache) }
        motion = try (0..<2).map { _ in try TileEncoder(width: opt.motionW, height: opt.motionH / 4 * 2, fps: opt.fps, mbps: opt.bitrateMbps / 2, cache: cache) }
        super.init()
        print("iMac 分块模式: \(width)x\(height) = \(cols)x\(rows) 块 \(tw)x\(th)，大面积变化时临时用 \(opt.motionW)x\(opt.motionH)")

        server.setHello(raw: hello)
        let resync = { [weak self] in
            guard let self else { return }
            self.q.async { self.needKey = true; self.dirty = self.all; self.motion.forEach { $0.started = false }; self.cursorSeed = -1; self.lastCursor = nil; self.updateLink(); self.kick() }
        }
        server.setHandlers { server in
            server.wifiExtraInFlight = 1
            server.onClientReady = resync
            server.onKeyRequest = { print("接收端解码出错，重发关键帧"); resync() }
            server.onAck = { [weak self] type, ts in
                guard let self else { return }
                let ms = Double(nowUs() &- ts) / 1000
                if ms < 10_000 { self.statLock.lock(); if type == 1 { self.dec.append(ms) } else { self.shown.append(ms) }; self.statLock.unlock() }
                if type == 1 {
                let t = nowUs()
                self.q.async { if !self.sentAt.isEmpty { self.lat.append(Double(t - self.sentAt.removeFirst()) / 1000) }; self.kick() }
            }
            }
            server.onDecodeUs = { [weak self] us in guard let self else { return }; self.statLock.lock(); self.rxMs += Double(us) / 1000; self.statLock.unlock() }
        }
        let st = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "stats"))
        st.schedule(deadline: .now() + 1, repeating: 1); st.setEventHandler { [weak self] in self?.printStats() }; st.resume()
        let ct = DispatchSource.makeTimerSource(flags: .strict, queue: DispatchQueue.main)
        ct.schedule(deadline: .now(), repeating: .milliseconds(4), leeway: .microseconds(200)); ct.setEventHandler { [weak self] in self?.pollCursor() }; ct.resume()
        let at = DispatchSource.makeTimerSource(queue: q)
        at.schedule(deadline: .now() + 1, repeating: 1); at.setEventHandler { [weak self] in self?.adapt() }; at.resume()
        timers = [st, ct, at]
        q.async { self.updateLink() }
    }

    private func updateLink() {
        guard !encoding else { q.asyncAfter(deadline: .now() + .milliseconds(5)) { self.updateLink() }; return }
        let link = server.linkMbps
        sentAt = []; lat = []; bad = 0; good = 0; needGood = 2
        guard server.viaWifi else {
            if cap > 0 { print("走网线：不限码率") }
            setCap(0); return
        }
        if opt.wifiMbps == 0 && link == 0 { return }        // 还在测速，测完会再调用
        capMax = opt.wifiMbps > 0 ? opt.wifiMbps * 0.95 : min(200, link * 0.7)      // 留余量给 Wi-Fi 波动
        if opt.wifiMbps == 0 { print(String(format: "Wi-Fi 测速：%.0f Mbps", link)) }
        setCap(capMax)
    }

    /// 按码率上限选大面积变化时的分辨率和帧率：先保证 1080p 以内流畅（每像素约 0.3 bit），
    /// 码率足够让更高分辨率也跑满 60fps（实测滚动文字每像素约 0.5 bit）时才提高分辨率。
    /// 静止画面始终补到原生分辨率
    private func setCap(_ c: Double) {
        guard !encoding else { q.asyncAfter(deadline: .now() + .milliseconds(3)) { self.setCap(c) }; return }
        var w = opt.motionW, h = opt.motionH
        if c > 0 {
            let aspect = Double(width) / Double(height)
            let hs = [1800, 1440, 1080, 900, 720, 540].filter { $0 <= opt.motionH && $0 <= height }
            func fps(_ h: Int) -> Double { min(60, c * 1e6 / (Double(h * h) * aspect * (h > 1080 ? 0.5 : 0.3))) }
            h = hs.first { fps($0) >= ($0 > 1080 ? 60 : 30) } ?? hs.last ?? opt.motionH
            w = Int((Double(h) * aspect).rounded()) & ~1
            wifiFps = max(20, fps(h))
        }
        gain = 1; motionBits = []
        let mbps = c > 0 ? frameShare(c, 2) : Double(opt.bitrateMbps / 2)
        if motion[0].width != w || motion[0].height * 2 != h {
            if let m = try? (0..<2).map({ _ in try TileEncoder(width: w, height: h / 4 * 2, fps: fps, mbps: max(1, Int(mbps)), cache: cache) }) { motion = m }
        } else { motion.forEach { $0.setBitrate(mbps) } }
        if c == 0 { tiles.forEach { $0.setBitrate($0.fullMbps) } }
        cap = c; nextSend = 0
        if c > 0 { print(String(format: "Wi-Fi 选档：总码率 ≤ %.0f Mbps，大面积变化时用 %dx%d、约 %.0f fps，静止后补到 %dx%d", c, w, h, wifiFps, width, height)) }
    }

    /// 每秒看一次：发出去的帧迟迟不到就降到实际传得动的速度，持续顺畅且快用满时再升。
    /// 测速可能正好碰上 Wi-Fi 低谷，所以它只是起点：超过它以后升得慢一些，但不封顶在那里
    private func adapt() {
        let l = lat.sorted(), used = Double(winBytes * 8) / 1e6, mb = motionBits
        lat = []; winBytes = 0; motionBits = []
        guard cap > 0 else { return }
        if mb.count >= 3 {
            let r = mb.reduce(0, +) / Double(mb.count) / (cap * 1e6 / wifiFps)
            let g = r > 1.1 ? max(0.25, gain / r) : r < 0.85 ? min(1, gain * 1.15) : gain
            if g != gain { gain = g; motion.forEach { $0.setBitrate(frameShare(cap, 2) * g) } }
        }
        guard opt.wifiMbps == 0, l.count >= 3 else { return }
        let mid = l[l.count / 2]
        bad = mid > 200 ? bad + 1 : 0
        good = mid < 80 && used > cap * 0.6 ? good + 1 : (mid > 120 ? 0 : good)
        if bad >= 2 && cap > 3 { bad = 0; good = 0; needGood = 4; setCap(max(3, min(cap * 0.7, max(used * 0.9, cap * 0.35)))) }
        else if good >= needGood && cap < 200 { good = 0; needGood = cap < capMax ? 2 : 3; setCap(min(200, cap * (cap < capMax ? 1.4 : 1.25))) }
    }

    /// n 路均分一帧的预算，换算成编码器按 60fps 时间戳理解的码率
    private func frameShare(_ c: Double, _ n: Int) -> Double { c * 60 / wifiFps / Double(max(1, n)) }

    private func charge(_ bytes: Int, from t: UInt64) {
        if cap > 0 { winBytes += bytes; nextSend = max(t, nextSend) + UInt64(Double(bytes * 8) / cap) }
    }

    func start(display: SCDisplay) async throws {
        let cfg = SCStreamConfiguration()
        cfg.width = width; cfg.height = height
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(fps * 2))   // 实际帧率由屏幕刷新率决定，留余量避免误丢帧
        cfg.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        cfg.colorMatrix = CGDisplayStream.yCbCrMatrix_ITU_R_709_2
        cfg.colorSpaceName = CGColorSpace.sRGB
        cfg.queueDepth = 6
        cfg.showsCursor = false
        let s = SCStream(filter: SCContentFilter(display: display, excludingWindows: []), configuration: cfg, delegate: self)
        try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: q)
        try await s.startCapture()
        stream = s
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sb.isValid,
              let info = (CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first,
              let raw = info[.status] as? Int, SCFrameStatus(rawValue: raw) == .complete,
              let pb = CMSampleBufferGetImageBuffer(sb) else { return }
        var m: UInt32 = 0
        if latest != nil, let rects = info[.dirtyRects] as? [CFDictionary] {
            for r in rects { if let r = CGRect(dictionaryRepresentation: r) { m |= mask(of: r) } }
        } else { m = all }
        latest = pb
        let t = nowUs()
        latestTs = t      // 不用 SCK 的 PTS：它是预计上屏时刻，比交付时刻还晚
        statLock.lock(); nCap += 1; statLock.unlock()
        for i in 0..<tiles.count where m & (1 << UInt32(i)) != 0 { lastChange[i] = t }
        dirty |= m
        kick()
    }

    private func mask(of r: CGRect) -> UInt32 {
        let tw = CGFloat(width / cols), th = CGFloat(height / rows)
        guard r.width > 0, r.height > 0 else { return 0 }
        let x0 = max(0, Int(r.minX / tw)), x1 = min(cols - 1, Int((r.maxX - 0.01) / tw))
        let y0 = max(0, Int(r.minY / th)), y1 = min(rows - 1, Int((r.maxY - 0.01) / th))
        guard x0 <= x1, y0 <= y1 else { return 0 }
        var m: UInt32 = 0
        for y in y0...y1 { for x in x0...x1 { m |= 1 << UInt32(y * cols + x) } }
        return m
    }

    /// 编码器空闲且流水线有空位时，把「最新」的画面发出去；忙的时候只累积变化区域，不排队
    private func kick() {
        guard !encoding, !stopped, let src = latest, server.hasClient else { return }
        let t = nowUs()
        var settled: UInt32 = 0
        for i in 0..<tiles.count where stale & (1 << UInt32(i)) != 0 && t &- lastChange[i] > 60_000 { settled |= 1 << UInt32(i) }
        settled &= ~dirty
        if dirty == 0 && settled == 0 {
            if stale != 0 && !wakeScheduled {
                wakeScheduled = true
                q.asyncAfter(deadline: .now() + .milliseconds(15)) { self.wakeScheduled = false; self.kick() }
            }
            return
        }
        if cap > 0 && t < nextSend {        // 码率用完了：到点再发，期间的变化先累积
            if !paceScheduled {
                paceScheduled = true
                q.asyncAfter(deadline: .now() + .microseconds(Int(nextSend - t))) { self.paceScheduled = false; self.kick() }
            }
            return
        }
        guard server.reserve(force: needKey) else { return }    // 满了：等 ACK 回来再触发

        let budget = max(1, Int(1000 / Double(fps) / tileCostMs))
        var native: UInt32 = 0, useMotion = false
        if needKey { native = all }
        else if dirty.nonzeroBitCount <= budget {
            native = dirty
            for i in 0..<tiles.count where settled & (1 << UInt32(i)) != 0 && native.nonzeroBitCount < budget { native |= 1 << UInt32(i) }
        } else { useMotion = true }
        let motionMask = useMotion ? dirty : 0
        if useMotion { stale |= dirty } else { stale &= ~native }
        if cap > 0 && needKey { tiles.forEach { $0.setBitrate($0.fullMbps) } }
        if cap > 0 && !useMotion && !needKey {
            let share = frameShare(cap, dirty.nonzeroBitCount)
            for (i, e) in tiles.enumerated() where native & (1 << UInt32(i)) != 0 {
                let moving = dirty & (1 << UInt32(i)) != 0
                e.setBitrate(moving ? min(share, e.fullMbps) : e.fullMbps)
                if moving { stale |= 1 << UInt32(i) }
            }
        }
        dirty = 0
        let key = needKey; needKey = false
        encoding = true
        let k0 = nowUs()
        if let last = server.takeProbeId() { frameId = last }
        frameId &+= 1
        let id = frameId, ts = latestTs

        if !useMotion {
            // 小块用 CPU 拷贝：比 GPU 快（GPU 从空闲唤醒就要 3ms 左右）
            let list = (0..<tiles.count).filter { native & (1 << UInt32($0)) != 0 }
            copyTiles(from: src, list)
            statLock.lock(); gpuMs += Double(nowUs() - k0) / 1000; statLock.unlock()
            encodeFrame(id: id, ts: ts, list: list, motionMask: 0, key: key)
            return
        }
        guard let y = planeTexture(cache, src, 0, write: false), let c = planeTexture(cache, src, 1, write: false),
              let cb = gpu.makeCommandBuffer() else { encoding = false; dirty |= motionMask; server.release(); return }
        for (k, e) in motion.enumerated() {
            let sx = Double(e.width) / Double(width), sy = Double(e.height * 2) / Double(height)
            var t = MPSScaleTransform(scaleX: sx, scaleY: sy, translateX: 0, translateY: -Double(k * e.height))
            var tc = MPSScaleTransform(scaleX: sx, scaleY: sy, translateX: 0, translateY: -Double(k * e.height / 2))
            withUnsafePointer(to: &t) { scaler.scaleTransform = $0; scaler.encode(commandBuffer: cb, sourceTexture: y.0, destinationTexture: e.luma) }
            withUnsafePointer(to: &tc) { scaler.scaleTransform = $0; scaler.encode(commandBuffer: cb, sourceTexture: c.0, destinationTexture: e.chroma) }
            scaler.scaleTransform = nil
        }
        cb.addCompletedHandler { [self] _ in
            withExtendedLifetime((src, y, c)) {}
            statLock.lock(); gpuMs += Double(nowUs() - k0) / 1000; statLock.unlock()
            q.async { self.encodeFrame(id: id, ts: ts, list: [self.tiles.count, self.tiles.count + 1], motionMask: motionMask, key: key) }
        }
        cb.commit()
    }

    private func copyTiles(from src: CVPixelBuffer, _ list: [Int]) {
        CVPixelBufferLockBaseAddress(src, .readOnly); defer { CVPixelBufferUnlockBaseAddress(src, .readOnly) }   // 这里会等系统把画面画完，约 3ms
        DispatchQueue.concurrentPerform(iterations: list.count) { n in
            let i = list[n], e = tiles[i], x0 = i % cols * e.width, y0 = i / cols * e.height
            CVPixelBufferLockBaseAddress(e.buffer, []); defer { CVPixelBufferUnlockBaseAddress(e.buffer, []) }
            for (plane, div) in [(0, 1), (1, 2)] {      // CbCr 交错存放：每行字节数与亮度相同，行数减半
                guard let s = CVPixelBufferGetBaseAddressOfPlane(src, plane), let d = CVPixelBufferGetBaseAddressOfPlane(e.buffer, plane) else { continue }
                let ss = CVPixelBufferGetBytesPerRowOfPlane(src, plane), ds = CVPixelBufferGetBytesPerRowOfPlane(e.buffer, plane)
                for r in 0..<e.height / div { memcpy(d + r * ds, s + (r + y0 / div) * ss + x0, e.width) }
            }
        }
    }

    private func encodeFrame(id: UInt32, ts: UInt64, list: [Int], motionMask: UInt32, key: Bool) {
        let t0 = nowUs()
        var left = list.count
        frameBytes = 0
        if cap > 0 { sentAt.append(t0); if sentAt.count > 64 { sentAt.removeFirst() } }
        pts = cap > 0 && pts > 0 ? pts + 16_667 : max(t0, pts + 1)
        for i in list {
            let e = i >= tiles.count ? motion[i - tiles.count] : tiles[i]
            let k = key || !e.started
            e.started = true
            let ext = (id, UInt32(i) | UInt32(list.count) << 16, motionMask, UInt32(0))
            e.encode(pts: CMTime(value: CMTimeValue(pts), timescale: 1_000_000), ts: ts, key: k, ext: ext) { [self] data in
                let pkt = data ?? tiledPacket(flags: 16, ts: ts, ext: ext, payload: 0) { _ in }
                server.send(pkt)
                q.async {
                    if data == nil { self.dirty |= i >= self.tiles.count ? motionMask : 1 << UInt32(i) }   // 没编出来，下次重发
                    left -= 1
                    self.frameBytes += pkt.count
                    self.statLock.lock(); self.bytes += pkt.count; self.statLock.unlock()
                    guard left == 0 else { return }
                    self.charge(self.frameBytes, from: t0)
                    if self.cap > 0 && motionMask != 0 { self.motionBits.append(Double(self.frameBytes * 8)) }
                    let ms = Double(nowUs() - t0) / 1000
                    if motionMask == 0 && !key { self.tileCostMs = min(8, max(1, self.tileCostMs * 0.95 + ms / Double(list.count) * 0.05)) }
                    self.statLock.lock()
                    self.encMs += ms
                    if motionMask != 0 { self.nMotion += 1 } else { self.nNative += 1; self.nTiles += list.count }
                    self.statLock.unlock()
                    self.encoding = false
                    self.kick()
                }
            }
        }
    }

    // MARK: 鼠标

    private var cursorSeed: Int32 = -1
    // Swift 里被标为不可用，但系统里仍在：应用隐藏鼠标时（全屏视频等）跟着隐藏
    private let cursorIsVisible: (@convention(c) () -> Int32)? = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGCursorIsVisible").map { unsafeBitCast($0, to: (@convention(c) () -> Int32).self) }
    private var lastCursor: (Int32, Int32, Bool)?

    private func pollCursor() {
        guard server.hasClient, let loc = CGEvent(source: nil)?.location else { return }
        let b = CGDisplayBounds(displayID)
        guard b.width > 0 else { return }
        let k = CGFloat(width) / b.width
        let inside = b.contains(loc)
        let x = Int32((loc.x - b.minX) * k), y = Int32((loc.y - b.minY) * k)
        let visible = inside && (cursorIsVisible?() ?? 1) != 0
        q.async { [self] in
            if let l = lastCursor, l == (x, y, visible) || (!l.2 && !visible) { return }
            lastCursor = (x, y, visible)
            server.send(tiledPacket(flags: 4, ts: nowUs(), ext: (UInt32(bitPattern: x), UInt32(bitPattern: y), visible ? 1 : 0, 0), payload: 0) { _ in })
        }
        guard inside else { return }
        let seed = CGSCurrentCursorSeed()
        guard q.sync(execute: { seed != cursorSeed }), let cur = NSCursor.currentSystem else { return }
        q.sync { cursorSeed = seed }
        let size = cur.image.size, w = Int((size.width * k).rounded()), h = Int((size.height * k).rounded())
        guard w > 0, h > 0, w <= 1024, h <= 1024 else { return }
        var px = [UInt8](repeating: 0, count: w * h * 4)
        guard let ctx = CGContext(data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
        ctx.interpolationQuality = .high
        var r = CGRect(x: 0, y: 0, width: w, height: h)
        guard let img = cur.image.cgImage(forProposedRect: &r, context: NSGraphicsContext(cgContext: ctx, flipped: false), hints: nil) else { return }
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
        let hot = (Int32(cur.hotSpot.x * k), Int32(cur.hotSpot.y * k))
        q.async { self.charge(px.count, from: nowUs()) }
        server.send(tiledPacket(flags: 8, ts: nowUs(), ext: (UInt32(w), UInt32(h), UInt32(bitPattern: hot.0), UInt32(bitPattern: hot.1)), payload: px.count) { p in
            px.withUnsafeBytes { p.copyMemory(from: $0.baseAddress!, byteCount: $0.count) }
        })
    }

    private func printStats() {
        statLock.lock(); defer { statLock.unlock() }
        let dt = Double(nowUs() - statStart) / 1e6, n = nNative + nMotion
        if n > 0 {
            dec.sort(); shown.sort()
            func pc(_ a: [Double], _ p: Double) -> Double { a.isEmpty ? 0 : a[min(a.count - 1, Int(Double(a.count) * p))] }
            print(String(format: "采集 %.0f 发送 %.0f fps（原生 %d 帧/平均 %.1f 块，运动 %d 帧）| %6.1f Mbps | 准备 %.1f + 编码 %.1f + iMac 解码 %.1f ms | 采集→解码完 %.1f | 采集→显示 中位 %.1f / p95 %.1f ms",
                         Double(nCap) / dt, Double(n) / dt, nNative, Double(nTiles) / Double(max(1, nNative)), nMotion, Double(bytes) * 8 / dt / 1e6,
                         gpuMs / Double(n), encMs / Double(n), rxMs / Double(max(1, dec.count)), pc(dec, 0.5), pc(shown, 0.5), pc(shown, 0.95)))
        }
        nCap = 0; nNative = 0; nMotion = 0; nTiles = 0; bytes = 0; encMs = 0; gpuMs = 0; rxMs = 0; dec = []; shown = []; statStart = nowUs()
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        if q.sync(execute: { stopped }) { return }
        print("采集中断: \(error.localizedDescription)，自动重启采集")
        restart(after: 1)
    }

    /// 永久停止（之后不能再用）
    func stop() async {
        server.setHandlers { $0.onClientReady = nil; $0.onKeyRequest = nil; $0.onAck = nil; $0.onDecodeUs = nil }
        let busy = q.sync { () -> Bool in stopped = true; latest = nil; return restarting }
        timers.forEach { $0.cancel() }
        beforeRestart = nil
        if !busy { try? await stream?.stopCapture(); stream = nil }     // 正在重启采集的话由 restart 收尾
    }

    /// 采集被系统中断、系统/屏幕唤醒时重启采集；失败则每秒重试
    func restart(after delay: Double) {
        q.async {
            guard !self.restarting, !self.stopped else { return }
            self.restarting = true
            Task {
                try? await Task.sleep(nanoseconds: UInt64(delay * 1e9))
                try? await self.stream?.stopCapture()
                self.stream = nil
                while !self.q.sync(execute: { self.stopped }) {
                    self.beforeRestart?()
                    if let c = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true),
                       let d = c.displays.first(where: { $0.displayID == self.displayID }), (try? await self.start(display: d)) != nil { break }
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                }
                if self.q.sync(execute: { self.stopped }) { try? await self.stream?.stopCapture(); self.stream = nil; return }
                print("采集已恢复")
                self.q.async { self.restarting = false; self.needKey = true; self.dirty = self.all; self.kick() }
            }
        }
    }
}

/// 创建虚拟屏，并等它出现在 ScreenCaptureKit 的屏幕列表里
func openVirtualScreen(_ opt: Options) async throws -> (VirtualScreen, SCDisplay) {
    let vs = try VirtualScreen(width: opt.virtualW, height: opt.virtualH, hidpi: opt.hidpi,
                               refresh: opt.refresh > 0 ? opt.refresh : max(opt.fps, 60))
    for _ in 0..<50 {
        let c = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        if let d = c.displays.first(where: { $0.displayID == vs.displayID }) { return (vs, d) }
        try await Task.sleep(nanoseconds: 100_000_000)
    }
    throw err("虚拟屏没有出现在可采集的屏幕列表里。实际像素可能超过了这台 Mac 的采集上限"
              + "（M2 实测：7680 宽不行，6400 宽可以），请关闭 HiDPI 或选更小的分辨率。")
}

/// iMac 模式：iMac 上的 ScreenStream 连上才创建虚拟屏，退出或断线后撤掉
final class OnDemandScreen {
    private let opt: Options
    private let q = DispatchQueue(label: "ondemand")        // 下面的状态只在 q 上访问
    private var server: Server?
    private var session: (vs: VirtualScreen, ts: TileStreamer)?
    private var present = false, busy = false, seq = 0, fails = 0

    init(_ opt: Options) throws {
        self.opt = opt
        let k = opt.hidpi ? 2 : 1
        let hello = try TileStreamer.hello(width: opt.virtualW * k, height: opt.virtualH * k, opt: opt)
        try q.sync {
            server = try Server(port: opt.port, maxInFlight: opt.maxInFlight, probeWifi: opt.wifiMbps == 0, hello: hello) { [weak self] on in self?.presence(on) }
        }
    }

    /// 上线立即处理；离线等 3 秒，短暂断线重连时不拆屏，免得窗口来回跳
    private func presence(_ on: Bool) {
        q.async { [self] in
            present = on; seq += 1
            let n = seq
            q.asyncAfter(deadline: .now() + (on ? 0 : 3)) { if n == self.seq { self.reconcile() } }
        }
    }

    private func reconcile() {
        guard !busy, let server, present != (session != nil) else { return }
        busy = true
        if session != nil {
            Task {
                await self.close()
                print("iMac 已断开，撤掉虚拟屏，继续待命")
                self.finish()
            }
            return
        }
        Task {
            do {
                let (vs, d) = try await openVirtualScreen(opt)
                let k = opt.hidpi ? 2 : 1
                let ts = try TileStreamer(server: server, displayID: vs.displayID, width: opt.virtualW * k, height: opt.virtualH * k, opt: opt)
                ts.beforeRestart = { [weak vs] in vs?.ensureMode() }
                do { try await ts.start(display: d) } catch { await ts.stop(); throw error }
                q.sync { session = (vs, ts); fails = 0 }
                finish()
            } catch {
                let wait = q.sync { fails += 1; return min(60, 3 << min(fails - 1, 5)) }      // 逐次拉长，免得屏幕反复闪
                print("创建扩展屏失败: \(error.localizedDescription)，\(wait) 秒后重试")
                finish(after: Double(wait))
            }
        }
    }

    /// 停止采集并等编码器和虚拟屏真正释放：硬件编码器路数有限，新旧两套同时存在会创建失败
    private func close() async {
        var old = q.sync { () -> (vs: VirtualScreen, ts: TileStreamer)? in defer { session = nil }; return session }
        weak var ts = old?.ts
        weak var vs = old?.vs
        await old?.ts.stop()
        old = nil
        for _ in 0..<60 where ts != nil || vs != nil { try? await Task.sleep(nanoseconds: 50_000_000) }
        if ts != nil || vs != nil { print("警告：旧的扩展屏没有完全释放") }
    }

    private func finish(after delay: Double = 0) {
        q.asyncAfter(deadline: .now() + delay) { self.busy = false; self.reconcile() }
    }

    func restartCapture() { q.async { self.session?.ts.restart(after: 2) } }
}

func err(_ msg: String) -> NSError { NSError(domain: "ScreenStream", code: 1, userInfo: [NSLocalizedDescriptionKey: msg]) }

// MARK: - main

setlinebuf(stdout)
var opt = Options.parse()
if opt.imac { _ = NSApplication.shared }   // NSCursor.currentSystem 需要窗口服务连接
var capturer: Capturer?
var tileStreamer: TileStreamer?
var virtualScreen: VirtualScreen?
var onDemand: OnDemandScreen?
var signalSources: [DispatchSourceSignal] = []

Task {
    do {
        if opt.imac && opt.virtualW > 0 {
            _ = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)     // 没有屏幕录制权限就现在报错
            let od = try OnDemandScreen(opt)
            onDemand = od
            for name in [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification] {
                NSWorkspace.shared.notificationCenter.addObserver(forName: name, object: nil, queue: nil) { _ in od.restartCapture() }
            }
            print("待命中（TCP \(opt.port)）：在 iMac 上打开 ScreenStream 就会创建 \(opt.virtualW)x\(opt.virtualH) 扩展屏，退出后自动撤掉")
            return
        }
        if opt.virtualW > 0 {
            let (vs, _) = try await openVirtualScreen(opt)
            virtualScreen = vs
            opt.display = Int(vs.displayID)
        }
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let displays = content.displays
        for (i, d) in displays.enumerated() where opt.virtualW == 0 {
            let mode = CGDisplayCopyDisplayMode(d.displayID)
            let name = NSScreen.screens.first {
                ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == d.displayID
            }?.localizedName ?? "显示器"
            let pw = mode?.pixelWidth ?? 0, ph = mode?.pixelHeight ?? 0
            print("[\(i)] \(name) — \(pw)x\(ph) 像素\(pw > d.width ? " (HiDPI)" : "") — display \(d.displayID)")
        }
        if opt.display < 0 { exit(0) }
        // --display 既可以是方括号里的序号，也可以是 display 后面的 ID（虚拟屏只按 ID 匹配）
        let byIndex = opt.virtualW == 0 && opt.display < displays.count ? displays[opt.display] : nil
        let byID = displays.first { $0.displayID == CGDirectDisplayID(opt.display) }
        guard let d = byIndex ?? byID else { print("没有显示器 \(opt.display)，请用方括号里的序号"); exit(1) }
        let mode = CGDisplayCopyDisplayMode(d.displayID)
        // HiDPI: 取 backing 像素分辨率而不是点分辨率
        var w = opt.width > 0 ? opt.width : (mode?.pixelWidth ?? d.width * 2)
        var h = opt.height > 0 ? opt.height : (mode?.pixelHeight ?? d.height * 2)
        // 超过 4K 像素数就等比缩到 4K 以内：M2 编码 5K 每帧约 21ms，跟不上 60fps
        let maxPixels = 3840.0 * 2160.0
        if opt.width == 0 && !opt.noCap && Double(w * h) > maxPixels * 1.01 {
            let k = (maxPixels / Double(w * h)).squareRoot()
            w = Int(Double(w) * k); h = Int(Double(h) * k)
            print("分辨率超过 4K，缩放到 \(w & ~1)x\(h & ~1) 编码（用 --no-cap 关闭）")
        }
        w &= ~1; h &= ~1

        let server = try Server(port: opt.port, maxInFlight: opt.maxInFlight, probeWifi: opt.imac && opt.wifiMbps == 0)
        if opt.imac {
            let ts = try TileStreamer(server: server, displayID: d.displayID, width: w, height: h, opt: opt)
            try await ts.start(display: d)
            tileStreamer = ts
            for name in [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification] {
                NSWorkspace.shared.notificationCenter.addObserver(forName: name, object: nil, queue: nil) { _ in print("已唤醒，重启采集"); ts.restart(after: 2) }
            }
            print("监听 TCP \(opt.port)，等待 iMac 连接…")
            return
        }
        server.setHello(codecHEVC: opt.hevc, width: w, height: h)
        let enc = try Encoder(width: w, height: h, fps: opt.fps, bitrateMbps: opt.bitrateMbps, linkMbps: opt.linkMbps, hevc: opt.hevc, lowLatencyRC: opt.lowLatencyRC)
        let cap = Capturer(encoder: enc, server: server)
        try await cap.start(display: d, width: w, height: h, fps: opt.fps)
        capturer = cap
        if let vs = virtualScreen { cap.beforeRestart = { vs.ensureMode() } }
        // 系统或屏幕唤醒后主动重启采集（唤醒后旧的采集流经常不再出帧）
        let wsnc = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification] {
            wsnc.addObserver(forName: name, object: nil, queue: nil) { n in
                print(n.name == NSWorkspace.didWakeNotification ? "系统已唤醒，重启采集" : "屏幕已唤醒，重启采集")
                cap.restart(after: 2)
            }
        }
        // kill -USR1 <pid> 也可以手动重启采集
        signal(SIGUSR1, SIG_IGN)
        let usr1 = DispatchSource.makeSignalSource(signal: SIGUSR1)
        usr1.setEventHandler { print("收到 SIGUSR1，重启采集"); cap.restart(after: 0) }
        usr1.resume()
        signalSources.append(usr1)
        print("\(virtualScreen != nil ? "采集虚拟屏" : "采集显示器 [\(opt.display)]") \(w)x\(h)，监听 TCP \(opt.port)，等待 Windows 端连接…")
    } catch {
        print("启动失败: \(error.localizedDescription)")
        if !error.localizedDescription.contains("虚拟屏") {
            print("如果是权限问题：系统设置 → 隐私与安全性 → 屏幕录制，允许当前终端，然后重启终端。")
        }
        exit(1)
    }
}

RunLoop.main.run()
