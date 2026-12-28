# OmniStage Mac 空间音频接收端 — OST/1

原生 Mac 界面接收 Windows 捕获的对象 PCM、空间属性和生命周期，经 Apple AUSpatialMixer 渲染，再通过 Core Audio HALOutput 输出。仅支持最新版 **OST/1**；旧版 WSOB 接收程序和兼容入口已移除。

## 启动

```sh
./build-app.sh
open "dist/Spatial Audio Receiver.app"
```

1. Windows 启动最新 OST sender，监听 TCP **47186**。
2. Mac 点击“发现局域网发送端”，或填写 Windows 私网 IPv4 与端口。
3. 从 Windows 复制 64 字符 hex 配对密钥，粘贴到 Mac 的安全输入框。无需把密钥发到聊天。
4. 连接并完成双向 HMAC 认证。勾选保存时，认证成功后写入 Mac 钥匙串；不会写入日志、命令行参数或普通偏好设置。
5. 在 Windows 点击“确认连接并发送”。Mac 在此之前等待 HELLO，不播放会话音频。

应用支持 Bonjour `_omnistage._tcp.local.` 和 UDP 47185 发现。发现结果不作为可信身份；连接仍需验证服务端证明及已保存的 device_id。仅允许私网、链路本地和回环 IPv4。OST 提供认证与完整性保护，**不加密音频传输**。

## 输出配置

每次连接读取系统默认播放设备、实际输出声道数、首选扬声器布局和硬件采样率，不按设备名称猜测布局。AUSpatialMixer 使用相同扬声器布局，HALOutput 按声道顺序输出。

当前设备配置经本机校验为 `Dolby_5.1.2`：L、R、C、LFE、Ls、Rs、Ltm、Rtm，8 声道、48 kHz。默认设备或布局改变后重新连接。设备硬件采样率与源端 48 kHz 不同时，对输出重采样并叠加时钟补偿。

- Windows XYZ 映射为 Apple 方位角 `atan2(x,-z)`、仰角 `atan2(y,hypot(x,z))`，距离为原始半径（上限 10000 米）。原点距离保留 0，不再强制变成 1 米；这与本机 Wine spatial 的参数换算一致。
- 已知静态声道使用与本机 Wine spatial 一致的标签与 AmbienceBed 总线渲染，不再绕过空间渲染直接灌入相似输出标签。未知单比特 Bed 类型保留在传输校验中并静音，不猜测其位置。完整 Bed 仍待逐声道实机校准。
- LFE 独立输出；设备没有 LFE 时省略，不自动混入左右声道。
- 只施加一次 `effective_gain`，未知增益或动态位置静音。关闭额外距离衰减与混响，不做归一化。
- NaN/Inf 等原始位模式在传输层原样校验；渲染层静音包含非有限采样值的对象，避免送入音频设备。

## 协议和缓冲

先验证握手和每条记录的 HMAC，再解析/解压。使用标准 zlib 容器解码 shuffle32-zlib1，限制输出长度、流结束和尾随数据，检查每条 PCM SHA256 与 END 累计摘要。协议以 [OST_PROTOCOL.md](OST_PROTOCOL.md) 为准；随包参考代码在 `Reference/OST/`。其中 `PROTOCOL.md` 仅作为 OST 引用的基础音频元数据语义说明。

纯 TCP 读取、认证/解压、空间渲染和音频回调分开运行。独立读取线程只收完整封装并放入有界 FIFO，不等待 JSON、HMAC、解压、UI 或渲染。两个队列均采用固定容量与常数时间入队/出队；过载明确结束会话。按 stream_id / start_frame 维持同步；空对象周期仍推进 frames。固定目标缓冲 100 ms，时钟补偿范围 ±0.5%。欠载会记录并重建播放基准。默认低延迟模式下，播放积压超过 300 ms 时仅清理设备队列中的过期播放音频，并记录 `playout_skipped_frames/ms`；所有传输 PCM 仍完整认证、解压和累计校验，`transport_dropped=0`。关闭界面的“播放积压时追赶实时进度”（CLI 使用 `--strict-playout`）会恢复超限结束会话。处理年龄超过 150 ms 或入口资源超限仍会结束；默认待渲染内容时长上限 750 ms，严格模式为 150 ms。ERROR/异常断线清理旧会话后重新认证；界面可选择自动重连。配对错误停止重试，等待用户核对密钥。

## 诊断与测试

界面保留静态声道标签、发送端队列、实际接收队列、待播放缓冲、处理耗时和会话日志。数字与日志每 2 秒统一刷新，取消动态电平、缓冲曲线、日志自动滚动及状态过渡动画。`decode_ms` 表示记录 HMAC、解压与校验耗时。网络字节率按实际线数据计数。Windows QPC 与 Mac 时钟原点不同，不能直接相减计算绝对单向延迟；`source_transport_excess_ms` 只表示相对本会话最佳观察值的增加量。播放缓冲不是端到端听感延迟。

```sh
python3 Tests/ost_integration.py
.build/ost-receiver --test-layout
.build/ost-receiver --benchmark
```

集成测试使用随包 Python 参考发送端和临时随机密钥，涵盖认证、错误身份/密钥、篡改/重放、压缩边界、位模式、PCM 校验、多声道播放，以及 1000 周期 / 61,440,000 字节合成非零 PCM 回放。它不是 Windows 游戏实测。布局测试会向默认设备短暂发送低幅度测试信号。

