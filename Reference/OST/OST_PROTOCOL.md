# OmniStage Spatial Transport — OST/1

Windows 采集原始 Float32 PCM、空间属性与周期信息，局域网发送给 Mac 本地渲染器。运行不使用账号、云端 API、STUN/TURN 或互联网中继；开发依赖安装需下载，打包 EXE 无需联网下载。

## 启动与配对

1. 双击 `dist\ost\SpatialObjectSender.exe`，接受管理员授权。
2. 可选择已有专用局域网网卡的 IPv4；`0.0.0.0` 表示所有 IPv4 网卡。监听期间选择器禁用，停止后可切换再启动。
3. 点击“复制配对密钥”，通过可信方式交给 Mac，保存至 Mac 钥匙串。密钥是64字符hex（256 bit），不要公开或记录到日志。
4. Mac 认证后，在 Windows 核对接收端地址，点击“确认连接并发送”。此前不附加音频引擎。

新端口 TCP **47186**，UDP 发现 **47185**，mDNS UDP **5353**。不会自动修改路由或防火墙；Windows 如询问联网权限，应允许所选专用网络。旧版 WSOB/1 TCP 47184 保留，但与 OST 不兼容，不会自动降级。

源码 GUI：`python sender_app.py`。后端 CLI：管理员运行 `python spatial_sender.py --ost --bind 192.168.x.x`；CLI 持有密钥即授权，无 GUI 人工确认步骤。

身份保存在 `%LOCALAPPDATA%\SpatialObjectSender\ost-identity.json`。含随机16字节hex `device_id`、随机32字节hex `secret`。当前共享一把密钥，尚无逐接收端授权列表。撤销时先停止程序，删除身份文件，再启动并重新配对所有接收端。本地密钥依赖 Windows 用户目录权限保护，不抵抗同用户恶意程序。

## LAN Only 范围

只接受 IPv4 RFC1918（10/8、172.16/12、192.168/16）、169.254/16、回环地址。拒绝公网源地址，暂不支持 IPv6。私有地址检查不能识别访问私网地址的 VPN、NAT 或端口转发，也不保证物理链路独占。需要专用网络时绑定对应网卡，并通过系统路由和防火墙隔离。共用 Wi-Fi 仍可能拥塞；互联网断开不影响同网段传输。

## mDNS + UDP Discovery

mDNS 服务类型：`_omnistage._tcp.local.`。实例：`OST-<device_id前12位>`，重名可自动改名。SRV 端口为 TCP 47186，A 为所选网卡地址。

TXT 字段：`protocol=OST/1`、`device_id`、`name`、`tcp_port`、`pairing=shared-key-hmac-sha256`、`codec=OST-Lossless/1`。Mac 可用 Bonjour / Network.framework 浏览。

UDP：Mac 向网段广播地址 UDP 47185 发送 UTF-8 JSON（≤1024字节）：

```json
{"query":"OST_DISCOVER/1","nonce":"客户端随机串，最长64字符"}
```

Windows 单播回复至请求的来源 IP 和端口：

```json
{"protocol":"OST/1","device_id":"32字符hex","name":"Windows名称","tcp_port":47186,"pairing":"shared-key-hmac-sha256","codec":"OST-Lossless/1","nonce":"原样返回"}
```

Mac 用响应来源 IP 连接 TCP，无需主机名 DNS。丢包随机退避重试；发送端全局每100ms最多回复一次。发现消息不包含密钥，也不能作为可信身份，必须继续认证。

## Local Pairing 握手

共享密钥为随机256bit，不使用短PIN。TCP 连接后先握手，每条消息是 `uint32 BE JSON字节数` + UTF-8 JSON；长度1…2048，服务端认证超时3秒。这不是音频 HEADER。

定义 `K = hex_decode(secret)`；`H(label,T) = hex(HMAC-SHA256(K, ASCII(label) || T))`。nonce/device_id 用小写hex；下文冒号为 ASCII `:`。

1. Windows 生成32字节随机 Ns；`C = ASCII(device_id + ":" + hex(Ns))`。发送 `{"protocol":"OST/1","device_id":"…","nonce":"hex(Ns)","proof":H("server:",C)}`。
2. Mac 校验 protocol、已保存的 device_id（如有）、server proof，失败即断开。生成32字节随机 Nc；`T = C || ASCII(":" + hex(Nc))`。发送 `{"nonce":"hex(Nc)","proof":H("client:",T)}`。
3. Windows 验证 nonce 与 client proof，成功发送 `{"accepted":true,"proof":H("accepted:",T)}`；失败断开，不采集音频。
4. Mac 验证 accepted proof；双方计算 `session_key = hex_decode(H("session:",T))`。
5. 等待 Windows 人工确认，再进入音频记录流。拒绝则关闭连接。

每次连接随机 nonce 防跨会话重放。每条音频记录另有会话 HMAC。提供身份认证与完整性，**没有传输加密或前向保密**，局域网旁观者可能读取音频。密钥从不明文经发现/握手发送；不要以短密码替代随机密钥。

## TCP 音频封装

Windows → Mac 单向发送，Mac 无需逐周期 ACK。启用 TCP_NODELAY，按周期发送，不等待长块。TCP 没有消息边界，必须 read_exact。

20字节 HEADER，`!4sHHIQ`，整数全部大端：

| 字段 | 字节 | 值 |
|---|---:|---|
| magic | 4 | ASCII `OST1` |
| version | 2 | 1 |
| kind | 2 | 1 HELLO、2 QUANTUM、3 END、4 ERROR、5 HEARTBEAT、6 STREAM_EVENT |
| payload_bytes | 4 | HEADER后全部长度，含32字节tag；36…4 MiB |
| sequence | 8 | 从0递增，拒绝间断/重复/重放 |

