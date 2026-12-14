# E310 PL I/O 与 PHY 驱动

生产设备树使用 `sle,phy-frame`，绑定 `control` 和 `io` 两个 MMIO 资源。
驱动核对控制标识、版本和能力，并在公开设备节点前完成 STOP/FLUSH。
`/dev/sle-pl_io-rx-record` 提供 PHY 控制、健康和观测 ioctl，
`/dev/sle-io` 提供保留会话、事件、八槽及 SEC。两者共享独占打开和会话所有权。
设备树保留 AD9361 和 ADC 的初始化，通过接线变换去掉原厂 DMA provider 及其 IIO DMA 引用。

控制窗口、队列和中断的所有权转移由驱动与 PL 共同维护，异步 P-256 为配套驱动能力。

## 会话与数据传输

驱动要求设备树声明 `sle,dma-hp1`，PL 声明对象 DMA 并匹配 DMA ABI。
探测时预分配 32 位地址范围内的连续一致性内存，任一条件失败都会终止初始化。
CAPS 的 `transport_mask` 同时标明控制 MMIO 和对象 DMA。绑定后的对象命令、帧、时间查询和结果经 HP1 的 SQ/CQ 传输。SEC 命令和独立 STOP 仍使用 MMIO。驱动复制完 CQ 及关联的 RX 数据后才归还槽。

绑定前的 TIME 通过 `0x080` 提交令牌，`0x084` 确认后读取 `0x180–0x1a4`
的十字快照。STOP 独立回读 `0x214–0x220` 的四个连续字。END_SESSION 先停
DMA 并排空 CQ，再向 `0x088` 提交令牌。只有 `0x06c` 确认令牌、`0x070`
返回成功、BOUND 清零且清除完成后，驱动才释放会话。完成状态不明时隔离所有权。

### 中断和结果所有权

混合模式参数为 `irq_mode=hybrid fast_spin_us=10`。通过只读参数 `io_irq` 和 `ctrl_irq` 核对实际 IRQ。硬中断处理程序唤醒等待者，用户态收到可读提示后再取回终态。驱动复制 CQ 和关联载荷后归还 DMA 槽；应用 ACK 与帧释放仍须分别完成。[中断处理](sle_pl_io_rx.c) · [SQ/CQ](pl_io_dma.h)

## 被动 PHY 与恢复

`PL_IO_PHY_START2` 安装严格递增的 epoch。驱动提交 INIT、读取原子 SNAPSHOT，
再按请求选择 PHY 配置并核对读回。独占被动接收使用 `PL_IO_PHY_POLL`；
保留会话通过事件读取帧。POLL 保留复制失败时的完整帧重试，发布前再次读取健康。
`PL_IO_EPOCH_INFO` 返回成功建立的 INIT 快照，`start_*` 字段保留为零。
`PL_IO_OBSERVE` 返回采样对和源时钟计数，其累加跨 STOP/FLUSH 延续。
采样对计数和观测时间不构成独立空口时序证据。

STOP 先禁止新 PHY 接纳，再 FLUSH 并核对 epoch 和接收状态撤销。
未知完成将绑定隔离并保留模块及设备引用。HEALTH 直接读 FCLK 寄存器，
源侧状态取自最近快照。用户拷贝后若出现健康错误，应丢弃已拷贝对象。

普通遗留会话可通过[恢复入口](../../runtime/pl_recovery.rs)重新打开，核对并回收保留结果，结束会话。若驱动已隔离，先恢复静默并核实状态，禁止强制卸载。

## 离线验证与模块构建

驱动检查覆盖当前资源和寄存器契约、保留会话、SEC 以及用户态配置读取。
推荐按[内核构建说明](../../../../docs/build-e310-fpga-kernel.md)使用 `build_kernel.py --native` 在宿主机上交叉编译内核。模块构建会复用工作目录中 `.native-cross-compile` 记录的工具链前缀。若内核使用离线 Podman 构建，模块也使用同一镜像。
编译、链接及 vermagic 核对是离线证据，设备部署另行验收。

从工程根目录运行以下命令。只检查射频请求字段和 ABI 时，给第一条命令加上 `--radio-plan`。构建内核模块时，将 `run` 设为构建内核时传给 `--work` 的目录，模块输出路径须尚未创建。