命令行位级校验（不播放，密钥在终端隐蔽输入或从钥匙串读取）：

```sh
./build.sh
.build/ost-receiver 192.0.2.1 47186 --verify-only
```

命令行播放使用 `./run.sh`。请勿同时运行界面和 CLI 连接同一 sender。密钥不应出现在 shell 参数或日志中。

界面日志：`~/Library/Logs/SpatialAudioReceiver/interface.log`。关闭窗口会退出应用并停止接收进程。源码入口为 `App/ReceiverApp.swift`、`App/PairingDiscovery.swift`、`Sources/OST.swift` 和 `Sources/main.swift`。

真实新版 Windows 游戏捕获、长时间多声道播放、完整 Bed 校准和端到端听感延迟仍需配对后实测。

## 应用日志自动维护

应用日志保留 7 个自然日，单文件上限约 2 MiB，总量上限约 10 MiB。跨天或达到单文件上限时轮换；启动时、每小时及写入/轮换时检查过期和容量，优先删除最旧的应用归档日志。只维护 `~/Library/Logs/SpatialAudioReceiver/` 内的 `interface.log` 和本程序生成的 `archive-*.log`，不删除其他文件或开发工作区日志。文件写入与清理在后台串行队列执行，不阻塞 UI/音频线程。界面内仅保留最近 120 条日志。

维护测试：

```sh
xcrun swiftc -swift-version 5 -parse-as-library App/LogStore.swift Tests/LogStoreTests.swift -o .build/logstore-tests
.build/logstore-tests
```

## Wine spatial 方向对照

```sh
python3 Tests/compare_wine_spatial.py
```

测试从本机 `wine/dlls/winecoreaudio.drv/coreaudio.c` 提取实际坐标换算与声道标签映射函数：15 个动态位置逐项比对，离线验证前后、左右、高度、原点和独立 LFE；12 类 Bed 与独立单总线 Wine 标签 AmbienceBed 渲染结果逐声道对照。原点对象曾被错误地强制设为 1 米并送往后方，现已修正。测试不输出声音。当前 5.1.2 布局没有独立后环绕/后顶部扬声器，相关方向会由原生 mixer 分配到现有声道，不能按“必有一个独占声道”判断方向。

与 Wine 有意保留的区别：接收端禁用额外距离衰减，避免叠加游戏 PCM 自带衰减；Wine 本地动态路径启用此效果。网络采集端坐标本身与游戏已知方向的对应仍需真实场景校准，离线验证不代表捕获坐标及下游物理扬声器链路均已校准。

## TCP ACK / 反压诊断

每条连接标记响应型音视频服务（SO_NET_SERVICE_TYPE / NET_SERVICE_TYPE_RV），请求 1 MiB 的接收缓冲并读取实际结果，启用 macOS 的 `TCP_SENDMOREACKS`（每两个数据包确认一次）和 `TCP_NODELAY`；未修改系统全局 sysctl、路由或防火墙。播放目标仍是 100 ms，增大 socket 窗口不代表提高播放目标。网络持续过慢/应用实际积压超过上限时仍然结束会话。

新增指标：`reader_idle_max_ms` 是读取线程两次读操作之间的最长空档，`socket_queue_max_ms` 是完整封装等待认证解码的最长时间，`decode_max_ms` 是区间内认证解码峰值。TCP 内核统计包括接收窗口和乱序字节数。Mac 端 RTT 统计不等于 Windows 测得的 ACK 等待时间，也不能据此推算单向延迟。

```sh
python3 Tests/ost_integration.py decode_stall
```

测试通过在位级校验模式中暂停解码 600 ms，模拟 100 Hz、61,440 字节/周期的不可压缩输入，确认纯 TCP 读取不会随解码暂停、发送端写入不超过 100 ms 且全量摘要一致。这是本机回环故障注入，不是 Wi-Fi 或 Windows ACK 实测；播放模式不允许保留 600 ms 的旧音频。

播放过载边界从 220 ms 调整为 300 ms，以容纳已观测的突发到包；目标仍为 100 ms，不提高为 300 ms 固定延迟，也不放宽接收处理的 150 ms 年龄限制。

播放恢复测试：`python3 Tests/ost_integration.py playback_burst playback_burst_strict`。在模拟 260 ms 发送停顿及突发恢复时，低延迟模式显式记录跳过的过期播放并继续至全量 SHA256 匹配的 END；严格模式明确终止。播放跳过不是网络丢包，不能把它统计成“完整播放了所有源帧”。

## 欠载计数

`underruns` 仅在计划播放余量已耗尽（≤0 ms），或写入时发现硬件游标已经越过提交位置时增加。0–15 ms 的正余量单独记入 `low_buffer_events`，不当作真实欠载，也不立即重置播放基准。早期版本把这些安全余量预警算成欠载，因此历史计数不等于实际断音次数。

恢复时使用两段内存清零与短淡出处理环形缓冲，避免持锁逐采样遍历整个 2 秒缓冲。在本机 8 声道无声测试中，恢复临界段 P95 约 0.046 ms；这不是端到端延迟指标。

```sh
.build/ost-receiver --test-recovery
```
