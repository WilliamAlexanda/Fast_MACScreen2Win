// ScreenStream receiver (Windows)
// TCP -> FFmpeg D3D11VA 硬解 -> 显卡内直接拷贝 + 着色器转 RGB -> DXGI flip 交换链（零拷贝，不经过内存）
// 用法: 双击运行后输入 Mac 的 IP、选择窗口化/全屏（都会记住），或 receiver.exe <mac-ip>[:port] [port] [--vsync] [--fullscreen]
// 快捷键: Ctrl+Shift+Alt+Q = 退出程序, F11 = 全屏/窗口切换, 双击画面 = 进入全屏, 1 = 1:1 像素窗口

#define WIN32_LEAN_AND_MEAN
#define NOMINMAX
#include <winsock2.h>
#include <ws2tcpip.h>
#include <windows.h>
#include <d3d11_4.h>
#include <d3dcompiler.h>
#include <dxgi1_5.h>

extern "C" {
#include <libavcodec/avcodec.h>
#include <libavutil/hwcontext.h>
#include <libavutil/hwcontext_d3d11va.h>
}
#define SDL_MAIN_HANDLED
#include <SDL.h>
#include <SDL_syswm.h>

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <fstream>
#include <iostream>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

static std::atomic<bool> g_quit{false};
static std::atomic<bool> g_fatal{false};
static std::atomic<bool> g_connected{false}; // 解码线程写，主线程据此更新标题、阻止系统休眠
static bool g_interactive = false;
static Uint32 g_frameEvent;

// 解码线程产出的最新一帧（D3D11 解码表面的引用；只保留最新，旧帧直接丢弃 => 不排队）
static std::mutex g_mtx;
static AVFrame* g_latest = nullptr;
static int g_dropped = 0;
static double g_decMs = 0;
static int g_decN = 0;

// D3D11：FFmpeg 解码和我们的渲染共用一个设备，用同一把锁串行化 immediate context
static CRITICAL_SECTION g_cs;
static ID3D11Device* g_dev = nullptr;
static ID3D11DeviceContext* g_ctx = nullptr;
static IDXGISwapChain1* g_swap = nullptr;
static ID3D11RenderTargetView* g_rtv = nullptr;
static ID3D11Texture2D* g_tex = nullptr; // 本地 NV12 纹理（可做着色器输入）
static ID3D11ShaderResourceView* g_srvY = nullptr;
static ID3D11ShaderResourceView* g_srvUV = nullptr;
static ID3D11VertexShader* g_vs = nullptr;
static ID3D11PixelShader* g_ps = nullptr;
static ID3D11SamplerState* g_smp = nullptr;
static UINT g_swapFlags = 0;
static bool g_tearing = false;
static int g_texW = 0, g_texH = 0;
static HWND g_hwnd = nullptr;

static void d3dLock(void*) { EnterCriticalSection(&g_cs); }
static void d3dUnlock(void*) { LeaveCriticalSection(&g_cs); }

// 回传 ACK：Mac 端据此做流控并计算真实延迟（时间戳原样返回，不需要两台机器对时）
static std::mutex g_sockMtx;
static SOCKET g_sock = INVALID_SOCKET;
static void sendAck(uint32_t type, uint64_t captureUs) {
    uint8_t b[16] = {};
    memcpy(b, &type, 4);
    memcpy(b + 8, &captureUs, 8);
    std::lock_guard<std::mutex> lk(g_sockMtx);
    if (g_sock != INVALID_SOCKET) send(g_sock, (const char*)b, 16, 0);
}

// 解码出错（丢了参考帧）时请求 Mac 立刻发关键帧；限频，避免关键帧风暴
static void requestKeyframe() {
    static auto last = std::chrono::steady_clock::time_point{};
    auto now = std::chrono::steady_clock::now();
    if (now - last < std::chrono::milliseconds(300)) return;
    last = now;
    printf("解码出错，已请求关键帧\n");
    sendAck(3, 0);
}

static bool recvAll(SOCKET s, void* buf, int len) {
    char* p = (char*)buf;
    while (len > 0) {
        int r = recv(s, p, len, 0);
        if (r <= 0) return false;
        p += r; len -= r;
    }
    return true;
}

static uint32_t rd32(const uint8_t* p) { return p[0] | (p[1] << 8) | (p[2] << 16) | ((uint32_t)p[3] << 24); }

