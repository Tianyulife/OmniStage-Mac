# OmniStage Spatial Transport — OST-L2/1

当前实时空间音频传输使用纯二层 Ethernet，EtherType **0x88B5**。仅允许雷电网卡，无 IP、UDP、TCP 报头，无端口，无 mDNS/UDP 发现，无密钥，无音频 ACK 或重传。Float32 PCM 不压缩。

## 架构与平台

[Windows v1.3.0](https://github.com/Tianyulife/OmniStage-Windows) 使用原生 C++ 采集和 Npcap 批量发送。同一音频周期的分片可批量提交给驱动，每帧仍使用下述 OST-L2/1 格式。

HELLO 必须声明 `independent_pcm_stream=1` 和 `timing_model=audiodg-callback-v1`。两路都以回调进入时间作为 QPC，接收端不增加单独的 PCM 等待时间。流 1 为普通 PCM，其他流为空间对象流。接收端按共享 QPC 时间轴对齐各流。对象流可省略空闲时段，恢复时单独重新对齐，不重置 PCM 流。

Mac v0.5.0 使用系统 libpcap / BPF 收发。独立捕获进程完成分片重组，用户进程通过 AUSpatialMixer 和 Core Audio HALOutput 渲染。两端运行均无需 Python。

参考 anemll-thunderbolt-BFP 的原始帧/libpcap测试架构；该项目原来仍构造IP/UDP，本实现按要求删除这两层，并非与其原始UDP封装兼容。参考：[项目](https://github.com/Anemll/anemll-thunderbolt-BFP)、[Npcap API](https://npcap.com/guide/npcap-api.html)、[immediate mode](https://npcap.com/guide/wpcap/pcap_set_immediate_mode.html)。

## 雷电限制与启动

Windows 安装 Npcap 后启动 `OST-Gum-Batch.exe`，选择已连接的雷电接口并监听。Mac 在原生应用中选择对应雷电端口或仅包含雷电端口的网桥，点击连接并授权 BPF 捕获。Windows 核对接收端 MAC 后点击“确认连接并发送”。详见[安装与连接](README.md#安装与连接)。

仅在可信链路使用。MAC 和会话 ID 用于过滤，不能验证身份。多端口网桥可能连接其他设备。

## Ethernet 与分片头

不启用Jumbo，Ethernet payload固定上限1500字节，完整帧≤1514字节（不含NIC添加的FCS）；无需手工改MTU。先发标准14字节Ethernet II头：

| 字段 | 字节 | 规则 |
|---|---:|---|
| destination MAC | 6 | 发现用ff:ff:ff:ff:ff:ff，音频与控制回复单播 |
| source MAC | 6 | 本机雷电网卡真实单播MAC |
| EtherType | 2 | 大端0x88B5 |

随后56字节OST-L2头，格式 `!4sBBH16sQIIIHHQ`，整数全大端，无隐式padding：

| 字段 | 字节 | 规则 |
|---|---:|---|
| magic | 4 | ASCII OSTL |
| version | 1 | 1 |
| kind | 1 | 1 DISCOVER、2 OFFER、3 START、4 DATA、5 PING、6 PONG、7 STOP |
| flags | 2 | 0 |
| session | 16 | 会话UUID原始字节；DISCOVER全零 |
| sequence | 8 | DATA用内层OST记录序号；控制当前为0 |
| total_bytes | 4 | 重组后消息长度，1…4194324 |
| fragment_offset | 4 | fragment_index × 1444 |
| fragment_crc32 | 4 | zlib CRC32，仅当前分片payload |
| fragment_index | 2 | 从0开始 |
| fragment_count | 2 | ceil(total_bytes / 1444) |
| timestamp_ns | 8 | 当前消息发送端单调纳秒时间，同条消息所有片一致 |

分片payload最大 **1444** 字节，实际片长=min(1444,total_bytes-offset)。Ethernet尾部padding不属于payload，按total/offset忽略。控制消息只能一片，UTF-8 JSON；DATA可多片。

重组键为source MAC + session + sequence + kind。检查total/index/count/offset和CRC，允许乱序与完全相同的重复片，拒绝冲突片。原始MAC、session和目标MAC须匹配所选会话。

重组最多16条、8MiB，缺片50ms后丢弃；完整记录立即交付，不等待50ms、不等待前一条记录。更高序号完成后，较低记录视作迟到，不回放。应用应按start_frame处理缺口；不是可靠顺序字节流。

## 纯二层设备发现和会话

1. Mac每500ms发送DISCOVER，session全零，payload：
   `{"protocol":"OST-L2/1","transport":"thunderbolt","nonce":"随机UUID小写32hex"}`。
2. Windows在雷电接口收到后产生session UUID，单播OFFER，payload包含同nonce、protocol、transport、pcm=float32-le、compression=raw、record_protocol=OST/2。
3. Mac校验nonce，选定源MAC和session，发送START，payload=`{"nonce":"同nonce"}`。START冗余发送3次。Windows仅接受与最近2秒OFFER匹配的START；最多保留8个待接收端。
4. 双方每250ms发送PING，payload=`{"echo_ns":"本端单调纳秒整数的十进制字符串"}`；对端原样回PONG。用本机收到PONG时间减原始时间得到RTT。控制线程独立于Windows人工确认与音频发送。
5. 有效PING/PONG连续3秒未到，认为链路失活并停止捕获/发送。STOP payload含reason，表示主动结束。

PING/PONG仅保活/测RTT，不确认任何音频序号，不触发重传。没有音频接收窗口、滑动ACK或拥塞重发队列。控制流和音频都使用同一EtherType。

## DATA中的OST记录

内层沿用OST/2的消息与空间对象格式，用于保留现有Mac空间渲染接口；**这里不是TCP**。一条DATA消息重组为一条完整OST/2记录。

内层20字节头 `!4sHHIQ`：
magic=ASCII OST2，version=2，kind=1 HELLO / 2 QUANTUM / 3 END / 4 ERROR / 5 HEARTBEAT / 6 STREAM_EVENT，payload_bytes为随后字节数，sequence与外层一致。

内层payload=`uint32 BE json_bytes + UTF-8 JSON + 原始PCM`，无HMAC/tag。JSON保留字段：
```json
{"_ost":{"codec":"raw","pcm_bytes":61440,"sha256":"PCM的SHA256小写hex"}}
```

L2版只发送raw，不重排、不调用zlib、不改变Float32位模式。保留静音、零增益、负零、NaN payload等原始位。不再发送压缩格式。CRC/SHA用于校验，不提供认证或加密。

首条是HELLO；HELLO和END会各发送3份相同记录（序号不变），用于减少单次控制丢失。QUANTUM永不重传。接收端去重，不可重复渲染。HELLO若全部丢失，当前参考端要求重连；其他空间生命周期变化需接收端结合完整对象快照恢复，不把缺片当连接错误。

## 实时队列与丢失语义

发送最多8条记录、8MiB PCM。主机入口50ms、捕获年龄250ms内提交；过期或拥塞时丢弃旧QUANTUM，部分注入的过期记录也不续传，接收端按分片超时丢弃。控制消息有500ms期限。捕获IPC本身仍保留有界信用与独立确认，不等待音频网络ACK。

无损是**已完整收到的PCM位级一致**，不保证网络无丢包或全部音频最终送达。丢失周期应按start_frame补静音或由Mac做有界concealment，不能重复上一周期；不要无限等缺片。对象PCM、坐标与增益在同一完整记录里，不能把新空间属性配到旧PCM。

接收队列最多64条且8MiB，超限丢最旧完整记录。统计分别报告发送过期/部分发送、重组超时/淘汰、sequence缺口、接收队列丢弃和驱动/协议错误。停止后END的哈希只涵盖完整注入的PCM；收到END但累计哈希不符表示发生丢失，不能报告全量无损验收成功。

## Mac Spatial Renderer 接入

将原TCP读取/认证层替换为libpcap/BPF：过滤 `ether proto 0x88b5`，解析分片、校验、按记录交付，再把原来的JSON与PCM送入现有空间渲染管线。不要替换renderer本身。参考 `l2_receiver.decode_record()` 和 `RawSession.receive_record()`。

独立线程持续读取、重组、校验；渲染实时线程只消费有界队列。若缺失生命周期事件，可用每条QUANTUM里的完整object_id/type/position/gain快照恢复已知对象；源在当前完整周期没有提交的对象按静音处理。跨设备采样时钟漂移补偿仍由Mac播放端处理。

## 音频元数据与生命周期

HELLO 包含 session_id、sample_rate（当前48000）、pcm_format=float32-le、object_channels=1、qpc_frequency（十进制字符串）、audioeng_sha256、coordinates、capture_stage、max_objects_per_quantum=64、max_frames_per_quantum=2048、property_layout、gain_rule、missing_object_rule、silent_object_pruning=false、recommended_buffer_ms=100，以及协议与压缩声明。L2版诊断：sender_queue_target_ms=50、sender_queue_limit_ms=50、capture_age_target_ms=250、capture_age_limit_ms=250。过期音频丢弃，连接保活超时3秒。这些是发送队列期限，不是播放缓冲。

坐标为监听者中心、米、右手系：+X右、+Y上、+Z后方。Mac必须显式转换到自己的renderer坐标系；静态对象position为null，按已校准的type映射。

QUANTUM 的JSON字段：

| 字段 | 定义 |
|---|---|
| stream_id | 本session内渲染流生命周期ID，十进制字符串 |
| quantum | 每流从0开始递增的周期号 |
| start_frame | 每流从0开始的采样帧位置 |
| frames | 此周期每个对象的帧数，当前通常480，最大2048 |
| sample_rate | 当前48000 |
| qpc | 渲染周期进入时QPC，十进制字符串 |
| capture_qpc | 捕获完成时 QPC，必填十进制字符串，不得早于回调入口时间 |
| sender_queue_age_ms | 捕获完成至开始编码的时间，毫秒，仅诊断 |
| objects | 对象描述数组，各对象音频在同一start_frame同时开始 |
| events | 对象生命周期事件数组 |

对象描述字段：

| 字段 | 定义 |
|---|---|
| object_id | 发送端分配的十进制字符串，在此对象已观测生命周期内稳定 |
| source_host / source_id | 源身份诊断信息，按stream和type区分 |
| type | 原始Windows AudioObjectType单比特值；动态=1，Bed映射仍待校准 |
| flags | 属性更新位：1创建、2增益更新、4位置更新、8结束 |
| position / position_known | 缓存[x,y,z]或null；动态位置是否已知 |
| gain / gain_known | 缓存属性增益或null；是否已知 |
| call_gain | 本次提交的增益系数 |
| effective_gain | gain乘call_gain；未知时null，只施加一次 |
| xyz_update / gain_update | 本次显式更新值，无更新时null |
| pcm_offset | 在解压后PCM中的字节偏移；按对象顺序连续排列 |
| pcm_bytes | 此对象字节数，必须等于frames乘4 |
| pcm_null | 源指针为空，发送端以全零Float32块表示 |
| end_after_block | 消费此块后结束该对象 |

未知增益和动态坐标须保留未知状态，可暂时静音/延后该对象，不得替换为伪造的默认状态。PCM可能已含游戏侧衰减与效果，避免重复距离衰减、归一化或施加增益。

events 每项为 event、object_id、reason。object_begin的reason为observed或created，在音频块之前处理；object_end为source_end或recreated，在块之后处理。源ID被重新创建时分配新的object_id。未观测到的旧生命周期无法恢复。

start_frame每周期推进frames，与对象数量无关。某对象未出现在完整周期中则该周期静音，保持缓存状态直至显式结束；不能重播上一块PCM。空objects仍推进时间。OST发送全部已捕获块，缺失对象表示源在此周期未提交。

STREAM_EVENT 含kind=stream、event=begin/end、stream_id、reason、qpc；流结束时清空该流对象。不同流帧原点独立，不能直接顺序拼接；跨流对齐与时钟漂移需单独处理。

HEARTBEAT 含quanta、pcm_bytes。ERROR 含error字符串；错误或断线后清空旧session播放状态。END 含clean、reason、quanta、pcm_bytes、pcm_sha256。SHA256按QUANTUM顺序累计解压后的PCM，不包含JSON。clean=false或连接在END前关闭，表示尾部可能不完整。



## 低延迟测试

`timestamp_ns`是发送端单调时钟。Windows QPC和Mac单调时钟原点不同，**不可直接相减当单向网络延迟**。PING回显计算RTT（含两端用户态调度）；render_to_inject_ms是渲染进入到本机驱动注入完成，不能代表实际播放延迟。

Windows 在解压目录运行 `.\OST-Gum-Batch.exe --selftest` 检查本机采集和合成数据。Mac 在仓库根目录运行 `./build.sh` 和 `.build/ost-l2-capture --test-relay` 检查中继队列。两项测试均无法证明音频已通过雷电送达。

双端测试时先播放普通 PCM，再验证游戏对象。记录同一会话的 RTT、序号缺口、缺片超时、队列丢弃和播放欠载。正常停止后检查 END 的 `hash_match`。校验通过表示收到的累计 PCM 与发送端声明一致，播放端仍可能跳过过期音频。
