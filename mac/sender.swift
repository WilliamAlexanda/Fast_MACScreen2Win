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

    static func parse() -> Options {
        var o = Options()
        var it = CommandLine.arguments.dropFirst().makeIterator()
        while let a = it.next() {
            func next() -> String { it.next() ?? "" }
            switch a {
            case "--port": o.port = UInt16(next()) ?? o.port
            case "--display": o.display = Int(next()) ?? 0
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
                """)
                exit(a == "-h" || a == "--help" ? 0 : 1)
            }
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
    private var hello = Data()
    var onClientReady: (() -> Void)?
    var onKeyRequest: (() -> Void)?
    let maxInFlight: Int

    init(port: UInt16, maxInFlight: Int) throws {
        self.maxInFlight = maxInFlight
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
            return
        }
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

    private func accept(_ c: NWConnection) {
        conn?.cancel()
        conn = c
        outstanding = 0
        lastAck = nowUs()
        lastRx = nowUs()
        lastTx = nowUs()
        c.stateUpdateHandler = { [weak self, weak c] st in
            guard let self, let c else { return }
            switch st {
            case .ready:
                print("客户端已连接: \(c.endpoint)")
                self.setKeepAwake(true)
                c.send(content: self.hello, completion: .idempotent)
                self.readAcks(c)
                self.onClientReady?()
            case .failed, .cancelled:
                if self.conn === c { self.conn = nil; print("客户端断开") }
                if self.conn == nil { self.setKeepAwake(false) }
            default: break
            }
        }
        c.start(queue: queue)
    }

    private func readAcks(_ c: NWConnection) {
        c.receive(minimumIncompleteLength: 16, maximumLength: 16) { [weak self] data, _, done, err in
            guard let self, self.conn === c else { return }
            if let d = data, d.count == 16 {
                self.lastRx = nowUs()
                let type = d.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 0, as: UInt32.self).littleEndian }
                let ts = d.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 8, as: UInt64.self).littleEndian }
                switch type {
                case 1:
                    self.outstanding = max(0, self.outstanding - 1); self.lastAck = nowUs()
                    self.onAck?(type, ts)
                case 2: self.onAck?(type, ts)
                case 3: self.onKeyRequest?()
                default: break // 4 = 心跳
                }
            }
            if !done && err == nil { self.readAcks(c) }
        }
    }

    /// 流水线有空位就占一个位置；force=true（关键帧）时无条件占位
    func reserve(force: Bool) -> Bool {
        queue.sync {
            guard conn != nil else { return false }
            // 1 秒没有 ACK（比如丢了一个），重置计数，避免永久卡死
            if outstanding > 0 && nowUs() - lastAck > 1_000_000 { outstanding = 0; lastAck = nowUs() }
            guard force || outstanding < maxInFlight else { return false }
            outstanding += 1
            return true
        }
    }

    /// 编码失败时归还位置
    func release() { queue.async { self.outstanding = max(0, self.outstanding - 1) } }
    var hasClient: Bool { queue.sync { conn != nil } }

    func send(_ data: Data) {
        queue.async {
            guard let c = self.conn else { return }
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

/// 进程存活期间虚拟屏一直存在；进程退出（包括关闭终端窗口）时系统自动移除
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

func err(_ msg: String) -> NSError { NSError(domain: "ScreenStream", code: 1, userInfo: [NSLocalizedDescriptionKey: msg]) }

// MARK: - main

setlinebuf(stdout)
var opt = Options.parse()
var capturer: Capturer?
var virtualScreen: VirtualScreen?
var signalSources: [DispatchSourceSignal] = []

Task {
    do {
        if opt.virtualW > 0 {
            let vs = try VirtualScreen(width: opt.virtualW, height: opt.virtualH, hidpi: opt.hidpi,
                                       refresh: opt.refresh > 0 ? opt.refresh : max(opt.fps, 60))
            virtualScreen = vs
            // 等它出现在 ScreenCaptureKit 的屏幕列表里，然后按 ID 选中
            var found: Int?
            for _ in 0..<50 {
                let c = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                if let i = c.displays.firstIndex(where: { $0.displayID == vs.displayID }) { found = i; break }
                try await Task.sleep(nanoseconds: 100_000_000)
            }
            guard found != nil else {
                throw err("虚拟屏没有出现在可采集的屏幕列表里。实际像素可能超过了这台 Mac 的采集上限"
                          + "（M2 实测：7680 宽不行，6400 宽可以），请关闭 HiDPI 或选更小的分辨率。")
            }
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

        let server = try Server(port: opt.port, maxInFlight: opt.maxInFlight)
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
