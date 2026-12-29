# Fast_MACScreen2Win

把 Mac 的屏幕以 **低延迟、高画质（HiDPI / 4K 60fps）** 实时串流到 Windows 上显示。轻量：Mac 端一个 Swift 文件，Windows 端一个 C++ 文件，没有其它运行时依赖。

适合把 Mac 当主机、Windows 机器 + 显示器当「无线/有线扩展屏」的场景，推荐两台机器用网线直连。

```
Mac                                                          Windows
ScreenCaptureKit ──► VideoToolbox 硬件 HEVC ──► TCP ──► FFmpeg D3D11VA 硬解 ──► D3D11 零拷贝显示
 (NV12 直出)          (无 B 帧, 无缓冲)          ◄── 每帧 ACK（流控 + 测延迟）──    (flip 交换链, 允许撕裂)
```

## 特点

- **原生像素采集**：HiDPI 屏按 backing 像素（例如「看起来像 1920×1080」的 4K 屏 = 3840×2160）采集，鼠标一起采集。
- **全硬件链路**：Mac 用 VideoToolbox 硬件 HEVC 编码；Windows 用 D3D11VA 硬解，解码表面在显卡里直接拷贝 + 着色器转 RGB，不经过内存。
- **不排队**：Windows 每解码完一帧回传 ACK，Mac 限制整条流水线（编码 + 网络 + 解码）最多 2 帧在途，接收端跟不上时在**编码前**丢帧（不破坏参考帧链），延迟不会累积。
- **自动恢复**：Windows 解码出错时自动请求关键帧，一两帧内恢复。
- **休眠 / 断线自动重连**：两端每秒互发心跳，任意一端休眠、断网后都能检测到；唤醒后 Mac 自动重启采集（虚拟屏保留）、Windows 自动重连，无需手动重启程序。
- **自带延迟测量**：时间戳由 Mac 发出、Windows 原样回传，Mac 用自己的时钟算出「采集 → Windows 显示」的真实延迟，无需两台机器对时。
- **内置虚拟屏**：无需 BetterDisplay 等第三方软件，直接创建任意 16:9 / 16:10 分辨率、可选 HiDPI、60–240Hz 的虚拟屏来串流，停止时自动移除。
- **易用**：Mac 双击启动器选择现有屏幕或创建虚拟屏、选择帧率；Windows 双击 exe 输入 IP、选窗口化/全屏（都会记住）。

## 性能参考

在 M2 MacBook Air 上实测（Mac 端本机回环，3008×1692 HiDPI 屏，画面持续变化）：

| 阶段 | 耗时 |
|---|---|
| 采集 → 编码完成 | ≈ 8 ms |
| 5K 屏缩放到 4K 编码 | ≈ 12.5 ms |
| 高码率帧在千兆网上传输（200 Mbps 时 p99 帧 ≈ 490 KB） | ≈ 4 ms |

M2 硬件 HEVC 编码耗时随分辨率变化：约 3K ≈ 8 ms、4K ≈ 12.6 ms、5K ≈ 21 ms（5K 跟不上 60fps，所以默认会把超过 4K 的屏幕缩到 4K）。

> 关于延迟的现实预期：60Hz 下一帧本身就是 16.7 ms，再加上 Mac 合成、Windows 显示器扫描输出/面板响应，**端到端（玻璃到玻璃）通常在 25–40 ms**，与 Parsec / Moonlight 等方案同一量级。个位数毫秒级的端到端延迟在 60Hz 显示链路上是不可能的。

## 系统要求

| | 要求 |
|---|---|
| Mac | macOS 13+，推荐 Apple Silicon（Intel 也可编译，未测试）；Xcode Command Line Tools |
| Windows | Windows 10/11 x64；支持 HEVC 硬解的显卡（约 2016 年以后的大多数显卡，否则用 `--h264`）；Visual Studio 2022+ 或 Build Tools（「使用 C++ 的桌面开发」） |
| 网络 | 同一局域网即可，**强烈推荐网线直连**（千兆即可） |

## 快速开始

### Mac 端

```sh
git clone https://github.com/WilliamAlexanda/Fast_MACScreen2Win.git
cd Fast_MACScreen2Win/mac
./build.sh
```

然后双击 `mac/ScreenStream.command`（可以放到桌面，见下文）：

1. 选择 **「现有屏幕」** 或 **「创建虚拟屏幕」**；
2. 虚拟屏：选择分辨率 → 是否开启 HiDPI；现有屏幕：从列表里选一块；
3. 选择帧率：60 / 65 / 75 / 90 / 120 / 144 / 自定义（1–240）；
4. 终端窗口里会显示 **Windows 端要输入的 IP**，以及每秒的状态；
5. 关闭终端窗口即停止（虚拟屏随之自动移除）。

上次的选择会被记住（保存在 `~/.screenstream_launcher`），下次一路回车即可。

