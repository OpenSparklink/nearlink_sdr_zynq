# WS63 NearLink 常驻应用

两块 WS63 使用同一份签名应用。上电后 UART0（115200、8N1、CRLF）进入空闲态。G/T 是运行时选择的角色。常规升级只写入应用区；换测试只需要停用当前模式并从同一串口选择下一项。

## 构建

从仓库根目录运行：

```sh
make ws63-check
make ws63-build
```

默认制品为 `build/ws63/nearlink/package/ws63-nearlink.fwpkg`，同目录另存经过核对的 `ws63-liteos-app-sign.bin`。FWPKG 含两个条目：官方 RAM loader 和写到 XIP 地址 0x230000 的签名应用。脚本检查目录、长度、CRC、载荷字节和 SDK 默认应用分区容量。上板时用工程指定的 OpenOCD 读取目标板分区表，仅处理应用区的差异扇区。每个新镜像都从同一个项目注册所需能力；厂商 SDK 1.10.108 的构建改动仅发生在隔离副本中。

## 统一固件烧录

两块 H3863 Pico 可逐块使用 `ws63flash 0.3.1` 的 `--flash` 入口。先确认板卡丝印和未占用的物理串口。使用上面的双条目包，传入 `--baud=921600`，看到 `Waiting for device reset...` 后短按 RESET。工具显示 `Execution Successful` 并复位后，在 UART0 读取 `AT+SLEVERSION` 和 `AT+SLESTATUS`。应得到 `app=nearlink api=1 sdk=1.10.108` 和 `active=idle state=idle`，再换下一块。

包内 RAM LoaderBoot 与常驻 FlashBoot 分属不同阶段。此包只更新应用，保留主备 FlashBoot 与 NV，不能用于整片擦除后的恢复。若出现 `Check loaderboot Fail!`，先核对芯片型号和包内加载器。串口启动检查不包含全片读回。

## 串口操作

`AT+SLEVERSION` 返回应用与接口版本，`AT+SLEHELP` 列出可用命令。`AT+SLEMODE` 选择模式，然后用 `AT+SLESTART` 运行。`AT+SLESTOP` 请求停止，等 `AT+SLESTATUS` 报告 `active=idle state=idle` 后切换。定时套件沿用原 TMR 命令，可直接从 idle 发起。错误收尾会显示 fault，模式占用期间会拒绝竞争的操作。

| 选择 | 模式和参数 |
| --- | --- |
| `AT+SLEMODE=1,0` | 广播，变体 0–3 |
| `AT+SLEMODE=2,1` | 被动扫描，0/1 控制过滤 |
| `AT+SLEMODE=3` | T，广播可连接服务并接受 WRITE，向 G 发 NOTIFY |
| `AT+SLEMODE=4,1` | G，按业务名发现 T，第二参数：`1/2/4`（FT1 1/2/4M）、`11/12/14`（E310 对端 FT2 1/2/4M 16:1 导频）、`21/22/24`（E310 对端 FT2 1/2/4M 4:1 导频，建链后自动设 `MCS6`）；可再追加目标地址 |
| `AT+SLEMODE=5` | 手工 SDK 诊断，运行后开放原生 SLE、SSAP、厂测 AT 命令 |

空闲时可用 `AT+SLEINTERVAL=<slots>` 设置 G 下次连接 E310 时提议的周期。范围为 80–800 槽，每槽 125 µs。用 `AT+SLEINTERVAL?` 查询当前设置，例如 `AT+SLEINTERVAL=400` 对应 50 ms。设置保留到本次开机结束，重启后恢复默认值 200 槽（25 ms）。

双连接台架可在 G 空闲时用 `AT+SLESTARTMIN=<slots>` 选择从接入请求到首事件的最小偏移，单位同为 125 µs，范围 0–1897。非零时，G 在 SDK 原有起始时刻上增加达到该下界所需的最少整槽，同时更新传输指示中的基础时隙顺序号和相对时间。0 使用默认的整组延迟策略。该设置只用于本工程 E310 对端。通过 `AT+SLESTATS?` 的 `resource_refusals` 可查 G 已解析的本端资源受限响应次数；比较前后差值即可跨角色启停核验一次请求。

G/T 启动前可用 `AT+SLESECURITY=1`（默认）选择配对加密，或用 `AT+SLESECURITY=0` 显式选择明文。两端应选择相同策略。加密模式依据认证回调与完整性保护状态开放 SSAP 数据。双方 READY 后，`AT+SLESEND=410042` 发送三个字节；核对对端 RX 和 G 的 WRITE_CONFIRM。用 `AT+SLESTATS?` 查询实际 SSAP 计数。T 可用 `AT+SLEINTEROP=3` 发送三个带序号的互通通知。

