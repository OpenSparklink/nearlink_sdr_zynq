<!-- SPDX-License-Identifier: AGPL-3.0-only -->

# E310 PHY 离线验证

从工程根目录运行命令，使用已安装工程依赖的 Python 环境。
[共享 Runner](../sim_runner.py) 在一次运行内按顶层、参数、编译选项和源文件摘要缓存镜像。
`+IQ`、`+FIRST` 等运行参数可以共用同一镜像。带 `--out` 的自检可将命令、
退出码和日志保留至新目录，省略该参数时使用临时目录。FT2 的 `--work`
用于跨脚本传递波形。以下测试均无需接入硬件。

## 基本检查

```sh
phy=verification/fpga/phy
python -B "$phy/reply/test_timed_reply_contract.py"
python -B "$phy/gfsk_tx/gen_rom.py" --check
python -B "$phy/iq_replay/test_model.py"
python -B "$phy/test_sim_runner.py"
```

## RTL 回归

需要 `iverilog` 和 `vvp`。涉及 C 适配器的测试使用工程的 Rust PHY，
需要宿主 C 编译器、Rust 工具链、Mbed TLS 和 zlib，详见[构建说明](../../../README.md)。
下列命令沿用上面的 `phy` 变量。

| 模块 | 命令与范围 |
| --- | --- |
| [tx_chain](tx_chain/CONTRACT.md) | `python -B "$phy/tx_chain/run.py"` 验证单、双缓冲。加 `--dac` 使用 ADI HDL 验证 FIFO、LMAC 和多速率输出。 |
| [gfsk_tx](gfsk_tx/CONTRACT.md) | `python -B "$phy/gfsk_tx/check_gfsk.py"` 校验波形、背压和取消。下方 OOC 示例会另测 16472 bit 长帧。 |
| [frame_rx](frame_rx/CONTRACT.md) | `python -B "$phy/frame_rx/check_frame_rx.py"`，可另跑 `--read-clock` 或 `--bounds-only`。 |
| [ft2_tx](ft2_tx/check_ft2_tx.py) | `python -B "$phy/ft2_tx/check_ft2_tx.py" --work local/build/ft2-tx` 验证布局、两种 NESN 和聚合帧。 |
| [ft2_rx](ft2_rx/CONTRACT.md) | `python -B "$phy/ft2_rx/check_ft2_a2_rx.py"` 验证 MCS6、MCS8、LLR 和 CRC。另有 Polar、TX 回放和快照测试。 |
| [iq_replay](iq_replay/CONTRACT.md) | `python -B "$phy/iq_replay/run.py" --selftest` 验证速率、频偏、采样偏移、断号与窗口末尾。 |
| [rx_frontend](rx_frontend/README.md) | `python -B "$phy/rx_frontend/check_discriminator.py"` 默认开启平滑，加 `--no-smooth` 测直通。 |
| [rx_queue](rx_queue/check.py) | `python -B "$phy/rx_queue/check.py"` 验证队列和所有权，加 `--service-only` 单测复制周期。 |
| [reply](reply/CONTRACT.md) | `python -B "$phy/reply/run.py"` 验证已知和未知尾界。 |
| [sec_subsystem](sec_subsystem/run.py) | `python -B "$phy/sec_subsystem/run.py" --top tb_sec_trng` 可独立运行。完整检查见下文。 |
| [ooc](ooc/check_runner.py) | 用下方命令检查参数准入、超时、源文件变动和异常退出。 |

```sh
python -B "$phy/tx_chain/check_frame_tx.py" --out local/build/phy-frame-tx-proof
python -B "$phy/ooc/check_runner.py" --proof local/build/phy-frame-tx-proof/result.json
```

OOC 自检拦截 Vivado 调用。实际综合须另按 [RTL 说明](../../../gateware/rtl/phy/README.md)
执行。FT2 TX 可选 `--simulator xsim`，要求容器和宿主共享同一路径，容器名、
Vivado 可执行文件目录与容器运行时分别通过 `SLE_VIVADO_CONTAINER`、
`SLE_VIVADO_BIN` 和 `SLE_CONTAINER_RUNTIME` 设置。

## 安全子系统

`python -B "$phy/sec_subsystem/run.py" --aes8-source "$SLE_AES8_SOURCE"`
运行全部内置顶层。该目录须包含 `AES128/` 和 `LICENSE`，
Runner 逐文件校验 [AES8 清单](../../../build-support/fpga/sec/aes8-source.json)。
可重复传入 `--top` 选择单项，例如 `--top tb_sec_ccm --top tb_sec_ccm_stream`。
完整回归中的 ECDH 测试台需要 Icarus Verilog 13 或更新版本及配套的 `vvp`。P-256 和完整子系统仿真耗时较长。
`tb_sec_rx_queue` 在两种缓存配置下分别测试 1、17、115、251 字节，每种长度各 5 例，另外执行 4 种激活场景。

[Python 向量](sec_subsystem/vectors.py) 使用固定合成输入和 cryptography，
仅用于离线验证。两个状态机顶层 `tb_tx_seal_model` 和 `tb_rx_auth_model`
内置成功、拒绝和异常流程，也可单独传入 `--vectors` 文本，分别按测试台输入顺序提供 12 或 13 列十进制信号，
最后一列为期望动作，共 27 行。
