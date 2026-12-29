// ScreenStream 5K iMac 接收端（macOS 11+，Intel）
// TCP -> VideoToolbox 硬解（系统自动用核显 Quick Sync）-> 独显 Metal 合成 -> 全屏显示
//
// 协议见 mac/sender.swift 的「5K iMac 分块模式」。
// 用法: receiver [Mac 的 IP] [--port 9999] [--windowed] [--margin 毫秒]
// 按键: D = 切换 直通/合成 显示模式（会记住），Esc 或 ⌘Q = 退出
//
// 显示模式（iMac15,1 上实测）:
//   直通: 全屏画面绕过系统合成器，提交后约 3ms 翻屏。由我们自己掐准在屏幕回扫的间隙翻，延迟最低
//   合成: 经过系统合成器，保证不撕裂，但会多出最多约一帧延迟
//   （系统的垂直同步 displaySyncEnabled 必须提前整整一帧提交，所以两种模式都不用它）

import AppKit
import CoreVideo
import IOSurface
import Metal
import QuartzCore
import VideoToolbox

setlinebuf(stdout)
func log(_ s: String) { print(s) }

var host = "192.168.234.2", port: UInt16 = 9999, windowed = false
var marginArg: Double?  // 每次刷新前多久提交画面；默认按显示模式选
var direct = UserDefaults.standard.object(forKey: "direct") as? Bool ?? true
var marginMs: Double { marginArg ?? (direct && !windowed ? 2.6 : 4) }
do {
    var it = CommandLine.arguments.dropFirst().makeIterator()
    while let a = it.next() {
        switch a {
        case "--port": port = UInt16(it.next() ?? "") ?? port
        case "--windowed": windowed = true
        case "--margin": marginArg = Double(it.next() ?? "")
        default: if !a.hasPrefix("-") { host = a }
        }
    }
}

struct Packet {
    var flags: UInt32, ts: UInt64, ext: (UInt32, UInt32, UInt32, UInt32)
    var data: UnsafeMutableRawPointer?, len: Int
    var t0 = 0.0        // 收完这个包的时刻
}

// MARK: - 渲染