双板使用相同镜像时，先查看各自的 `+SLEUSER:LOCAL`。若 SDK 提供相同地址，在空闲态分别执行 `AT+SLEADDR=02534C450031` 和 `AT+SLEADDR=02534C450032`，再启动角色。地址随板走，角色可以交换。例如第一块板作 T 时，第二块板用 `AT+SLEMODE=4,1,02534C450031` 选择该对端。SDK 1.10.108 接受本地管理单播地址并使用 public 类型；应用在启动扫描或广播前设置并读回地址。空闲执行 `AT+SLEADDR` 会在下次 T/G 启动时恢复本次开机覆盖前的地址。配对时 SDK 可能一并保存地址和密钥，需恢复实验前绑定状态时，应恢复相应的 NV。

在同一对板上反复换向做**新配对**实验时，先停止两端并确认 idle。选模式 5 并启动，双方各使用 `AT+SLESETADDR=0,<本板12位地址>`，用 `AT+SLEGETADDR` 核对，再用 `AT+SLEUNPAIR=0,<对端12位地址>` 解除本轮对端绑定。两端均返回 OK 后停止模式 5，用新的 G/T 角色重新连接。该流程只处理指定测试伙伴，无需重启或刷写应用。每轮以两端本次连接的 `AUTH` 成功、`integr=0` 以及对端实际收到数据为通过条件。板测中保留上轮绑定直接换向时，两端仅回报 PAIR，应用持续等待 AUTH。

G 与 E310 完成配对加密并 READY 后，`AT+SLEPHY=12` 请求在线切到 FT2 2M、双向 16:1 导频。普通档位与 G 模式的 PHY 参数相同。在线换档额外支持 `31/32/34`（FT2 1/2/4M），G 发送使用无数据导频的 MCS8，T 发送保留 16:1 导频和 MCS6。用 `+SLEUSER:PHY` 核对双向参数；`AT+SLEMCS?` 读 G 控制器当前的发送描述符。固定 SDK 在有导频时接受 MCS6，在无数据导频时接受 MCS8。换档回调按 G 的实际发送导频调用设置接口，也可用 `AT+SLEMCS=6` 或 `AT+SLEMCS=8` 重设当前档支持的编号。

标记测试在同一已连接的 G/T 上进行。先在 G、再在 T 输入 `AT+SLEMARKER=1`，每个档位尝试一个标记，最大每档 200 个。档位为 FT2 2M/MCS4 和 4M/MCS10。用 `AT+SLEMARKER?` 分别核对 PHY 回调、MCS 设置、T 的提交计数和 G 实收的唯一序号；`AT+SLEMARKER=0` 停止该测试。`AT+TMRRUN` 等厂测定时接口与控制器包数见[定时模块说明](TIMING.md)。

## 两块 WS63 同时连接 E310-T

两端都使用 G 模式，先记录各自地址并在空闲状态设置下表参数。

| 设置 | A | B |
|---|---|---|
| 本机地址 | `AT+SLEADDR=02534C450031` | `AT+SLEADDR=02534C450032` |
| 最小首事件偏移 | `AT+SLESTARTMIN=800` | `AT+SLESTARTMIN=1600` |
| 周期与安全 | `AT+SLEINTERVAL=400`、`AT+SLESECURITY=1` | 同 A |
| 角色与对端 | `AT+SLEMODE=4,2,c2534c450020` | 同 A |

先启动 A，认证成功后再启动 B。两端都报告加密 READY 后发送编号不同的 WRITE。按槽位和序号核对 NOTIFY、WRITE_CONFIRM 及 `AT+SLESTATS?`。两路同时驻留时建议错开应用提交（如间隔约 150 ms）。

退场时分别停止，核对 idle，恢复事先记录的周期和最小偏移，解除本轮指定对端绑定，核实本机地址。无参数 `AT+SLEADDR` 在下一次启动角色时才恢复地址。

## 源码布局

| 目录 | 职责 |
| --- | --- |
| `main/` | 唯一 AT 注册入口、命令解析、选择与占用状态 |
| `modules/discovery/` | 广播、扫描和扫描记录环 |
| `modules/roles/` | G/T 连接、配对、SSAP 收发及固定控制器 ABI 的 E310 适配 |
| `modules/timing/` | 有界厂测、静默与双段发射、原 255 B 厂测缓冲对齐 |
| `modules/marker/` | 连接后 PHY/MCS 切换及应用标记的生成、接收和计数 |
| `modules/native/` | SDK 原生诊断命令及 SLE 栈回调的交接 |
| `modules/diagnostics/` | 保持现有二进制记录布局的 RAM trace |

新增测试时，将逻辑放入对应模块，通过主入口注册命令或模式。涉及射频的模块应有清楚的启动、停止和确认路径，释放占用后再切换。