```sh
.venv/bin/python verification/platform/e310/pl_io/board-driver/run_checks.py
.venv/bin/python build-support/fpga/pl_io/board-driver/build_module.py \
  --kernel-build "$run/obj" \
  --out build/pl_io-board-driver-NEW-module
```

生产构建以 `6.18.67-antsdr` 为基础，追加 `LOCALVERSION=-sle-pl_io`。
板级补丁保留 SPI NOR 唯一标识输出，按设备树 iio0 至 iio3 固定 PHY、XADC、DDS 和 ADC 的编号。
内核驱动及其私有头采用 GPL-2.0-only。

## 连接态 GFSK 速率

`sle_pl_io_gnode` 和 `sle_pl_io_tnode` 的 `--connection-rate 1|2|4` 以 Msym/s 为单位，单链默认值为 1。T 端 `--dual-peer` 默认 FT1 2M，限 1M 或 2M，要求驱动返回 `SLIO_SEC_CAP_ASYNC_P256`。高速档使用 `--lmac`。默认档从接入到连接均使用 4 MS/s。高速档要求 HEALTH.mailbox 的 bit 5（高速连接）和 bit 6（16 MS/s 接入）。程序在发现前将 AD9361 设置为 16 MS/s、收发带宽 10 MHz，并保持到结束。G 在接入指示 TLV 0x01 中指定两个方向的带宽。T 校验档位、本地策略及发起者能力，G 校验响应中的地址、同意应答和能力掩码。

高速档的 1M 发现与接入通过 `PL_IO_PHY_START2` 的 `PL_IO_PHY_ACCESS_16M` 选择，采用 A1 广播上下文，BIND 的 PHY 编号为 1。访问响应完成后，程序以 `PL_IO_PHY_LINK_CONNECT | PL_IO_PHY_ACTIVE` 和 `PL_IO_PHY_RX_2M` 或 `PL_IO_PHY_RX_4M` 建立新的数字 epoch。驱动核对模式读回，mode 5 BIND 的 PHY 编号为 2 或 4，CONTEXT 须匹配速率、LID 和 CRC24 初值。接入与连接共用连续的 ADC 计数器。4 MHz 调度时刻乘 4 即为驱动和 PL 的原始时间戳。原接入指示确定的首个预约延续到新 epoch，125 µs 对应 2000 个样本。首个匹配实际发送内容的高速本机回波确认新档的路径延迟，进程打印 `connection_phy_cal`。

FT2/A2 使用 `--lmac --connection-format ft2`，`--connection-rate` 可取 1、2 或 4 Msym/s。G 端还须指定非零的连接时长，例如 `sle_pl_io_gnode --lmac --connection-format ft2 --connection-rate 2 --connect-seconds 30`。G 可用 `--ft2-pilot 4` 或 `--ft2-pilot 16` 选择载荷导频，默认 16。两端在 1M 接入时协商双向速率、MCS6 和载荷导频；控制头始终使用 16:1 导频。ADC/DAC 保持 16 MS/s。连接使用 CRC24，时隙低六位与置位的 bit 6 构成事件白化种子。`ft2_dac` 记录首、末 DAC 采样号和实际长度。

对 WS63-T 的 FT2 1M 普通连接，E310-G 可加 `--peer-slot-reply`。G 将接收窗口中心对齐到预计回复所在的下一个 125 µs 时隙，窗口宽度和协商事件终点仍按原参数执行。此选项只用于 G 先发的有界事件。

驱动核对设备树 `sle,ft2-link` 和 HEALTH.mailbox bit 8。原 2M、16:1 模式继续使用 ACTIVE + mode 4 和 PHY 编号 `0x102`。bit 10 增加 4:1（ACTIVE + mode 5），bit 11 增加 1M、4M 速率选择。普通连接的 BIND/CONTEXT 编号低字节为符号速率（1、2、4），高字节 1 表示 16:1、2 表示 4:1。

## PL SEC 公共接口

双链程序调用 `SLE_IO_SEC_OP` 分次执行 KEYGEN 和 ECDH。驱动记录命令、原始槽和会话绑定，提交后释放互斥锁，取回时核对完成标签；其余射频 ioctl 可在计算期间运行。驱动核对独占会话、槽和句柄。SEC 完成码与 ioctl 传输错误分别返回。[公共 UAPI](../uapi/sle_io_uapi.h)
