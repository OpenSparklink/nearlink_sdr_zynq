# PL I/O 控制与传输仿真

从工程根目录执行。默认回归需要 Python 3、Icarus Verilog 13 或更新版本及配套的 `vvp`。省略 `--out` 时使用临时目录，指定时请使用新目录。

```sh
python3 verification/fpga/pl_io/control/run.py --out build/pl-io-control
```

默认运行 Fastlock、epoch 观察器、AXI-Lite 控制和合成 IQ 测试。
`--timed-fastlock` 单独检查 Fastlock，`--control` 只运行其余三项。
`tb_io_transport.sv` 中的 `tb_transport_payload` 单独例化双时钟 PHY 邮箱，检查
0、1、255、256、2047 字节边界、CRC12/24/32、尾部填零和最后一个字节复制时停钟。
控制测试记录输入哈希，`commands.json` 和每次执行的日志记录命令与结果。

## 传输模式

设置 `SLE_FPGA_HDL_LIBRARY` 指向含 `common`、`util_axis_fifo` 和 `util_cdc` 的 ADI HDL library，
设置 `SLE_AES8_SOURCE` 指向含 `AES128` 和 LICENSE 的目录。
也可分别使用 `--hdl-library`、`--aes8-source`。AES8 文件按
`build-support/fpga/sec/aes8-source.json` 校验。加密向量需要 Python 的 cryptography 包。

```sh
python3 verification/fpga/pl_io/control/run.py --transport --out build/pl-io-transport
python3 verification/fpga/pl_io/control/run.py --secure --out build/pl-io-deadline
```

| 选项 | 覆盖范围 |
| --- | --- |
| `--transport` | 回复执行、251 字节队列、DMA、明文、IRQ、错误 MIC、15 个 CCM 场景及定时 Fastlock IRQ |
| `--secure` | 仅补测两个速率下的驻留上下文时限 |
| `--dma`、`--dma-secure` | 从传输组单独选择明文或加密 DMA |
| `--secure-start`、`--secure-251` | 明文切换至加密、251 字节会话 |
| `--sec-subsystem` | 熵源失败与配对流程 |
| `--multirate-link` | 多速率收发、角色切换、屏蔽尾部 |
| `--multirate-rx --iq-dir DIR` | 从用户提供的 iq_2m.mem 和 iq_4m.mem 读取 37、255 字节测试帧的采样 |
| `--ft2-link`、`--phy-instant` | FT2 重试、时隙、配置切换及定时切换 |

多速率模式及 `--secure-251` 可追加 `--with-ft2-link`。多速率连接和 FT2 连接的独立用例
并行运行，分别在 `--out` 下的子目录保存仿真日志和波形。
FT2 波形核对另需 NumPy 和 SciPy。脚本使用仓库内的
[多速率 IQ 模型](../../../software/sle-stack/phy/test_multirate_iq.py) 和
[Polar 参考解码器](../../phy/ft2_rx/polar_oracle.py)，从 DAC 采样核对同步字、导频、
A2 控制信息、CRC12、CRC24 及加密载荷。
`--ft2-link --long-tx` 使用 Vivado XSim，需指定容器可见的 `--out`。
可在 `--long-tx` 后列出明文字节数，默认测试 508、1020、1476、1520。

`--multirate-rx` 使用 16 MS/s 的普通 FT1 A2 被动接收帧。每个十六进制字的高、低
16 位分别为有符号 I、Q。两帧的 LID 和白化种子均为 0，CRC24 初值为 `0x555555`，
控制信息为载荷字节数左移 9 位。载荷使用全 1 初值的 PRBS9，按最低位先发。
接收模式为 1（2 Msym/s）和 2（4 Msym/s），旧工厂模式 5、6 应返回 AXI SLVERR。

本目录只验证数字仿真，未包含设备连接和射频测试。