static enum AVPixelFormat getHwFormat(AVCodecContext*, const enum AVPixelFormat* fmts) {
    for (const enum AVPixelFormat* p = fmts; *p != AV_PIX_FMT_NONE; p++)
        if (*p == AV_PIX_FMT_D3D11) return *p;
    fprintf(stderr, "显卡不支持这种编码的硬解。请在 Mac 端加 --h264 再试\n");
    return AV_PIX_FMT_NONE;
}

static SOCKET connectTo(const char* host, const char* port) {
    addrinfo hints{}, *res = nullptr;
    hints.ai_family = AF_UNSPEC;
    hints.ai_socktype = SOCK_STREAM;
    if (getaddrinfo(host, port, &hints, &res) != 0) return INVALID_SOCKET;
    SOCKET s = INVALID_SOCKET;
    for (addrinfo* a = res; a; a = a->ai_next) {
        s = socket(a->ai_family, a->ai_socktype, a->ai_protocol);
        if (s == INVALID_SOCKET) continue;
        // 非阻塞 connect + 2 秒超时（Mac 休眠时默认的 connect 要等 20 多秒）
        u_long nb = 1;
        ioctlsocket(s, FIONBIO, &nb);
        bool ok = connect(s, a->ai_addr, (int)a->ai_addrlen) == 0;
        if (!ok && WSAGetLastError() == WSAEWOULDBLOCK) {
            fd_set w, e;
            FD_ZERO(&w); FD_SET(s, &w);
            FD_ZERO(&e); FD_SET(s, &e);
            timeval tv{2, 0};
            ok = select(0, nullptr, &w, &e, &tv) > 0 && FD_ISSET(s, &w);
        }
        nb = 0;
        ioctlsocket(s, FIONBIO, &nb);
        if (ok) break;
        closesocket(s); s = INVALID_SOCKET;
    }
    freeaddrinfo(res);
    if (s != INVALID_SOCKET) {
        int one = 1;
        setsockopt(s, IPPROTO_TCP, TCP_NODELAY, (char*)&one, sizeof one);
        // Mac 每秒至少发一个心跳；3 秒什么都收不到 = 对方休眠/断网（这种情况下不会收到 FIN，recv 会永远阻塞）
        DWORD ms = 3000;
        setsockopt(s, SOL_SOCKET, SO_RCVTIMEO, (char*)&ms, sizeof ms);
    }
    return s;
}

// ---------------------------------------------------------------- 网络 + 解码线程

