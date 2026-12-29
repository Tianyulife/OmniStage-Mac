# OmniStage Mac · v0.4.0

原生 Mac App 通过雷电原始 Ethernet 帧接收 Windows 普通 PCM 和空间音频对象，经 Apple AUSpatialMixer 和 Core Audio HALOutput 输出到系统默认设备。当前界面只提供 **OST-L2/1**；没有 IP、TCP/UDP、端口、mDNS 或配对密钥入口，不会自动回退 Wi-Fi。

**[下载 Mac v0.4.0 DMG](https://github.com/Tianyulife/OmniStage-Mac/releases/download/v0.4.0/OmniStage-Mac-0.4.0-arm64.dmg)** · [下载 Windows v1.3.0 x64 ZIP](https://github.com/Tianyulife/OmniStage-Windows/releases/download/v1.3.0/OmniStage-Gum-x64.zip) · [Windows 使用说明](https://github.com/Tianyulife/OmniStage-Windows/blob/main/docs/使用说明.md)

## v0.4.0 更新

- 支持 Windows v1.3.0 的独立 PCM 流。空间对象优先跟随普通 PCM 的时间轴，通过微调重采样速率校正漂移。
- 对象流暂停后可单独恢复。对象先到时，根据采集时间差为 PCM 预留最多 15 ms。
- 诊断日志中搜索 `Dual sync` 可查看同步比较次数、最大偏差（输出帧）和 PCM 读取时差。

升级时退出旧版，用 DMG 中的应用替换旧应用。已保存的缓冲设置会保留。发送端未声明独立 PCM 流时沿用原播放逻辑。

## 安装与连接

用支持雷电网络的 Thunderbolt 线缆直连两台可信设备。先调低两端音量，确认雷电接口已上线。

- **Windows x64** 安装 [Npcap](https://npcap.com/)，默认播放设备使用 48 kHz Float32 共享模式。退出旧发送端，将 ZIP 完整解压到新目录，保留配套文件。
- **Apple Silicon Mac** 需要 macOS 14 或更高版本。打开 DMG，将应用拖入“应用程序”，选好系统默认输出设备。应用使用临时签名，未经 Apple 公证，首次启动可能被系统拦截。

1. Windows 启动 `OST-Gum-Batch.exe`，选择雷电网卡并开始监听。首次连接建议关闭游戏对象模式，先测试普通 PCM。
2. Mac 选择已连接的雷电接口（例如 en2），或只有雷电成员的网桥。普通网卡会被拒绝。
3. 选择播放缓冲（默认 10 ms，可选 5/10/20/30/40/60/100 ms），再选择 Mac 输出缓冲（可选 32/64/128/256/512 帧，默认 64 帧）。升级会保留已保存的档位，断开后可修改。48 kHz 下这五档的回调周期依次约为 0.67、1.33、2.67、5.33 和 10.67 ms。连接时先显示设备报告值。播放期间约每秒统计一次实际回调，界面显示实测帧数，发生不匹配时显示次数。橙色表示回调缺失或帧数不符。日志可搜索 `HAL callbacks`。此设置不改变发送端每包帧数。点击连接，系统弹出管理员授权。BPF 捕获进程需要此权限；界面及空间渲染进程仍以当前用户运行，不修改 `/dev/bpf*` 权限，不安装常驻服务。
4. 在 Windows 核对 Mac 接收端 MAC 后，点击“确认连接并发送”。Mac 日志会显示双方 MAC 和会话。

5. 播放音频确认有声。如需游戏空间对象，在 Windows 停止监听、启用游戏对象模式，再重新监听并连接。播放支持空间音效的内容，确认发送端显示“空间对象 + PCM”。对象采集的系统版本要求见 Windows 使用说明。不满足要求时可关闭对象模式使用普通 PCM。

多端口雷电网桥不一定是物理独占链路，优先选择实际接线对应的 enX。未授权时 macOS 可能隐藏 MAC，界面显示“授权后读取本机 MAC”；不使用占位 MAC 发包。

## 从源码启动

在 Mac 安装 Xcode 命令行工具后，从仓库根目录执行以下命令。运行 `./build-dmg.sh` 可另行生成安装镜像。

```sh
./build-app.sh
open "dist/OmniStage spatial receiver.app"
```

## 接收实现

- 系统 libpcap/BPF，`pcap_create`、immediate mode、4 MiB 内核缓冲，过滤 EtherType `0x88B5` 和本机发出的帧；独立收发句柄。MTU 1500，分片 payload 1444 字节。
- 发现广播 DISCOVER，每 500 ms 重试；验证 OFFER 的 nonce、协议、raw/Float32 格式，绑定对端 MAC 和 session。START 发送三份。仅当前会话、当前源/目标 MAC 的数据进入重组。
- 分片 CRC32、编号/偏移/总长/时间戳一致性校验，按偏移直接写入重组缓冲，复用不超过 256 KiB 的同尺寸缓冲，支持乱序和相同重复片。重组上限 16 条 / 8 MiB，50 ms 超时，不等待前一条缺片记录。完成高序号后忽略迟到低序号和重复记录。
- 独立网络进程持续读取、重组；完整记录队列上限 64 条 / 8 MiB，拥塞时丢弃旧记录。通过匿名管道把完整记录及本地接收时间交给当前用户的渲染进程。渲染不会阻塞 BPF 读取。
- OST/2 记录边界和内外 sequence 检查；只接受 raw Float32 LE，逐块 SHA256 校验，无压缩、HMAC 或密码认证。MAC/session 只用于过滤，不提供身份认证或加密。
- 每 250 ms PING/PONG，3 秒无有效回应失活；RTT 来自同一台 Mac 的单调时钟回显，不将 Windows 时间戳直接减 Mac 时间当作单向延迟。PING 不确认音频，不触发重传。
- `start_frame` 缺口留静音，不重复上一块。小缺口推进输出时间线，超过 250 ms（按发送端 48 kHz 计算为 12,000 帧）则重新锚定至所选播放缓冲。多流欠载、提交超时或大缺口仅恢复受影响的流，保留其他流已混合的音频。整体积压追赶仍作用于共享输出。L2 播放积压上限为 max(目标 + 40 ms, 80 ms)，超过同一时限的陈旧周期跳过播放；完整收到的 PCM 仍计入 END 校验。QUANTUM 的完整属性快照恢复对象状态，遗漏生命周期事件不会导致永久等待。
- 日志记录 L2 RTT、sequence 缺口、缺片超时、中继队列深度（每秒采样）、队列丢弃、播放缓冲和解码耗时。播放跳过时长包含各流过期音频的累计时长和共享输出追赶时长，多流同时过期时可能超过实际静音时长。收到 END 后报告 `hash_match`；false 表示收到的累计 PCM 与发送端声明不同，不宣称全量无损验收。

断开时停止用户渲染进程，特权捕获进程检测该 PID 消失后退出；App 意外退出也会关闭管道使捕获进程结束。不改变系统 IPv4/IPv6 配置，网络仍可用于其他应用。

## 缓冲与诊断

已连接但无声时，先检查 Windows 发送静音和音量，再检查 Mac 默认输出设备和音量。断音时，对照 Windows 的过期、溢出计数与 Mac 同一时段的缺片、欠载记录。

v0.4.0 的捕获、中继、管道转发和播放线程分别申请 Mach 实时调度。日志中搜索 `L2 Mach RT`，`verified` 表示系统回读参数与请求一致，`unverified` 表示未能确认。若请求被拒绝，线程继续使用 QoS 调度。

默认开启「自适应缓冲与积压追赶」。欠载后目标每次增加 10 ms，每秒最多增加一次，额外缓冲最多 40 ms，界面目标不超过 100 ms。连续 10 秒无欠载后，目标每 5 秒降低 5 ms，直到恢复所选值。关闭此开关使用固定目标，积压超过上限时终止会话。

接收状态每约 1 秒统计一次，界面主要指标约每 5 秒更新一次，连接状态和回调异常即时显示。点击「打开诊断日志」可查看详细数据。日志中的对象输入峰值按流 ID、对象 ID 和类型统计，最多记录 128 项。仅统计进入渲染的周期。LFE 对象块数为 0 表示该区间没有收到进入渲染的 type 16。输入为零时检查发送端，增益后为零时检查对象增益和无效数据。输出为 n/a 表示设备没有独立 LFE。输出取自 HAL 回调，与输入有缓冲时间差，不能按单个区间判定丢音。

动态对象暂时缺席时保留映射，显式结束时释放。64 路全占用时只回收本周期没有出现的最久未用对象。输入分配优先使用空闲时间最长的通道，复用前重置该输入的空间状态。接收端逐块检查对象 PCM 长度、顺序和连续覆盖范围。

## 渲染与输出

接收器不再额外调节主音量或静音，旧版保存的音量设置不再生效。播放前请确认系统或外接设备的音量。

每次连接读取系统默认输出设备的声道布局、顺序及采样率。现有 `Dolby_5.1.2` 为 8 声道：L、R、C、LFE、Ls、Rs、Ltm、Rtm。保留 Core Audio HALOutput 多声道链路与采样时钟漂移补偿。

Windows 动态坐标转换为 `atan2(x,-z)` 方位角、`atan2(y,hypot(x,z))` 仰角。静态 Bed 已覆盖 Windows 的全部 17 种已定义类型，使用本地 Wine 相同的标签、底部坐标和 AmbienceBed 总线；LFE 独立。四个底部类型 8192/16384/32768/65536 使用明确的 Core Audio 直角坐标，131072 使用 CenterSurround；Windows 元数据中的未知 position 不会被改写。当前 5.1.2 没有底部和后中置实体扬声器，交由原生混音器折叠到现有扬声器，而非静音丢弃。额外距离衰减及混响关闭，effective_gain 仅施加一次。未知坐标/增益、非有限采样值在渲染层静音，传输层保留原始位模式。完整物理扬声器链路和逐声道 Bed 校准仍需实机验证。

## 检查

```sh
./build.sh
xcrun swiftc Sources/AudioScheduling.swift Tests/AudioSchedulingTests.swift -o .build/scheduling-tests
.build/scheduling-tests
.build/ost-l2-capture --test-relay
.build/ost-receiver --test-recovery
.build/ost-receiver --test-device-frames --device-frames 32 --monitor-callbacks  # 独立检查 10 秒
xcrun swiftc -I Sources/CZlib Sources/L2Protocol.swift Tests/L2ProtocolTests.swift -o .build/l2-protocol-tests -lz
.build/l2-protocol-tests
.build/ost-receiver --test-object-recovery
.build/ost-receiver --test-bed-coverage
.build/ost-l2-capture --list
```

原生测试覆盖线程调度、分片重组、CRC、乱序、重复片、超时、缓冲复用、对象恢复和静态声道渲染。双机雷电传输仍需实机验证。

当前规范见 [OST_PROTOCOL.md](OST_PROTOCOL.md)。`Reference/` 中的历史资料仅供对照，文中提及的旧脚本不随仓库提供。

日志保存在 `~/Library/Logs/SpatialAudioReceiver/`；按 2 MiB 轮转、总量 10 MiB、保留 7 天。

播放缓冲仅代表 Mac 内部排队。设备回调大小、发送端捕获/编码及 Dolby 后续链路仍会增加听感延迟，RTT 不能直接作为单向或端到端延迟。建议先用 10 ms 和 64 帧。若频繁欠载，可将播放缓冲提高到 20 或 40 ms，输出缓冲提高到 128 或 256 帧。

17 类 Bed 已以离线原生渲染验证：新增 5 类非零输出、左右前后分布、后中置双环绕折叠、增益仅施加一次、不泄漏至 LFE、多个同类对象只叠加一次。独立 Wine 标注/坐标参考一致，原有 12 类与修改前绝对能量一致。测试不创建 HALOutput、不播放测试信号；实际物理声场听感仍需实机逐声道验证。
