# PL 控制、对象传输与安全调度

E310 的控制面分为 PHY 控制和事件执行两个 AXI-Lite 窗口。驱动通过 HP1 交换对象和回执，通过独立控制路径提交 SEC 命令和 STOP。

| 入口 | 职责 |
|---|---|
| [PHY 控制](rx_control/sle_pl_io_rx_control.v) · `0x43c10000` | 配置接收、建立 epoch、读回健康和采样时标 |
| [Transport](transport/sle_io_transport.v) · `0x43c40000` | 处理绑定、调度、事件授权和终态，协调换槽与停止 |
| [对象 DMA](transport/sle_io_axi_dma.v) | 通过 AXI3 HP1 读取 SQ 与 TX 数据，写回 CQ 与 RX 数据 |
| [SEC](sec/sle_sec_subsystem.v) · Transport + `0x400` | 按槽验证上下文和句柄，控制片上派生、密钥直提交及擦除 |
| [换槽](transport/sle_io_context_dispatch.v) 与 [回收](transport/sle_io_retire.v) | 区分目标槽选择、执行完成和引用归还 |

主机异步接口由驱动实现。寄存器仍按 TAG 和 ACK 匹配，单个 P-256 引擎同时只执行一项工作。

[rx_control](rx_control/) 管理接收窗口和 epoch，[transport](transport/) 负责对象传输和调度，[sec](sec/) 负责安全命令及数据面握手。生成的收发授权状态机保留在 [model_generated](model_generated/)，跨时钟域约束见 [constraints.tcl](constraints.tcl)。

## PHY 命令与 epoch 观测

`sle_pl_io_rx_control.v` 在 CPU FCLK0 接收 AXI-Lite 命令，在 AD9361
`l_clk` 域建立接收 epoch 并发布观测快照。寄存器编码见驱动头文件与控制 RTL 源码。

- INIT 要求原 epoch 已释放、PHY 已停止、隔离有效且输入符合实际 mask0011 和 FIR 旁路配置。等待合法采样对，使用该对的序号锚定 sample 0。第 64 个源时钟沿仍允许合法采样对成功建立锚点。无输入则返回 SOURCE_FAULT。
- STOP 阻止 PHY 接纳，观测继续累加。FLUSH 持有源输入，在隔离成立时撤销 epoch，结束后通过源域邮箱返回 ACK。
- PHY_ENABLE 和 PHY_RECONFIG 校验采样配置和活动 epoch。被动接收经 PHY_READ 取得有限帧快照，保留会话使用传输接口。
- SNAPSHOT 在命令完成沿前采集成对计数、源时钟计数、flags 和 base。计数在 PS 启动复位后开始，INIT、STOP 和 FLUSH 保持计数连续。它们表示数字采样身份。

邮箱只允许一条待处理命令。CPU 端写入固定参数后置位请求切换信号，源端经两级同步器取得参数。响应在 ACK 切换前已经锁存，并保持到下一次命令完成。物理约束覆盖同步器、保持数据束以及复位释放。

输入 I/Q valid 不匹配、ADC 原始复位、profile 变化及身份耗尽会撤销当前 epoch。源端每两拍接收一个合法采样对。CPU 独立读取 HEALTH，未应答的 held probe 超过 1024 个 FCLK0 周期时报告时钟超时。源时钟停止会使尚未完成的邮箱命令保持忙，驱动按未知完成隔离设备。

离线控制回归检查时钟、邮箱、故障及 epoch 状态；换槽与受保护回执语义见 [Linux 驱动说明](../../../platforms/e310/linux/pl_io-driver/README.md)。