static void netDecodeThread(std::string host, std::string port, AVBufferRef* hwdev) {
    std::vector<uint8_t> buf;
    AVPacket* pkt = av_packet_alloc();
    AVFrame* hw = av_frame_alloc();

    int attempts = 0;
    while (!g_quit) {
        if (attempts++ == 0) printf("连接 %s:%s ...\n", host.c_str(), port.c_str());
        else if (attempts == 3) printf("暂时连不上，Mac 可能在休眠或 sender 没有运行，会一直自动重试…\n");
        SOCKET s = connectTo(host.c_str(), port.c_str());
        if (s == INVALID_SOCKET) { std::this_thread::sleep_for(std::chrono::seconds(1)); continue; }

        uint8_t hello[16];
        if (!recvAll(s, hello, 16) || memcmp(hello, "SSTR", 4) != 0) {
            closesocket(s);
            std::this_thread::sleep_for(std::chrono::seconds(1));
            continue;
        }
        attempts = 0;
        bool hevc = rd32(hello + 4) == 1;
        { std::lock_guard<std::mutex> lk(g_sockMtx); g_sock = s; }
        g_connected = true;
        printf("已连接: %s %ux%u\n", hevc ? "HEVC" : "H.264", rd32(hello + 8), rd32(hello + 12));

        const AVCodec* codec = avcodec_find_decoder(hevc ? AV_CODEC_ID_HEVC : AV_CODEC_ID_H264);
        AVCodecContext* ctx = avcodec_alloc_context3(codec);
        ctx->hw_device_ctx = av_buffer_ref(hwdev);
        ctx->get_format = getHwFormat;
        ctx->extra_hw_frames = 4; // 渲染线程会额外持有解码表面
        ctx->flags |= AV_CODEC_FLAG_LOW_DELAY;
        ctx->flags2 |= AV_CODEC_FLAG2_FAST;
        ctx->thread_count = 1; // 帧级多线程会引入 N 帧延迟
        if (avcodec_open2(ctx, codec, nullptr) < 0) { fprintf(stderr, "解码器打开失败\n"); g_fatal = true; g_quit = true; break; }

        uint8_t hdr[16];
        while (!g_quit && recvAll(s, hdr, 16)) {
            uint32_t len = rd32(hdr);
            if (rd32(hdr + 4) & 2) continue; // 心跳（len=0）
            if (len == 0 || len > (64u << 20)) break;
            buf.resize(len + AV_INPUT_BUFFER_PADDING_SIZE);
            if (!recvAll(s, buf.data(), (int)len)) break;
            memset(buf.data() + len, 0, AV_INPUT_BUFFER_PADDING_SIZE);

            pkt->data = buf.data();
            pkt->size = (int)len;
            if (rd32(hdr + 4) & 1) pkt->flags |= AV_PKT_FLAG_KEY; else pkt->flags &= ~AV_PKT_FLAG_KEY;
            uint64_t capUs;
            memcpy(&capUs, hdr + 8, 8);
            pkt->pts = (int64_t)capUs;

            auto t0 = std::chrono::steady_clock::now();
            int got = 0;
            bool ok = avcodec_send_packet(ctx, pkt) >= 0;
            while (ok && avcodec_receive_frame(ctx, hw) == 0) {
                auto t1 = std::chrono::steady_clock::now();
                if (hw->format != AV_PIX_FMT_D3D11 || (hw->flags & AV_FRAME_FLAG_CORRUPT) || hw->decode_error_flags) {
                    av_frame_unref(hw);
                    continue;
                }
                got++;
                AVFrame* out = av_frame_alloc();
                av_frame_move_ref(out, hw);
                {
                    std::lock_guard<std::mutex> lk(g_mtx);
                    g_decMs += std::chrono::duration<double, std::milli>(t1 - t0).count();
                    g_decN++;
                    if (g_latest) { av_frame_free(&g_latest); g_dropped++; }
                    g_latest = out;
                }
                SDL_Event ev{};
                ev.type = g_frameEvent;
                SDL_PushEvent(&ev);
            }
            sendAck(1, capUs); // 每个包都回 ACK（无 B 帧，一包一帧）
            if (got == 0) requestKeyframe(); // 一包没解出一帧 = 出错了
        }
        bool timedOut = WSAGetLastError() == WSAETIMEDOUT;
        { std::lock_guard<std::mutex> lk(g_sockMtx); g_sock = INVALID_SOCKET; }
        g_connected = false;
        closesocket(s);
        avcodec_free_context(&ctx);
        if (!g_quit)
            printf(timedOut ? "3 秒没有收到 Mac 的数据（可能休眠或断网），自动重连…\n" : "连接断开，自动重连…\n");
    }
    av_frame_free(&hw);
    av_packet_free(&pkt);
}

// ---------------------------------------------------------------- D3D11 渲染

static const char* kShader = R"(
struct VO { float4 pos : SV_Position; float2 uv : TEXCOORD0; };
VO vs(uint id : SV_VertexID) {
    VO o;
    float2 t = float2((id << 1) & 2, id & 2);
    o.uv = t;
    o.pos = float4(t * float2(2, -2) + float2(-1, 1), 0, 1);
    return o;
}
Texture2D<float>  texY  : register(t0);
Texture2D<float2> texUV : register(t1);
SamplerState smp : register(s0);
float4 ps(VO i) : SV_Target {
    // BT.709 limited range -> RGB
    float  y = (texY.Sample(smp, i.uv) - 16.0 / 255.0) * (255.0 / 219.0);
    float2 c = (texUV.Sample(smp, i.uv) - 128.0 / 255.0) * (255.0 / 224.0);
    float3 rgb = float3(y + 1.5748 * c.y, y - 0.1873 * c.x - 0.4681 * c.y, y + 1.8556 * c.x);
    return float4(saturate(rgb), 1);
}
)";

static bool fail(const char* what, HRESULT hr) {
    fprintf(stderr, "%s 失败 (0x%08lx)\n", what, (unsigned long)hr);
    return false;
}

static void clientSize(int& w, int& h) {
    RECT r;
    GetClientRect(g_hwnd, &r);
    w = std::max(1, (int)(r.right - r.left));
    h = std::max(1, (int)(r.bottom - r.top));
}

static bool createRTV() {
    ID3D11Texture2D* bb = nullptr;
    HRESULT hr = g_swap->GetBuffer(0, __uuidof(ID3D11Texture2D), (void**)&bb);
    if (FAILED(hr)) return fail("GetBuffer", hr);
    hr = g_dev->CreateRenderTargetView(bb, nullptr, &g_rtv);
    bb->Release();
    return SUCCEEDED(hr) || fail("CreateRenderTargetView", hr);
}