final class Renderer {
    static let shader = """
    #include <metal_stdlib>
    using namespace metal;
    struct V { float4 pos [[position]]; float2 uv; };
    vertex V rectVertex(uint id [[vertex_id]], constant float4 &r [[buffer(0)]]) {   // r = NDC 的 x0 y0 x1 y1（y 向上）
        float2 c = float2(id & 1, id >> 1);
        V o; o.pos = float4(mix(r.x, r.z, c.x), mix(r.y, r.w, c.y), 0, 1); o.uv = c; return o;
    }
    static float3 rgb709(float y, float2 c) {
        y = (y - 16.0/255) * (255.0/219); c = (c - 128.0/255) * (255.0/224);
        return saturate(float3(y + 1.5748*c.y, y - 0.1873*c.x - 0.4681*c.y, y + 1.8556*c.x));
    }
    // 原生块：亮度 1:1 取点；色度双线性
    fragment float4 tile(V i [[stage_in]], texture2d<float> ty [[texture(0)]], texture2d<float> tc [[texture(1)]]) {
        constexpr sampler n(filter::nearest), l(filter::linear, address::clamp_to_edge);
        return float4(rgb709(ty.sample(n, i.uv).r, tc.sample(l, i.uv).rg), 1);
    }
    // motion 整屏放大：亮度 Catmull-Rom（9 次双线性），比双线性清晰
    fragment float4 motion(V i [[stage_in]], texture2d<float> ty [[texture(0)]], texture2d<float> tc [[texture(1)]]) {
        constexpr sampler l(filter::linear, address::clamp_to_edge);
        float2 sz = float2(ty.get_width(), ty.get_height()), p = i.uv * sz, c = floor(p - 0.5) + 0.5, f = p - c;
        float2 w0 = f*(-0.5 + f*(1.0 - 0.5*f)), w1 = 1.0 + f*f*(-2.5 + 1.5*f), w2 = f*(0.5 + f*(2.0 - 1.5*f)), w3 = f*f*(-0.5 + 0.5*f);
        float2 w12 = w1 + w2, a = (c - 1)/sz, b = (c + w2/w12)/sz, d = (c + 2)/sz;
        float y = ty.sample(l, float2(a.x,a.y)).r*w0.x*w0.y + ty.sample(l, float2(b.x,a.y)).r*w12.x*w0.y + ty.sample(l, float2(d.x,a.y)).r*w3.x*w0.y
                + ty.sample(l, float2(a.x,b.y)).r*w0.x*w12.y + ty.sample(l, float2(b.x,b.y)).r*w12.x*w12.y + ty.sample(l, float2(d.x,b.y)).r*w3.x*w12.y
                + ty.sample(l, float2(a.x,d.y)).r*w0.x*w3.y + ty.sample(l, float2(b.x,d.y)).r*w12.x*w3.y + ty.sample(l, float2(d.x,d.y)).r*w3.x*w3.y;
        return float4(rgb709(y, tc.sample(l, i.uv).rg), 1);
    }
    // 画面小于 5K 时（例如「看起来像 1080p」= 4K 像素）放大到面板分辨率：Catmull-Rom，比双线性锐利
    fragment float4 upscale(V i [[stage_in]], texture2d<float> t [[texture(0)]]) {
        constexpr sampler l(filter::linear, address::clamp_to_edge);
        float2 sz = float2(t.get_width(), t.get_height()), p = i.uv * sz, c = floor(p - 0.5) + 0.5, f = p - c;
        float2 w0 = f*(-0.5 + f*(1.0 - 0.5*f)), w1 = 1.0 + f*f*(-2.5 + 1.5*f), w2 = f*(0.5 + f*(2.0 - 1.5*f)), w3 = f*f*(-0.5 + 0.5*f);
        float2 w12 = w1 + w2, a = (c - 1)/sz, b = (c + w2/w12)/sz, d = (c + 2)/sz;
        float3 r = t.sample(l, float2(a.x,a.y)).rgb*w0.x*w0.y + t.sample(l, float2(b.x,a.y)).rgb*w12.x*w0.y + t.sample(l, float2(d.x,a.y)).rgb*w3.x*w0.y
                 + t.sample(l, float2(a.x,b.y)).rgb*w0.x*w12.y + t.sample(l, float2(b.x,b.y)).rgb*w12.x*w12.y + t.sample(l, float2(d.x,b.y)).rgb*w3.x*w12.y
                 + t.sample(l, float2(a.x,d.y)).rgb*w0.x*w3.y + t.sample(l, float2(b.x,d.y)).rgb*w12.x*w3.y + t.sample(l, float2(d.x,d.y)).rgb*w3.x*w3.y;
        return float4(saturate(r), 1);
    }
    fragment float4 copy(V i [[stage_in]], texture2d<float> t [[texture(0)]]) {
        constexpr sampler l(filter::linear, address::clamp_to_edge); return t.sample(l, i.uv);
    }
    """
    let device: MTLDevice, queue: MTLCommandQueue, layer: CAMetalLayer
    private let cache: CVMetalTextureCache
    private let pTile, pMotion, pUpscale, pCopy, pCursor: MTLRenderPipelineState
    private let lock = NSLock()             // 保护下面的状态
    private var canvas: MTLTexture?, cols = 1, rows = 1
    private var scaled: MTLTexture?         // 画面尺寸与面板不同时，放大好的成品；在收到内容时就算好，不占用上屏前的时间
    private var cursorTex: MTLTexture?, cursor = (x: 0, y: 0, visible: false), hot = (x: 0, y: 0)
    private var needsPresent = false, pendingTs: UInt64 = 0
    private var queued = 0, skipped = 0, lastSubmit = 0.0     // 已提交还没上屏的帧数
    var onShown: ((UInt64) -> Void)?
    private var lates: [Double] = []        // 实际上屏时刻 - 目标刷新时刻
    private let statLock = NSLock()
    private var lastSurf: IOSurface?
    private let flipQ = DispatchQueue(label: "flip", qos: .userInteractive)
    func takeStats() -> [Double] { statLock.lock(); defer { lates = []; statLock.unlock() }; return lates.sorted() }

    init(device: MTLDevice, layer: CAMetalLayer) {
        self.device = device; self.layer = layer
        queue = device.makeCommandQueue()!
        var c: CVMetalTextureCache?; CVMetalTextureCacheCreate(nil, nil, device, nil, &c); cache = c!
        let lib = try! device.makeLibrary(source: Renderer.shader, options: nil)
        func pipe(_ f: String, blend: Bool = false) -> MTLRenderPipelineState {
            let d = MTLRenderPipelineDescriptor()
            d.vertexFunction = lib.makeFunction(name: "rectVertex"); d.fragmentFunction = lib.makeFunction(name: f)
            let a = d.colorAttachments[0]!
            a.pixelFormat = .bgra8Unorm
            if blend {
                a.isBlendingEnabled = true
                a.sourceRGBBlendFactor = .one; a.sourceAlphaBlendFactor = .one
                a.destinationRGBBlendFactor = .oneMinusSourceAlpha; a.destinationAlphaBlendFactor = .oneMinusSourceAlpha
            }
            return try! device.makeRenderPipelineState(descriptor: d)
        }
        pTile = pipe("tile"); pMotion = pipe("motion"); pUpscale = pipe("upscale"); pCopy = pipe("copy"); pCursor = pipe("copy", blend: true)
    }