首次运行需要在 **系统设置 → 隐私与安全性 → 屏幕与系统音频录制** 中允许「终端」，然后完全退出终端（⌘Q）再打开。首次有连接时如果提示「是否允许 sender 接受传入网络连接」，点允许。

> 想把启动器放到桌面：在桌面放一个它的替身或符号链接即可（启动器会自动找到原目录里的 sender）：
> ```sh
> ln -s "$PWD/ScreenStream.command" ~/Desktop/ScreenStream.command
> ```

也可以直接用命令行：

```sh
./sender --list                                  # 列出屏幕
./sender --display 0                             # 串流第 0 块屏
./sender --display 1 --bitrate 300               # 指定码率
./sender --virtual 1504x846 --hidpi --fps 65     # 创建「看起来像 1504×846」的 HiDPI 虚拟屏（实际 3008×1692 @65Hz）并串流
```

### Windows 端

1. 把仓库的 `windows` 目录拷到 Windows 上；
2. 在该目录打开任意 cmd，运行 `build.bat`。它会自动切换到 x64 编译环境，并从 GitHub 下载 FFmpeg（[BtbN 预编译 LGPL 版](https://github.com/BtbN/FFmpeg-Builds)）和 [SDL2](https://github.com/libsdl-org/SDL)，然后编译；
3. 得到 `out\` 目录（`receiver.exe` + 所需 dll），整个目录可以拷到任何地方；
4. 双击 `receiver.exe`：

```
请输入 Mac 的 IP 地址（直接回车 = 192.168.x.x）:
显示模式：
  1. 窗口化
  2. 全屏（按 Ctrl+Shift+Alt+Q 退出）
请选择（直接回车 = 2）:
```

IP 和模式会保存在 exe 旁边的 `receiver_last_ip.txt`，下次连按两次回车即可。

## 5K iMac 当扩展屏

`imac/` 是给老款 5K iMac（Intel，macOS 11+，在 iMac15,1 / 2014 年末上实测）写的接收端，分辨率为原生 5120×2880。

1. Mac 上运行 `mac/build.sh` 和 `imac/build.sh`，把 `imac/ScreenStream.app` 拷到 iMac 的「应用程序」；
2. Mac 上双击 `mac/ScreenStream-iMac.command`，选择界面大小（会记住）：1920×1080 图标最大，2560×1440 是 5K 逐像素最清晰。都是 HiDPI；小于 5K 的画面由 iMac 用 Catmull-Rom 放大。命令行等同 `./sender --imac --virtual 1920x1080 --hidpi`。启动后只是待命，iMac 上的 ScreenStream 连上才创建虚拟屏，退出或断线几秒后自动撤掉。走网线不限码率。也可以走 Wi-Fi（iMac 上运行 `open -n -a ScreenStream --args <Mac 的 Wi-Fi IP>`）：连上后先测速约 2 秒，自动选码率和滚动时的分辨率，之后随网络好坏调整，画面静止后仍补到原生清晰度；`--wifi-bitrate 30` 可改为固定上限。注意连接没有密码，同一网络里的人也能连；
3. iMac 上打开 ScreenStream.app。默认连接 `192.168.234.2`，其他地址用 `open -a ScreenStream --args <IP>`。

iMac 上的按键：`D` 切换 直通（延迟最低）/ 合成（保证不撕裂）显示，`Esc` 退出。

原理：画面切成 4×4 块，只编码变化的块（H.264，iMac 核显硬解，独显合成显示）。M2 编码整张 5K 要 35ms 左右，所以大面积变化时临时改发 3200×1800，停下后约 0.1 秒内补回原生 5K。鼠标单独传输，不经过视频编码。

| 参数 | 默认 | 说明 |
|---|---|---|
| `--tiles CxR` | 4x4 | 切块方式 |
| `--motion WxH` | 3200x1800 | 大面积变化时的临时分辨率 |

## 参数

### Mac `sender`

| 参数 | 默认 | 说明 |
|---|---|---|
| `--list` | | 列出屏幕（序号、名称、像素分辨率） |
| `--display N` | 0 | 串流哪块屏（方括号里的序号，也接受 display ID） |
| `--bitrate M` | 200 | 平均码率上限（Mbps）。画面不动时实际只用几 Mbps |
| `--link M` | 1000 | 网线速率（Mbps）；0.1 秒内的峰值不超过它的 90%，避免网线排队 |
| `--fps N` | 65 | 帧率上限（实际不超过屏幕刷新率） |
| `--virtual WxH` | | 创建虚拟屏并串流它；WxH 是「看起来像」的分辨率 |
| `--hidpi` | 关 | 虚拟屏开启 HiDPI（实际像素 = 2 倍） |
| `--refresh N` | 同 `--fps` | 虚拟屏刷新率 |
| `--size WxH` | 原生 | 指定输出分辨率 |
| `--no-cap` | | 不自动把超过 4K 的屏幕缩到 4K |
| `--h264` | HEVC | 用 H.264（Windows 显卡不支持 HEVC 硬解时） |
| `--port P` | 9999 | 监听端口 |
| `--max-inflight N` | 2 | 流水线最多在途帧数 |
| `--llrc` | 关 | 开启 VideoToolbox 低延迟码控（实测在 M2 HEVC 上反而更慢，默认关闭） |

Mac 每秒输出一行状态：

```
发送 57.0 fps | 6.5 Mbps | 编码 8.2 ms | →Win解码完 8.8 ms | →Win显示 9.0 ms (57 fps) | 丢帧 0
```

「→Win显示」= 从 Mac 采集到 Windows 交给显卡呈现的时间（不含 Mac 合成与显示器扫描）。

### Windows `receiver.exe`

命令行用法：`receiver.exe <mac-ip>[:port] [--fullscreen] [--vsync]`（不带参数则进入交互式输入）。

| 快捷键 | 作用 |
|---|---|
| **Ctrl+Shift+Alt+Q** | 退出程序 |
| F11 | 全屏 ↔ 窗口 |
| 双击画面 | 窗口化时进入全屏 |
| 1 | 窗口化时调整为 1:1 物理像素 |

默认不开垂直同步（允许撕裂，延迟最低）；`--vsync` 开启后无撕裂，约多半帧延迟。全屏时隐藏 Windows 鼠标（Mac 的鼠标已在画面里）。

## 虚拟屏 / HiDPI / 帧率

- 虚拟屏使用 macOS 的 `CGVirtualDisplay`（未公开 API，与 BetterDisplay 等工具相同，声明见 `mac/CGVirtualDisplay.h`）。属于进程内资源：sender 退出（包括关闭终端窗口）时系统自动移除。未来 macOS 大版本可能需要适配。
- 启动器内置分辨率：16:9 —— 1280×720、1366×768、1504×846、1600×900、1920×1080、2048×1152、2560×1440、3200×1800、3840×2160；16:10 —— 1280×800、1440×900、1680×1050、1920×1200、2560×1600、2880×1800、3840×2400。
- 开启 HiDPI 时实际像素为 2 倍，例如 1920×1080 HiDPI = 3840×2160。实际像素超过 4K 时会缩放到 4K 以内再编码。
- **采集上限**：M2 上实际宽度 6400 可以（3200×1800 HiDPI），7680 不行（3840×2160 HiDPI 能创建但采集不到），启动器会提示。
- **帧率上限**：M2 HEVC 编码约 3K ≈ 8 ms/帧、4K ≈ 12.6 ms/帧，分别约对应 120fps / 75fps 的上限，超出时自动丢帧，不会累积延迟。现有屏幕的帧率不超过它的刷新率。
- 也可以不用虚拟屏：外接 4K 屏设为「看起来像 1920×1080」，采集到的就是 3840×2160。

## 休眠与断线

- 两端每秒互发心跳：Windows 3 秒收不到任何数据即重连（连接超时 2 秒，持续重试）；Mac 5 秒收不到接收端消息即断开旧连接、等待新连接。
- Mac 休眠 / 屏幕休眠后唤醒：sender 不退出、虚拟屏保留，自动重启采集并补发关键帧；网卡重新初始化导致监听失效时自动重建。
- Windows 休眠后唤醒：自动重连；若显卡设备被重置（D3D device removed），receiver 会用相同参数自动重启自己。
- 有接收端连着时，两端都不会因为「闲置」而自动关屏/休眠（Mac 用 IOPM assertion，Windows 用 `SetThreadExecutionState`，与视频播放器相同）；断开后恢复正常。手动休眠（合盖、开始菜单睡眠）不受影响。
- 手动重启 Mac 端采集：`kill -USR1 <sender 的 pid>`。

## 协议

TCP，小端序：

```
Mac → Win   Hello : "SSTR" | u32 codec (0=H.264, 1=HEVC) | u32 width | u32 height
Mac → Win   Frame : u32 len | u32 flags (bit0 = keyframe, bit1 = 心跳) | u64 captureTimeUs | Annex-B 码流 (len 字节)
                    心跳: len = 0, flags = 2，1 秒内没发过帧时发送
Win → Mac   Ack   : u32 type (1=解码完成, 2=已显示, 3=请求关键帧, 4=心跳) | u32 0 | u64 captureTimeUs
```

## 常见问题

- **Windows 一直「连接 …」**：确认两台机器在同一网段、Mac 防火墙允许 sender、IP 正确。
- **黑屏 / 提示显卡不支持硬解**：Mac 端加 `--h264`。
- **画面细节多时有马赛克**：提高 `--bitrate`（千兆直连可以到 300–500，但每帧更大，传输更久，剧烈运动时会多几 ms 延迟）。
- **连接瞬间或恢复时卡一下**：关键帧在复杂画面上可达数 MB，千兆网上需要几十毫秒，只在连接/出错恢复时出现。
- **编译时 `LNK4272 x64 与 x86 冲突`**：旧版脚本的问题，当前 `build.bat` 会自动切换到 x64 环境。

## License

[MIT](LICENSE)