static bool initD3D() {
    InitializeCriticalSection(&g_cs);
    UINT flags = D3D11_CREATE_DEVICE_VIDEO_SUPPORT | D3D11_CREATE_DEVICE_BGRA_SUPPORT;
    D3D_FEATURE_LEVEL fl[] = {D3D_FEATURE_LEVEL_11_1, D3D_FEATURE_LEVEL_11_0};
    HRESULT hr = D3D11CreateDevice(nullptr, D3D_DRIVER_TYPE_HARDWARE, nullptr, flags, fl, 2, D3D11_SDK_VERSION,
                                   &g_dev, nullptr, &g_ctx);
    if (FAILED(hr)) return fail("D3D11CreateDevice", hr);

    ID3D11Multithread* mt = nullptr;
    if (SUCCEEDED(g_ctx->QueryInterface(__uuidof(ID3D11Multithread), (void**)&mt))) {
        mt->SetMultithreadProtected(TRUE);
        mt->Release();
    }

    IDXGIDevice1* dxgiDev = nullptr;
    IDXGIAdapter* adapter = nullptr;
    IDXGIFactory2* factory = nullptr;
    g_dev->QueryInterface(__uuidof(IDXGIDevice1), (void**)&dxgiDev);
    dxgiDev->SetMaximumFrameLatency(1);
    dxgiDev->GetAdapter(&adapter);
    adapter->GetParent(__uuidof(IDXGIFactory2), (void**)&factory);
    DXGI_ADAPTER_DESC ad;
    adapter->GetDesc(&ad);
    printf("显卡: %ls\n", ad.Description);

    IDXGIFactory5* f5 = nullptr;
    if (SUCCEEDED(factory->QueryInterface(__uuidof(IDXGIFactory5), (void**)&f5))) {
        BOOL allow = FALSE;
        if (SUCCEEDED(f5->CheckFeatureSupport(DXGI_FEATURE_PRESENT_ALLOW_TEARING, &allow, sizeof allow)) && allow)
            g_tearing = true;
        f5->Release();
    }
    g_swapFlags = g_tearing ? DXGI_SWAP_CHAIN_FLAG_ALLOW_TEARING : 0;

    int w, h;
    clientSize(w, h);
    DXGI_SWAP_CHAIN_DESC1 sd{};
    sd.Width = w;
    sd.Height = h;
    sd.Format = DXGI_FORMAT_B8G8R8A8_UNORM;
    sd.SampleDesc.Count = 1;
    sd.BufferUsage = DXGI_USAGE_RENDER_TARGET_OUTPUT;
    sd.BufferCount = 2;
    sd.SwapEffect = DXGI_SWAP_EFFECT_FLIP_DISCARD;
    sd.Flags = g_swapFlags;
    hr = factory->CreateSwapChainForHwnd(g_dev, g_hwnd, &sd, nullptr, nullptr, &g_swap);
    factory->MakeWindowAssociation(g_hwnd, DXGI_MWA_NO_ALT_ENTER);
    factory->Release();
    adapter->Release();
    dxgiDev->Release();
    if (FAILED(hr)) return fail("CreateSwapChainForHwnd", hr);
    if (!createRTV()) return false;

    ID3DBlob *vsb = nullptr, *psb = nullptr, *err = nullptr;
    hr = D3DCompile(kShader, strlen(kShader), nullptr, nullptr, nullptr, "vs", "vs_4_0", 0, 0, &vsb, &err);
    if (FAILED(hr)) { if (err) fprintf(stderr, "%s\n", (char*)err->GetBufferPointer()); return fail("编译顶点着色器", hr); }
    hr = D3DCompile(kShader, strlen(kShader), nullptr, nullptr, nullptr, "ps", "ps_4_0", 0, 0, &psb, &err);
    if (FAILED(hr)) { if (err) fprintf(stderr, "%s\n", (char*)err->GetBufferPointer()); return fail("编译像素着色器", hr); }
    g_dev->CreateVertexShader(vsb->GetBufferPointer(), vsb->GetBufferSize(), nullptr, &g_vs);
    g_dev->CreatePixelShader(psb->GetBufferPointer(), psb->GetBufferSize(), nullptr, &g_ps);
    vsb->Release();
    psb->Release();

    D3D11_SAMPLER_DESC smp{};
    smp.Filter = D3D11_FILTER_MIN_MAG_MIP_LINEAR;
    smp.AddressU = smp.AddressV = smp.AddressW = D3D11_TEXTURE_ADDRESS_CLAMP;
    smp.MaxLOD = D3D11_FLOAT32_MAX;
    g_dev->CreateSamplerState(&smp, &g_smp);
    printf("呈现模式: flip + %s\n", g_tearing ? "允许撕裂（最低延迟）" : "不支持撕裂");
    return true;
}