    func configure(width: Int, height: Int, cols: Int, rows: Int) {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)
        d.usage = [.renderTarget, .shaderRead]; d.storageMode = .private
        let out = layer.drawableSize
        let o = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: Int(out.width), height: Int(out.height), mipmapped: false)
        o.usage = [.renderTarget, .shaderRead]; o.storageMode = .private
        let sc = (o.width, o.height) == (width, height) ? nil : device.makeTexture(descriptor: o)
        if sc != nil { log("画面 \(width)x\(height) 放大到 \(o.width)x\(o.height)") }
        lock.lock(); scaled = sc; canvas = device.makeTexture(descriptor: d); self.cols = cols; self.rows = rows; cursorTex = nil; cursor.visible = false; lock.unlock()
    }

    private func planes(_ pb: CVPixelBuffer) -> (MTLTexture, MTLTexture, [CVMetalTexture])? {
        var y: CVMetalTexture?, c: CVMetalTexture?
        CVMetalTextureCacheCreateTextureFromImage(nil, cache, pb, nil, .r8Unorm, CVPixelBufferGetWidthOfPlane(pb, 0), CVPixelBufferGetHeightOfPlane(pb, 0), 0, &y)
        CVMetalTextureCacheCreateTextureFromImage(nil, cache, pb, nil, .rg8Unorm, CVPixelBufferGetWidthOfPlane(pb, 1), CVPixelBufferGetHeightOfPlane(pb, 1), 1, &c)
        guard let y = y, let c = c, let ty = CVMetalTextureGetTexture(y), let tc = CVMetalTextureGetTexture(c) else { return nil }
        return (ty, tc, [y, c])
    }

    /// 把一帧里的所有块画进 5K 画布（同一帧的块一起更新，不会撕裂）
    func composite(_ parts: [(stream: Int, mask: UInt32, pb: CVPixelBuffer)], ts: UInt64) {
        lock.lock(); defer { lock.unlock() }
        guard let canvas = canvas, let cb = queue.makeCommandBuffer() else { return }
        let rp = MTLRenderPassDescriptor()
        rp.colorAttachments[0].texture = canvas; rp.colorAttachments[0].loadAction = .load; rp.colorAttachments[0].storeAction = .store
        guard let e = cb.makeRenderCommandEncoder(descriptor: rp) else { return }
        var keep: [Any] = []
        let tw = canvas.width / cols, th = canvas.height / rows
        var full = SIMD4<Float>(-1, 1, 1, -1)
        for p in parts {
            guard let (y, c, refs) = planes(p.pb) else { log("无法为解码画面创建纹理"); continue }
            keep.append((p.pb, refs))
            e.setFragmentTexture(y, index: 0); e.setFragmentTexture(c, index: 1)
            e.setVertexBytes(&full, length: 16, index: 0)
            func region(_ i: Int) -> (Int, Int) { (i % cols * tw, i / cols * th) }
            if p.stream < cols * rows {
                let (x0, y0) = region(p.stream)
                e.setRenderPipelineState(pTile)
                e.setScissorRect(MTLScissorRect(x: x0, y: y0, width: tw, height: th))
                e.setViewport(MTLViewport(originX: Double(x0), originY: Double(y0), width: Double(tw), height: Double(th), znear: 0, zfar: 1))
                e.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
            } else {
                e.setRenderPipelineState(pMotion)
                // motion 分上下两半，各自放大到半屏
                let half = canvas.height / 2, top = (p.stream - cols * rows) * half
                e.setViewport(MTLViewport(originX: 0, originY: Double(top), width: Double(canvas.width), height: Double(half), znear: 0, zfar: 1))
                for i in 0..<cols * rows where p.mask & (1 << UInt32(i)) != 0 {
                    let (x0, y0) = region(i), a = max(y0, top), b = min(y0 + th, top + half)
                    guard b > a else { continue }
                    e.setScissorRect(MTLScissorRect(x: x0, y: a, width: tw, height: b - a))
                    e.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
                }
            }
        }
        e.endEncoding()
        if let sc = scaled {
            // 只重新放大变化的块（外扩 4 像素，覆盖滤波范围）
            var mask: UInt32 = 0
            for p in parts { mask |= p.stream < cols * rows ? 1 << UInt32(p.stream) : p.mask }
            let sp = MTLRenderPassDescriptor()
            sp.colorAttachments[0].texture = sc; sp.colorAttachments[0].loadAction = .load; sp.colorAttachments[0].storeAction = .store
            if let e = cb.makeRenderCommandEncoder(descriptor: sp) {
                e.setRenderPipelineState(pUpscale); e.setFragmentTexture(canvas, index: 0); e.setVertexBytes(&full, length: 16, index: 0)
                let kx = Double(sc.width) / Double(canvas.width), ky = Double(sc.height) / Double(canvas.height)
                for i in 0..<cols * rows where mask & (1 << UInt32(i)) != 0 {
                    let x0 = max(0, Int(Double(i % cols * tw) * kx) - 4), y0 = max(0, Int(Double(i / cols * th) * ky) - 4)
                    let x1 = min(sc.width, Int(Double((i % cols + 1) * tw) * kx) + 5), y1 = min(sc.height, Int(Double((i / cols + 1) * th) * ky) + 5)
                    e.setScissorRect(MTLScissorRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0))
                    e.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
                }
                e.endEncoding()
            }
        }
        cb.addCompletedHandler { _ in withExtendedLifetime(keep) {} }
        cb.commit()
        needsPresent = true; pendingTs = ts
    }

    func setCursor(x: Int, y: Int, visible: Bool) {
        lock.lock(); cursor = (x, y, visible); needsPresent = true; lock.unlock()
    }

    func setCursorImage(_ p: UnsafeRawPointer, w: Int, h: Int, hotX: Int, hotY: Int) {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: w, height: h, mipmapped: false)
        guard let t = device.makeTexture(descriptor: d) else { return }
        t.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: p, bytesPerRow: w * 4)
        lock.lock(); cursorTex = t; hot = (hotX, hotY); needsPresent = true; lock.unlock()
    }

    private func shown(at t: CFTimeInterval, deadline: CFTimeInterval, ts: UInt64) {
        statLock.lock(); lates.append((t - deadline) * 1000); statLock.unlock()
        if ts != 0 { onShown?(ts) }
    }

    /// image = 要显示的成品；canvas 只用来确定鼠标坐标的比例
    private func draw(_ e: MTLRenderCommandEncoder, _ image: MTLTexture, _ canvas: MTLTexture, _ cur: (x: Int, y: Int, visible: Bool), _ ct: MTLTexture?, _ hot: (x: Int, y: Int)) {
        var full = SIMD4<Float>(-1, 1, 1, -1)
        e.setRenderPipelineState(pCopy); e.setFragmentTexture(image, index: 0); e.setVertexBytes(&full, length: 16, index: 0)
        e.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        if cur.visible, let t = ct {
            let W = Float(canvas.width), H = Float(canvas.height)
            let x0 = Float(cur.x - hot.x), y0 = Float(cur.y - hot.y)
            var r = SIMD4<Float>(x0 / W * 2 - 1, 1 - y0 / H * 2, (x0 + Float(t.width)) / W * 2 - 1, 1 - (y0 + Float(t.height)) / H * 2)
            e.setRenderPipelineState(pCursor); e.setFragmentTexture(t, index: 0); e.setVertexBytes(&r, length: 16, index: 0)
            e.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        }
    }

    /// 调试：kill -USR1 <pid> 把当前画面（5K，含鼠标）存成 /tmp/screenstream.png
    func dump(to path: String) {
        lock.lock(); let src = canvas, image = scaled ?? canvas, cur = cursor, ct = cursorTex, hot = self.hot; lock.unlock()
        guard let c = src, let im = image else { return }
        let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: im.width, height: im.height, mipmapped: false)
        td.usage = .renderTarget; td.storageMode = .private
        guard let t = device.makeTexture(descriptor: td), let cb = queue.makeCommandBuffer() else { return }
        let rp = MTLRenderPassDescriptor(); rp.colorAttachments[0].texture = t; rp.colorAttachments[0].loadAction = .dontCare; rp.colorAttachments[0].storeAction = .store
        guard let e = cb.makeRenderCommandEncoder(descriptor: rp) else { return }
        draw(e, im, c, cur, ct, hot); e.endEncoding()
        guard let b = cb.makeBlitCommandEncoder(),
              let buf = device.makeBuffer(length: t.width * t.height * 4, options: .storageModeShared) else { return }
        b.copy(from: t, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(), sourceSize: MTLSize(width: t.width, height: t.height, depth: 1),
               to: buf, destinationOffset: 0, destinationBytesPerRow: t.width * 4, destinationBytesPerImage: t.width * t.height * 4)
        b.endEncoding(); cb.commit(); cb.waitUntilCompleted()
        guard let ctx = CGContext(data: buf.contents(), width: t.width, height: t.height, bitsPerComponent: 8, bytesPerRow: t.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue), let img = ctx.makeImage() else { return }
        try? NSBitmapImageRep(cgImage: img).representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
        log("已导出 \(path)")
    }

    /// 屏幕刷新前 marginMs 调用：把画布 + 鼠标提交给屏幕
    func present(deadline: CFTimeInterval) {
        lock.lock()
        guard needsPresent, let canvas = canvas else { lock.unlock(); return }
        let t = CACurrentMediaTime()
        if queued > 0 && t - lastSubmit > 0.2 { queued = 0 }       // 回调丢失时的保险
        if queued >= 1 { skipped += 1; lock.unlock(); return }  // 还有画面在排队：这次不提交，下次带上更新的内容
        queued += 1; lastSubmit = t
        needsPresent = false
        let ts = pendingTs, cur = cursor, ct = cursorTex, hot = self.hot, image = scaled ?? canvas
        pendingTs = 0
        lock.unlock()
        let isDirect = direct && !windowed
        guard let dr = layer.nextDrawable(), let cb = queue.makeCommandBuffer() else { lock.lock(); queued = max(0, queued - 1); needsPresent = true; lock.unlock(); return }
        let rp = MTLRenderPassDescriptor()
        rp.colorAttachments[0].texture = dr.texture; rp.colorAttachments[0].loadAction = .dontCare; rp.colorAttachments[0].storeAction = .store
        guard let e = cb.makeRenderCommandEncoder(descriptor: rp) else { return }
        draw(e, image, canvas, cur, ct, hot)
        e.endEncoding()
        dr.addPresentedHandler { [weak self] d in
            guard let self = self else { return }
            self.lock.lock(); self.queued = max(0, self.queued - 1); self.lock.unlock()
            if !isDirect, d.presentedTime > 0 { self.shown(at: d.presentedTime, deadline: deadline, ts: ts) }
        }
        cb.present(dr)
        cb.commit()
        // 直通时系统不回报显示时间：上一帧的缓冲被屏幕释放的时刻，就是这一帧翻上去的时刻
        let prev = lastSurf
        lastSurf = dr.texture.iosurface
        guard isDirect, let p = prev, p.isInUse else { return }
        flipQ.async { [self] in
            while p.isInUse { if CACurrentMediaTime() > deadline + 0.05 { return }; usleep(200) }
            shown(at: CACurrentMediaTime(), deadline: deadline, ts: ts)
        }
    }
}

