# E310 PL RTL

E310 位流集成 PL I/O、HP1 对象 DMA、即时 LMAC 和 SEC。八个连接槽共用一个射频执行器。KEYGEN 和 ECDH 在 PL 中完成，异步提交由配套的 Linux 驱动和终端程序实现。

| 路径 | 入口 |
|---|---|
| [控制 RTL](rtl/control/) | 结果与事件、调度、安全换槽 |
| [PHY RTL](rtl/phy/) | FT1/FT2 收发、LMAC、CCM、熵源与密码计算 |
| [位流构建](../build-support/fpga/) | 固定 ADI HDL `1978df29` 与 antsdr v0.38 的独立构建树 |
| [时钟 VCXO](clocking/vcxo/) | VCXO SPI 与跨域 CDC 增量 |

AD9361 的 ADC 与 DAC 接到 PL 收发链。HP1 在 DDR 与执行器之间搬运对象、载荷和回执，控制寄存器使用 AXI-Lite。[控制 RTL](rtl/control/README.md) · [PHY RTL](rtl/phy/README.md)

项目工具采用 AGPL-3.0-only。上游 HDL 保留原许可，专用 Linux 驱动及其私有头采用 GPL-2.0-only。[驱动与 UAPI](../platforms/e310/linux/pl_io-driver/README.md)