随后为 `uint32 BE json_bytes` + `UTF-8 JSON` + `packed_pcm` + `32字节二进制tag`。

`tag = HMAC-SHA256(session_key, HEADER || json_length || json || packed_pcm)`。先常量时间验证tag，再解析与解压。

JSON 复用旧音频元数据，新增保留字段 `_ost`：

```json
{"_ost":{"codec":"shuffle32-zlib1","pcm_bytes":61440,"sha256":"解压后PCM的SHA256小写hex"}}
```

对象的 pcm_offset、pcm_bytes、END 累计字节数与累计SHA256，全部指**解压后的PCM**。解码后移除 `_ost` 得到音频元数据。非音频消息也使用此封装，PCM为空、codec=raw、长度0、摘要为空字节串SHA256。

## OST Lossless/1

本项目初始编码规格基于字节重排 + 标准 zlib，不声称是已有行业标准或独立发明算法。每个周期独立压缩，无跨周期字典、预读或额外音频等待。

1. 输入 P 为 Float32 little-endian 的原始字节，长度 N 为4的倍数；不转换为浮点数。
2. 重排 `S = P[0::4] || P[1::4] || P[2::4] || P[3::4]`。
3. 用 **zlib容器（含header和Adler32），DEFLATE level 1** 压缩S；不是gzip或raw DEFLATE。
4. 结果严格小于N时 codec=shuffle32-zlib1，否则 codec=raw 并原样发送P；空输入为raw。
5. 解压前限定 N ≤4 MiB 且为4的倍数；解压最多N+1字节。必须恰好N字节、流正常结束，无尾随数据或未消耗输入。
6. 重排结果分四条 N/4 长度lane：`P[4*i+j] = S[j*(N/4)+i]`。检查P的SHA256。

保留负零、不同NaN payload、无穷大及所有原始位模式。OST 禁用旧版静音/零增益裁剪，所有已捕获对象块均压缩传输并累计校验；没有量化、有损压缩或阈值丢弃。压缩收益依信号变化，随机输入可能无收益，不承诺固定比例。

## 空间信息与 Mac 渲染

stream_id、start_frame、frames、对象生命周期、坐标与增益等基础字段见随包 [PROTOCOL.md](PROTOCOL.md)。该文件标题和TCP封装属于旧WSOB；**OST只复用音频元数据语义，握手与封装以本文件为准**。

HELLO 声明 protocol=OST/1、compression=OST-Lossless/1、pcm_preservation=bit-exact-all-captured-blocks、silent_object_pruning=false。保留源type：1为动态对象，其他单比特值保留为静态/Bed对象类型。当前已验证动态路径和原始类型传递，**完整Bed声道标签映射仍待逐声道校准**，Mac不能猜测未知类型位置。

捕获绑定当前audioeng DLL版本与SHA256，不保证所有Windows游戏兼容；游戏未提交对象无法还原独立声源。扩展metadata reader路径当前明确拒绝捕获，不伪造其字段。

Mac 将网络读取/认证解压与音频实时线程分离：网络线程持续读取，不因renderer、UI或等待播放而阻塞。按stream_id和start_frame放入有界队列，空对象周期也推进frames。effective_gain只施加一次，未知位置不冒充已知值。不同流保持独立时钟，多渲染域同步仍待验证。

位级一致验收点是Mac解压后的PCM与Windows已捕获PCM一致；经过Spatial Renderer后的输出不要求逐位一致。真实Mac Spatial Mixer、完整Bed、长期稳定性和跨设备时钟漂移补偿仍需两端验证。

## 延迟与失败策略

当前通常480帧/48kHz（10ms），始终以metadata.frames为准。队列上限16，捕获年龄150ms上限，单次socket写入100ms超时。网络/接收器持续停顿则明确结束，不静默丢PCM、不无限积压。暂不支持无缝恢复；重连必须新认证与新session。

提交socket的耗时不是实际播放延迟。Mac应测网络队列长度、解码耗时、renderer排队帧数、underrun，并控制接收/播放时钟漂移。固定100ms缓冲不能自动消除漂移。

## 校验参考

本次实现验证：15项单元/传输测试通过；mDNS和UDP发现通过；历史非零样本1000周期/61,440,000字节PCM经网络传输、解压后累计SHA256一致，含元数据与认证标签的线数据30,268,515字节（相对原始PCM减少50.73%）。最近一次回放编码P95为1.621ms，属于同时打包时的本机测量，不能推算Mac听感延迟。

打包EXE已验证本地认证、确认、9个Hook安装、正常撤下及END校验。但本轮实时捕获为0周期/0字节，未通过要求有音频输入的捕获验收；用户选择稍后启动游戏再测。结果保留在 `exe.ost.selftest.json`。当前不宣称新版实时游戏捕获、长时Mac播放或端到端延迟已经验证。

- `python -B -m unittest test_sender test_ost -v`：特殊位模式、压缩边界、篡改/重放、错误密钥、真实TCP分片。
- `python -B verify_ost.py`：无需管理员；mDNS、UDP与历史非零捕获样本10秒100Hz回放，每秒模拟接收停顿50ms，检查累计SHA256。结果 `ost.verification.json`。不是实时游戏或Mac实测。
- Mac便携校验器：将 `ost_receiver.py`、`ost_pairing.py`、`ost_protocol.py`、`object_protocol.py` 放同一目录，用Python标准库运行 `python3 ost_receiver.py 192.168.100.10 --device-id <发现的ID>`，提示中输入密钥，再在Windows确认。该工具只接收校验，不播放声音。

mDNS实现依照 [python-zeroconf ServiceInfo / Zeroconf API](https://python-zeroconf.readthedocs.io/en/latest/api.html)，依赖已纳入EXE；Mac原生端可直接用Bonjour。