// MARK: - 解码（每路一个会话、一个串行队列）

final class StreamDecoder {
    private let q: DispatchQueue
    private var session: VTDecompressionSession?, fmt: CMVideoFormatDescription?
    init(id: Int) { q = DispatchQueue(label: "decode\(id)", qos: .userInteractive) }
    deinit { if let s = session { VTDecompressionSessionInvalidate(s) } }

    /// 接管 p.data 的所有权；done(nil) = 解码失败
    func decode(_ p: Packet, done: @escaping (CVPixelBuffer?) -> Void) {
        q.async { [self] in
            guard let base = p.data else { done(nil); return }
            var off = 0
            if p.flags & 1 != 0 {
                func u32() -> Int { var v: UInt32 = 0; memcpy(&v, base + off, 4); off += 4; return Int(UInt32(littleEndian: v)) }
                var ptrs: [UnsafePointer<UInt8>] = [], sizes: [Int] = []
                let count = p.len >= 4 ? u32() : 0
                for _ in 0..<min(count, 8) {
                    guard off + 4 <= p.len else { break }
                    let n = u32(); guard n > 0, off + n <= p.len else { break }
                    ptrs.append(UnsafePointer((base + off).assumingMemoryBound(to: UInt8.self))); sizes.append(n); off += n
                }
                var f: CMVideoFormatDescription?
                guard ptrs.count == count, count > 0, CMVideoFormatDescriptionCreateFromH264ParameterSets(allocator: nil, parameterSetCount: count,
                    parameterSetPointers: ptrs, parameterSetSizes: sizes, nalUnitHeaderLength: 4, formatDescriptionOut: &f) == noErr, let nf = f else { free(base); done(nil); return }
                fmt = nf
                if session == nil || !VTDecompressionSessionCanAcceptFormatDescription(session!, formatDescription: nf) {
                    if let s = session { VTDecompressionSessionInvalidate(s); session = nil }
                    let attrs: [CFString: Any] = [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                                  kCVPixelBufferMetalCompatibilityKey: true, kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary]
                    let st = VTDecompressionSessionCreate(allocator: nil, formatDescription: nf, decoderSpecification: nil,
                                                          imageBufferAttributes: attrs as CFDictionary, outputCallback: nil, decompressionSessionOut: &session)
                    if st != noErr { log("创建解码器失败 \(st)") }
                    if let s = session { VTSessionSetProperty(s, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue) }
                }
            }
            guard let s = session, let f = fmt, p.len > off else { free(base); done(nil); return }
            var bb: CMBlockBuffer?, sb: CMSampleBuffer?, size = p.len - off
            // blockAllocator 用 malloc：CMBlockBuffer 释放时会 free(base)
            guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: base, blockLength: p.len, blockAllocator: kCFAllocatorMalloc, customBlockSource: nil,
                                                     offsetToData: off, dataLength: size, flags: 0, blockBufferOut: &bb) == noErr else { free(base); done(nil); return }
            CMSampleBufferCreateReady(allocator: nil, dataBuffer: bb, formatDescription: f, sampleCount: 1, sampleTimingEntryCount: 0, sampleTimingArray: nil,
                                      sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sb)
            var out: CVPixelBuffer?
            if let sb = sb {
                VTDecompressionSessionDecodeFrame(s, sampleBuffer: sb, flags: [], infoFlagsOut: nil) { st, _, img, _, _ in
                    if st == noErr { out = img } else { log("解码错误 \(st)") }
                }
                VTDecompressionSessionWaitForAsynchronousFrames(s)
            }
            done(out)
        }
    }
}