static void releaseTex() {
    if (g_srvY) { g_srvY->Release(); g_srvY = nullptr; }
    if (g_srvUV) { g_srvUV->Release(); g_srvUV = nullptr; }
    if (g_tex) { g_tex->Release(); g_tex = nullptr; }
    g_texW = g_texH = 0;
}

static bool ensureTex(int w, int h) {
    if (g_tex && g_texW == w && g_texH == h) return true;
    releaseTex();
    D3D11_TEXTURE2D_DESC td{};
    td.Width = w;
    td.Height = h;
    td.MipLevels = 1;
    td.ArraySize = 1;
    td.Format = DXGI_FORMAT_NV12;
    td.SampleDesc.Count = 1;
    td.Usage = D3D11_USAGE_DEFAULT;
    td.BindFlags = D3D11_BIND_SHADER_RESOURCE;
    HRESULT hr = g_dev->CreateTexture2D(&td, nullptr, &g_tex);
    if (FAILED(hr)) return fail("创建 NV12 纹理", hr);
    D3D11_SHADER_RESOURCE_VIEW_DESC sv{};
    sv.ViewDimension = D3D11_SRV_DIMENSION_TEXTURE2D;
    sv.Texture2D.MipLevels = 1;
    sv.Format = DXGI_FORMAT_R8_UNORM;   // Y 平面
    g_dev->CreateShaderResourceView(g_tex, &sv, &g_srvY);
    sv.Format = DXGI_FORMAT_R8G8_UNORM; // UV 平面
    g_dev->CreateShaderResourceView(g_tex, &sv, &g_srvUV);
    if (!g_srvY || !g_srvUV) return fail("创建着色器视图", E_FAIL);
    g_texW = w;
    g_texH = h;
    return true;
}

static void resizeSwap() {
    d3dLock(nullptr);
    g_ctx->OMSetRenderTargets(0, nullptr, nullptr);
    if (g_rtv) { g_rtv->Release(); g_rtv = nullptr; }
    int w, h;
    clientSize(w, h);
    g_swap->ResizeBuffers(0, w, h, DXGI_FORMAT_UNKNOWN, g_swapFlags);
    createRTV();
    d3dUnlock(nullptr);
}

// f 非空：先把解码表面拷到本地纹理（显卡内部拷贝）；然后绘制并呈现
static HRESULT render(AVFrame* f, bool vsync) {
    d3dLock(nullptr);
    if (f) {
        if (ensureTex(f->width, f->height)) {
            D3D11_BOX box{0, 0, 0, (UINT)f->width, (UINT)f->height, 1};
            g_ctx->CopySubresourceRegion(g_tex, 0, 0, 0, 0, (ID3D11Resource*)f->data[0], (UINT)(intptr_t)f->data[1], &box);
        }
    }
    int ow, oh;
    clientSize(ow, oh);
    float black[4] = {0, 0, 0, 1};
    g_ctx->OMSetRenderTargets(1, &g_rtv, nullptr);
    g_ctx->ClearRenderTargetView(g_rtv, black);
    if (g_tex) {
        double sc = std::min((double)ow / g_texW, (double)oh / g_texH);
        if (sc > 0.999 && sc < 1.001) sc = 1.0;
        D3D11_VIEWPORT vp{};
        vp.Width = (float)(int)(g_texW * sc);
        vp.Height = (float)(int)(g_texH * sc);
        vp.TopLeftX = (float)(int)((ow - vp.Width) / 2);
        vp.TopLeftY = (float)(int)((oh - vp.Height) / 2);
        vp.MaxDepth = 1;
        g_ctx->RSSetViewports(1, &vp);
        g_ctx->IASetInputLayout(nullptr);
        g_ctx->IASetPrimitiveTopology(D3D11_PRIMITIVE_TOPOLOGY_TRIANGLELIST);
        g_ctx->VSSetShader(g_vs, nullptr, 0);
        g_ctx->PSSetShader(g_ps, nullptr, 0);
        ID3D11ShaderResourceView* srv[2] = {g_srvY, g_srvUV};
        g_ctx->PSSetShaderResources(0, 2, srv);
        g_ctx->PSSetSamplers(0, 1, &g_smp);
        g_ctx->Draw(3, 0);
        ID3D11ShaderResourceView* none[2] = {nullptr, nullptr};
        g_ctx->PSSetShaderResources(0, 2, none);
    }
    HRESULT hr = g_swap->Present(vsync ? 1 : 0, (!vsync && g_tearing) ? DXGI_PRESENT_ALLOW_TEARING : 0);
    d3dUnlock(nullptr);
    return hr;
}