// MARK: - 网络

final class Client {
    private let renderer: Renderer
    private var fd: Int32 = -1
    private let sendQ = DispatchQueue(label: "ack", qos: .userInteractive)
    private let asmQ = DispatchQueue(label: "assemble", qos: .userInteractive)
    private var decoders: [StreamDecoder] = []
    private var tileCount = 0
    private struct Frame { var left: Int; var ts: UInt64; var t0 = Double.infinity; var parts: [(stream: Int, mask: UInt32, pb: CVPixelBuffer)] = []; var failed = false }
    private var frames: [UInt32: Frame] = [:], nextId: UInt32?, generation = 0   // 只在 asmQ 上访问
    var onState: ((String?) -> Void)?       // nil = 已连接

    init(renderer: Renderer) {
        self.renderer = renderer
        renderer.onShown = { [weak self] ts in self?.ack(2, ts) }
        Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.ack(4, 0) }
        let t = Thread { [weak self] in while let s = self { s.run(); Thread.sleep(forTimeInterval: 0.5) } }
        t.qualityOfService = .userInteractive; t.name = "net"; t.start()
    }

    private func ack(_ type: UInt32, _ ts: UInt64, us: UInt32 = 0) {
        sendQ.async { [self] in
            guard fd >= 0 else { return }
            var m = (type.littleEndian, us.littleEndian, ts.littleEndian)
            _ = withUnsafeBytes(of: &m) { Darwin.send(fd, $0.baseAddress!, 16, 0) }
        }
    }

    private func connectSocket() -> Int32 {
        let s = socket(AF_INET, SOCK_STREAM, 0)
        guard s >= 0 else { return -1 }
        var one: Int32 = 1, buf: Int32 = 4 << 20, tv = timeval(tv_sec: 3, tv_usec: 0), cto: Int32 = 2
        setsockopt(s, IPPROTO_TCP, TCP_NODELAY, &one, 4); setsockopt(s, SOL_SOCKET, SO_NOSIGPIPE, &one, 4)
        setsockopt(s, SOL_SOCKET, SO_RCVBUF, &buf, 4); setsockopt(s, IPPROTO_TCP, TCP_CONNECTIONTIMEOUT, &cto, 4)
        setsockopt(s, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))   // 发送端每秒有心跳，3 秒没数据 = 断线
        var a = sockaddr_in(); a.sin_family = sa_family_t(AF_INET); a.sin_port = port.bigEndian; a.sin_addr.s_addr = inet_addr(host)
        let r = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(s, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        if r != 0 { close(s); return -1 }
        return s
    }

    private func readFull(_ s: Int32, _ p: UnsafeMutableRawPointer, _ n: Int) -> Bool {
        var o = 0
        while o < n { let r = recv(s, p + o, n - o, 0); if r <= 0 { if r < 0 && errno == EINTR { continue }; return false }; o += r }
        return true
    }

    private func run() {
        onState?("正在连接 \(host):\(port) …")
        let s = connectSocket()
        guard s >= 0 else { return }
        var h = [UInt8](repeating: 0, count: 24)
        guard readFull(s, &h, 4) else { close(s); return }
        guard String(bytes: h[0..<4], encoding: .ascii) == "SSTT" else {
            onState?("对方不是 iMac 模式，请在 Mac 上用 sender --imac 启动"); close(s); Thread.sleep(forTimeInterval: 2); return
        }
        guard readFull(s, &h, 20) else { close(s); return }
        let v = (0..<5).map { i in Int(h[i*4]) | Int(h[i*4+1]) << 8 | Int(h[i*4+2]) << 16 | Int(h[i*4+3]) << 24 }
        guard v[0] == 1, (1...16384).contains(v[1]), (1...16384).contains(v[2]), v[3] > 0, v[4] > 0, v[3] * v[4] <= 32 else { log("协议不匹配 \(v)"); close(s); return }
        renderer.configure(width: v[1], height: v[2], cols: v[3], rows: v[4])
        tileCount = v[3] * v[4]
        decoders = (0..<tileCount + 2).map { StreamDecoder(id: $0) }
        let gen: Int = asmQ.sync { generation += 1; frames = [:]; nextId = nil; return generation }
        sendQ.sync { fd = s }
        log("已连接 \(host)，画面 \(v[1])x\(v[2])，\(v[3])x\(v[4]) 块")
        onState?(nil)
        while let p = readPacket(s) { handle(p, gen) }
        sendQ.sync { fd = -1 }
        close(s)
        log("连接断开，自动重连")
    }

    private func readPacket(_ s: Int32) -> Packet? {
        var h = (UInt32(0), UInt32(0), UInt64(0))
        guard withUnsafeMutableBytes(of: &h, { readFull(s, $0.baseAddress!, 16) }) else { return nil }
        var p = Packet(flags: h.1, ts: h.2, ext: (0, 0, 0, 0), data: nil, len: Int(h.0))
        if p.flags & 2 != 0 { return p }
        guard withUnsafeMutableBytes(of: &p.ext, { readFull(s, $0.baseAddress!, 16) }), p.len <= 64 << 20 else { return nil }
        if p.len > 0 {
            guard let d = malloc(p.len) else { return nil }
            guard readFull(s, d, p.len) else { free(d); return nil }
            p.data = d
        }
        do { p.t0 = CACurrentMediaTime()
        }
        return p
    }

    private func handle(_ p: Packet, _ gen: Int) {
        if p.flags & 2 != 0 { return }
        if p.flags & 4 != 0 {
            renderer.setCursor(x: Int(Int32(bitPattern: p.ext.0)), y: Int(Int32(bitPattern: p.ext.1)), visible: p.ext.2 != 0); return
        }
        if p.flags & 8 != 0 {
            let w = Int(p.ext.0), h = Int(p.ext.1)
            if let d = p.data { if w > 0, h > 0, w <= 1024, h <= 1024, p.len == w * h * 4 {
                renderer.setCursorImage(d, w: w, h: h, hotX: Int(Int32(bitPattern: p.ext.2)), hotY: Int(Int32(bitPattern: p.ext.3))) }; free(d) }
            return
        }
        let id = p.ext.0, stream = Int(p.ext.1 & 0xffff), count = Int(p.ext.1 >> 16), mask = p.ext.2
        guard stream < decoders.count, count > 0 else { if let d = p.data { free(d) }; return }
        if p.flags & 16 != 0 { finish(gen, id, count, p, nil, failed: false); return }
        decoders[stream].decode(p) { [self] pb in
            finish(gen, id, count, p, pb.map { (stream, mask, $0) }, failed: pb == nil)
        }
    }

    private func finish(_ gen: Int, _ id: UInt32, _ count: Int, _ p: Packet, _ part: (Int, UInt32, CVPixelBuffer)?, failed: Bool) {
        asmQ.async { [self] in
            guard gen == generation else { return }
            var f = frames[id] ?? Frame(left: count, ts: p.ts)
            f.t0 = min(f.t0, p.t0)
            f.left -= 1
            if let (s, m, pb) = part { f.parts.append((s, m, pb)) }
            if failed { f.failed = true }
            frames[id] = f
            if nextId == nil { nextId = id }
            // 严格按帧号顺序显示
            while let n = nextId, let g = frames[n], g.left <= 0 {
                frames[n] = nil; nextId = n &+ 1
                if !g.parts.isEmpty { renderer.composite(g.parts, ts: g.ts) }
                ack(1, g.ts, us: UInt32(max(0, (CACurrentMediaTime() - g.t0) * 1e6)))
                if g.failed { ack(3, 0) }
            }
        }
    }
}

// MARK: - 窗口与屏幕同步

final class KeyWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
    var onToggle: (() -> Void)?
    override func keyDown(with e: NSEvent) {
        if e.keyCode == 53 { NSApp.terminate(nil) }                                  // Esc
        else if e.charactersIgnoringModifiers?.lowercased() == "d" { onToggle?() }
    }
    override func performKeyEquivalent(with e: NSEvent) -> Bool {
        if e.modifierFlags.contains(.command), e.charactersIgnoringModifiers == "q" { NSApp.terminate(nil); return true }
        return super.performKeyEquivalent(with: e)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var window: KeyWindow!, renderer: Renderer!, client: Client!
    private let label = CATextLayer(), dot = CALayer()
    private var link: CVDisplayLink?
    private var activity: NSObjectProtocol?, usr1: DispatchSourceSignal?

    func applicationDidFinishLaunching(_ n: Notification) {
        guard let screen = NSScreen.main, let dev = MTLCreateSystemDefaultDevice() else { fatalError("没有屏幕或 Metal 设备") }
        let id = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as! NSNumber).uint32Value
        let mode = CGDisplayCopyDisplayMode(id)
        log("显示显卡: \(dev.name)；屏幕 \(mode?.pixelWidth ?? 0)x\(mode?.pixelHeight ?? 0) @\(mode?.refreshRate ?? 0)Hz")
        if mode?.pixelWidth != 5120 { log("提示: 系统设置里把显示器缩放设为「默认」(2560x1440)，才能 1:1 对应 5K 面板") }

        let frame = windowed ? NSRect(x: 100, y: 100, width: 1280, height: 720) : screen.frame
        window = KeyWindow(contentRect: frame, styleMask: windowed ? [.titled, .closable, .resizable] : [.borderless], backing: .buffered, defer: false)
        window.title = "ScreenStream"
        window.isOpaque = true; window.backgroundColor = .black
        let layer = CAMetalLayer()
        layer.device = dev; layer.pixelFormat = .bgra8Unorm; layer.framebufferOnly = true; layer.isOpaque = true
        layer.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        layer.maximumDrawableCount = 3; layer.displaySyncEnabled = false; layer.allowsNextDrawableTimeout = true
        layer.contentsScale = screen.backingScaleFactor
        layer.frame = NSRect(origin: .zero, size: frame.size)
        layer.drawableSize = CGSize(width: frame.width * screen.backingScaleFactor, height: frame.height * screen.backingScaleFactor)
        let view = NSView(frame: NSRect(origin: .zero, size: frame.size))
        view.layer = layer; view.wantsLayer = true
        window.contentView = view
        label.frame = CGRect(x: 0, y: frame.height / 2 - 20, width: frame.width, height: 40)
        label.alignmentMode = .center; label.fontSize = 24; label.foregroundColor = NSColor.gray.cgColor; label.contentsScale = screen.backingScaleFactor
        layer.addSublayer(label)
        // 合成模式：盖一个几乎看不见的小点，系统就不会走直通
        dot.frame = CGRect(x: 0, y: 0, width: 1, height: 1); dot.backgroundColor = NSColor(white: 0, alpha: 0.02).cgColor
        dot.isHidden = direct
        layer.addSublayer(dot)
        window.onToggle = { [weak self] in
            direct.toggle(); UserDefaults.standard.set(direct, forKey: "direct")
            CATransaction.begin(); CATransaction.setDisableActions(true); self?.dot.isHidden = direct; CATransaction.commit()
            log("显示模式: \(direct ? "直通" : "合成")")
        }
        if !windowed {
            window.level = NSWindow.Level(rawValue: Int(CGShieldingWindowLevel()))
            window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
            NSApp.presentationOptions = [.hideDock, .hideMenuBar]
        }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        if !windowed { CGDisplayHideCursor(id) }

        activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .latencyCritical, .idleDisplaySleepDisabled], reason: "ScreenStream")
        renderer = Renderer(device: dev, layer: layer)
        client = Client(renderer: renderer)
        client.onState = { [weak self] s in
            DispatchQueue.main.async { CATransaction.begin(); CATransaction.setDisableActions(true); self?.label.string = s ?? ""; self?.label.isHidden = s == nil; CATransaction.commit() }
        }
        startLink(id)
        signal(SIGUSR1, SIG_IGN)
        let r = renderer!
        usr1 = DispatchSource.makeSignalSource(signal: SIGUSR1, queue: .global())
        usr1?.setEventHandler { r.dump(to: "/tmp/screenstream.png") }
        usr1?.resume()
    }

    /// 每次刷新前 marginMs 才提交画面，这样总能带上最新的内容和鼠标位置
    private func startLink(_ id: CGDirectDisplayID) {
        CVDisplayLinkCreateWithCGDisplay(id, &link)
        guard let link = link else { fatalError("无法创建 CVDisplayLink") }
        let r = renderer!
        let period = CVDisplayLinkGetNominalOutputVideoRefreshPeriod(link)
        let interval = period.timeScale > 0 ? Double(period.timeValue) / Double(period.timeScale) : 1 / 60.0
        var tb = mach_timebase_info_data_t(); mach_timebase_info(&tb)
        let ticksPerSec = 1e9 * Double(tb.denom) / Double(tb.numer)
        CVDisplayLinkSetOutputHandler(link) { _, now, out, _, _ in
            // 取「提交时间还没过」的最近一次刷新
            var v = Double(out.pointee.hostTime) / ticksPerSec
            let t = Double(mach_absolute_time()) / ticksPerSec
            while v - marginMs / 1000 - interval > t { v -= interval }
            while v - marginMs / 1000 < t { v += interval }
            mach_wait_until(UInt64((v - marginMs / 1000) * ticksPerSec))
            r.present(deadline: v)
            return kCVReturnSuccess
        }
        CVDisplayLinkStart(link)
        Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { _ in
            let l = r.takeStats(), n = l.count
            if n > 10 { log(String(format: "%@ | 5 秒显示 %d 次，上屏相对目标刷新 p10 %.1f / 中位 %.1f / p90 %.1f ms", direct && !windowed ? "直通" : "合成", n, l[n/10], l[n/2], l[n*9/10])) }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ s: NSApplication) -> Bool { true }
}

let app = NSApplication.shared
app.setActivationPolicy(.regular)
let delegate = AppDelegate()
app.delegate = delegate
app.run()