// 显卡设备丢失（休眠唤醒、驱动重置）后 D3D/解码器都无法继续使用，最稳妥的恢复方式是用同样的参数重启自己
static void relaunchSelf(const std::string& host, const std::string& port, bool vsync, bool fullscreen) {
    printf("显卡设备已重置（可能是休眠唤醒导致），程序自动重启…\n");
    wchar_t exe[MAX_PATH];
    GetModuleFileNameW(nullptr, exe, MAX_PATH);
    std::string args = host + ":" + port + (fullscreen ? " --fullscreen" : "") + (vsync ? " --vsync" : "");
    std::wstring cmd = L"\"" + std::wstring(exe) + L"\" ";
    for (char c : args) cmd += (wchar_t)c;
    STARTUPINFOW si{sizeof si};
    PROCESS_INFORMATION pi{};
    if (CreateProcessW(exe, cmd.data(), nullptr, nullptr, FALSE, 0, nullptr, nullptr, &si, &pi)) {
        CloseHandle(pi.hThread);
        CloseHandle(pi.hProcess);
    }
    TerminateProcess(GetCurrentProcess(), 0);
}

static bool deviceLost(HRESULT hr) { return hr == DXGI_ERROR_DEVICE_REMOVED || hr == DXGI_ERROR_DEVICE_RESET; }

// ---------------------------------------------------------------- main

static std::string configPath() {
    char p[MAX_PATH];
    GetModuleFileNameA(nullptr, p, MAX_PATH);
    std::string s(p);
    return s.substr(0, s.find_last_of("\\/") + 1) + "receiver_last_ip.txt"; // 第 1 行 IP，第 2 行 模式
}

static std::string trim(const std::string& s) {
    size_t a = s.find_first_not_of(" \t\r\n"), b = s.find_last_not_of(" \t\r\n");
    return a == std::string::npos ? "" : s.substr(a, b - a + 1);
}

// 交互式询问 IP 和显示模式，记住上次的选择；输入中断（如关闭窗口）返回 false
static bool askSettings(std::string& host, bool& fullscreen) {
    std::string lastIp, lastMode;
    {
        std::ifstream f(configPath());
        std::getline(f, lastIp);
        std::getline(f, lastMode);
        lastIp = trim(lastIp);
        lastMode = trim(lastMode);
    }
    std::string line;
    for (;;) {
        if (lastIp.empty()) printf("请输入 Mac 的 IP 地址: ");
        else printf("请输入 Mac 的 IP 地址（直接回车 = %s）: ", lastIp.c_str());
        if (!std::getline(std::cin, line)) return false;
        line = trim(line);
        if (line.empty()) line = lastIp;
        if (!line.empty()) break;
    }
    host = line;

    bool lastFs = lastMode != "window"; // 默认全屏
    printf("\n显示模式：\n  1. 窗口化\n  2. 全屏（按 Ctrl+Shift+Alt+Q 退出）\n");
    for (;;) {
        printf("请选择（直接回车 = %d）: ", lastFs ? 2 : 1);
        if (!std::getline(std::cin, line)) return false;
        line = trim(line);
        if (line.empty()) { fullscreen = lastFs; break; }
        if (line == "1" || line == "2") { fullscreen = line == "2"; break; }
    }
    std::ofstream(configPath()) << host << "\n" << (fullscreen ? "fullscreen" : "window") << "\n";
    return true;
}

// 双击运行时窗口会立刻关闭，出错时先停一下让人看到错误
static int finish(int code) {
    if (g_interactive && code != 0) {
        printf("\n按回车键退出...");
        getchar();
    }
    return code;
}

int main(int argc, char** argv) {
    SetConsoleOutputCP(CP_UTF8);
    av_log_set_level(AV_LOG_FATAL); // 解码错误我们自己处理并提示，屏蔽 FFmpeg 的刷屏日志
    std::string host, port = "9999";
    bool vsync = false, fullscreen = false;
    for (int i = 1; i < argc; i++) {
        if (!strcmp(argv[i], "--vsync")) vsync = true;
        else if (!strcmp(argv[i], "--fullscreen")) fullscreen = true;
        else if (host.empty()) host = argv[i];
        else port = argv[i];
    }
    if (host.empty()) {
        g_interactive = true;
        printf("ScreenStream 接收端\n");
        printf("快捷键: Ctrl+Shift+Alt+Q 退出 | F11 全屏/窗口切换 | 双击画面 进入全屏 | 1 = 1:1 像素\n\n");
        if (!askSettings(host, fullscreen)) return 0;
    }
    // 支持 ip:port 写法（只有一个冒号时才当作端口，避免误伤 IPv6）
    size_t colon = host.find(':');
    if (colon != std::string::npos && host.find(':', colon + 1) == std::string::npos) {
        port = host.substr(colon + 1);
        host = host.substr(0, colon);
    }

    WSADATA wsa;
    WSAStartup(MAKEWORD(2, 2), &wsa);

    SDL_SetHint(SDL_HINT_WINDOWS_DPI_AWARENESS, "permonitorv2"); // 让 4K 屏按物理像素显示
    if (SDL_Init(SDL_INIT_VIDEO) != 0) { fprintf(stderr, "SDL_Init: %s\n", SDL_GetError()); return finish(1); }
    g_frameEvent = SDL_RegisterEvents(1);

    SDL_Window* win = SDL_CreateWindow("ScreenStream", SDL_WINDOWPOS_CENTERED, SDL_WINDOWPOS_CENTERED, 1280, 720,
                                       SDL_WINDOW_RESIZABLE | SDL_WINDOW_ALLOW_HIGHDPI |
                                           (fullscreen ? SDL_WINDOW_FULLSCREEN_DESKTOP : 0));
    SDL_SysWMinfo wm;
    SDL_VERSION(&wm.version);
    if (!win || !SDL_GetWindowWMInfo(win, &wm)) { fprintf(stderr, "创建窗口失败: %s\n", SDL_GetError()); return finish(1); }
    g_hwnd = wm.info.win.window;
    // 全屏时隐藏 Windows 鼠标（Mac 的鼠标已经画在画面里了）
    auto setFullscreen = [&](bool on) {
        SDL_SetWindowFullscreen(win, on ? SDL_WINDOW_FULLSCREEN_DESKTOP : 0);
        SDL_ShowCursor(on ? SDL_DISABLE : SDL_ENABLE);
    };
    if (fullscreen) SDL_ShowCursor(SDL_DISABLE);

    if (!initD3D()) return finish(1);

    // 让 FFmpeg 用我们的 D3D11 设备解码，解码表面就能直接给渲染用
    AVBufferRef* hwdev = av_hwdevice_ctx_alloc(AV_HWDEVICE_TYPE_D3D11VA);
    auto* dctx = (AVHWDeviceContext*)hwdev->data;
    auto* d3 = (AVD3D11VADeviceContext*)dctx->hwctx;
    d3->device = g_dev;
    g_dev->AddRef();
    d3->lock = d3dLock;
    d3->unlock = d3dUnlock;
    d3->lock_ctx = nullptr;
    if (av_hwdevice_ctx_init(hwdev) < 0) { fprintf(stderr, "初始化 D3D11VA 失败\n"); return finish(1); }

    std::thread(netDecodeThread, host, port, hwdev).detach();

    bool haveFrame = false;
    int frames = 0;
    auto statT = std::chrono::steady_clock::now();
    double renderMs = 0;
    int fw = 0, fh = 0;
    std::string title;
    bool wasConnected = false;
    auto lastBeat = std::chrono::steady_clock::now();

    while (!g_quit) {
        // ---- 每轮（至少每 100ms）：心跳、标题、防休眠、显卡设备检查
        auto now0 = std::chrono::steady_clock::now();
        if (now0 - lastBeat >= std::chrono::seconds(1)) {
            lastBeat = now0;
            if (g_connected) sendAck(4, 0); // 让 Mac 知道我们还在（Mac 5 秒收不到就会断开）
            if (deviceLost(g_dev->GetDeviceRemovedReason()))
                relaunchSelf(host, port, vsync, SDL_GetWindowFlags(win) & SDL_WINDOW_FULLSCREEN_DESKTOP);
        }
        bool connected = g_connected;
        if (connected != wasConnected) {
            wasConnected = connected;
            // 串流期间阻止 Windows 自动休眠/关屏（与视频播放器相同）；断开后恢复正常
            SetThreadExecutionState(connected ? (ES_CONTINUOUS | ES_DISPLAY_REQUIRED | ES_SYSTEM_REQUIRED) : ES_CONTINUOUS);
        }
        std::string t = connected ? (fw ? "ScreenStream " + std::to_string(fw) + "x" + std::to_string(fh) : "ScreenStream 已连接")
                                  : "ScreenStream - 正在连接 " + host + " …";
        if (t != title) { title = t; SDL_SetWindowTitle(win, title.c_str()); }

        SDL_Event ev;
        if (!SDL_WaitEventTimeout(&ev, 100)) continue;
        bool resized = false;
        do {
            if (ev.type == SDL_QUIT) g_quit = true;
            else if (ev.type == g_frameEvent) haveFrame = true;
            else if (ev.type == SDL_WINDOWEVENT && ev.window.event == SDL_WINDOWEVENT_SIZE_CHANGED) resized = true;
            else if (ev.type == SDL_MOUSEBUTTONDOWN && ev.button.clicks == 2) {
                if (!(SDL_GetWindowFlags(win) & SDL_WINDOW_FULLSCREEN_DESKTOP)) setFullscreen(true);
            } else if (ev.type == SDL_KEYDOWN) {
                SDL_Keycode k = ev.key.keysym.sym;
                Uint16 mod = ev.key.keysym.mod;
                bool fs = SDL_GetWindowFlags(win) & SDL_WINDOW_FULLSCREEN_DESKTOP;
                if (k == SDLK_q && (mod & KMOD_CTRL) && (mod & KMOD_SHIFT) && (mod & KMOD_ALT)) g_quit = true;
                else if (k == SDLK_F11) setFullscreen(!fs);
                else if (k == SDLK_1 && g_texW && !fs) {
                    // 1:1 物理像素：按 窗口逻辑尺寸 / 客户区像素 换算
                    int ww, wh, pw, ph;
                    SDL_GetWindowSize(win, &ww, &wh);
                    clientSize(pw, ph);
                    double s = (double)pw / ww;
                    SDL_SetWindowSize(win, (int)(g_texW / s), (int)(g_texH / s));
                }
            }
        } while (SDL_PollEvent(&ev));

        if (resized) {
            resizeSwap();
            if (!haveFrame && deviceLost(render(nullptr, vsync)))
                relaunchSelf(host, port, vsync, SDL_GetWindowFlags(win) & SDL_WINDOW_FULLSCREEN_DESKTOP);
        }
        if (!haveFrame) continue;
        haveFrame = false;
        AVFrame* f;
        {
            std::lock_guard<std::mutex> lk(g_mtx);
            f = g_latest;
            g_latest = nullptr;
        }
        if (!f) continue;

        auto t0 = std::chrono::steady_clock::now();
        uint64_t capUs = (uint64_t)f->pts;
        fw = f->width;
        fh = f->height;
        HRESULT phr = render(f, vsync);
        av_frame_free(&f);
        if (deviceLost(phr)) relaunchSelf(host, port, vsync, SDL_GetWindowFlags(win) & SDL_WINDOW_FULLSCREEN_DESKTOP);
        sendAck(2, capUs);
        renderMs += std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - t0).count();
        frames++;

        auto now = std::chrono::steady_clock::now();
        double dt = std::chrono::duration<double>(now - statT).count();
        if (dt >= 1.0) {
            int dropped, n;
            double dec;
            {
                std::lock_guard<std::mutex> lk(g_mtx);
                dropped = g_dropped; n = std::max(g_decN, 1); dec = g_decMs / n;
                g_dropped = 0; g_decN = 0; g_decMs = 0;
            }
            printf("显示 %.1f fps | 解码 %.2f ms | 拷贝+绘制+呈现 %.2f ms | 渲染丢帧 %d\n",
                   frames / dt, dec, renderMs / frames, dropped);
            frames = 0; renderMs = 0; statT = now;
        }
    }

    // 解码线程可能阻塞在 recv 上，直接退出进程即可
    SDL_DestroyWindow(win);
    if (g_fatal) finish(1);
    SDL_Quit();
    TerminateProcess(GetCurrentProcess(), 0);
    return 0;
}
