# Third-Party Licenses and Attribution

本项目的自有源码默认采用 **`AGPL-3.0-only`**（见根目录 [LICENSE](LICENSE)）。仓库中部分按原样保留的第三方源码、Linux 内核接口/补丁遵循各自适用的许可证，对应完整许可证文本存放于 [LICENSES/](LICENSES/)。

## 1. Linux 内核模块、补丁与 UAPI 边界

| 路径 | 适用许可证 | 说明 |
| :--- | :--- | :--- |
| [platforms/e310/linux/pl_io-driver/](platforms/e310/linux/pl_io-driver/) | `GPL-2.0-only` | E310 PL I/O Linux 内核模块及其私有头文件（见 [LICENSES/GPL-2.0-only.txt](LICENSES/GPL-2.0-only.txt)） |
| [platforms/e310/linux/uapi/pl_io_uapi.h](platforms/e310/linux/uapi/pl_io_uapi.h)<br>[platforms/e310/linux/uapi/sle_io_uapi.h](platforms/e310/linux/uapi/sle_io_uapi.h) | `GPL-2.0-only WITH Linux-syscall-note` | 内核/用户态 ioctl 接口头文件（见 [LICENSES/Linux-syscall-note.txt](LICENSES/Linux-syscall-note.txt)） |
| [build-support/environment/kernel/patches/](build-support/environment/kernel/patches/) | `GPL-2.0-only`（下列上游驱动源码除外） | 面向 Linux / ADI 驱动基线的内核构建补丁 |
| [build-support/environment/kernel/patches/6.18.67/base/](build-support/environment/kernel/patches/6.18.67/base/) | `GPL-2.0-only`（补丁） / `GPL-2.0-or-later`（上游驱动源码） | Linux 6.18.67 的 6 个 ANTSDR 移植补丁（0001 至 0006）。其中 `0005-arm-ant-vcxo-defconfig.patch` 导入的 `drivers/iio/adc/ad5660_mp.c` 按原文件头采用 [GPL v2](LICENSES/GPL-2.0-only.txt) 并适用“或任何后续版本”条款。 |

## 2. 仓库内包含的第三方原始文件与上游补丁

| 路径 | 上游来源 | 适用许可证 | 完整文本 |
| :--- | :--- | :--- | :--- |
| [gateware/clocking/vcxo/dependencies/up_xfer_cntrl.v](gateware/clocking/vcxo/dependencies/up_xfer_cntrl.v) | Analog Devices HDL (`1978df2985ce230f3a50b717accd7066609866ec`) | `GPL-2.0-only OR ADI-BSD` | [LICENSES/GPL-2.0-only.txt](LICENSES/GPL-2.0-only.txt)<br>[LICENSES/ADI-BSD.txt](LICENSES/ADI-BSD.txt) |
| [gateware/patches/0001-first-reset.patch](gateware/patches/0001-first-reset.patch) | 针对 Analog Devices HDL `library/axi_dmac/axi_dmac_burst_memory.v` 的补丁 | `GPL-2.0-only OR ADI-BSD` | 同上 |
| [gateware/clocking/vcxo/prepared/src/b205_ref_pll.v](gateware/clocking/vcxo/prepared/src/b205_ref_pll.v) | Ettus Research LLC (经 ANTSDR 基线与本项目同步器修改) | `LGPL-3.0-or-later` | [LICENSES/LGPL-3.0-or-later.txt](LICENSES/LGPL-3.0-or-later.txt)<br>[LICENSES/GPL-3.0-or-later.txt](LICENSES/GPL-3.0-or-later.txt) |
| [platforms/ws63/firmware/nearlink/flashboot/main.c](platforms/ws63/firmware/nearlink/flashboot/main.c) | HiSpark `fbb_ws63` `1.10.108` (`e5358b13`) `src/bootloader/flashboot_ws63/startup/main.c`（追加 5 行 SWD 引脚初始化） | `Apache-2.0` | [LICENSES/Apache-2.0.txt](LICENSES/Apache-2.0.txt) |
| [platforms/e310/fpga/ant/board_stage.tcl](platforms/e310/fpga/ant/board_stage.tcl) | Analog Devices HDL 构建脚本调用片段（加载 ADI 脚本并调用 `adi_project_create`） | `BSD-1-Clause`（ADI HDL 构建调用片段） / `AGPL-3.0-only`（其余项目逻辑） | [LICENSES/BSD-1-Clause.txt](LICENSES/BSD-1-Clause.txt) |
| [gateware/clocking/vcxo/prepared/src/axi_vcxo_ctrl_v1_0.v](gateware/clocking/vcxo/prepared/src/axi_vcxo_ctrl_v1_0.v)<br>[gateware/clocking/vcxo/prepared/src/ltc2630_spi.v](gateware/clocking/vcxo/prepared/src/ltc2630_spi.v)<br>[gateware/clocking/vcxo/patches/0001-vcxo-spi-cdc.patch](gateware/clocking/vcxo/patches/0001-vcxo-spi-cdc.patch) | MicroPhase `antsdr-fw-patch` v0.38 VCXO 派生增量（原上游文件未带独立许可头） | 保留上游来源溯源说明；本项目增量代码为 `AGPL-3.0-only` | — |

> 注意：`ADI-BSD` 许可（[LICENSES/ADI-BSD.txt](LICENSES/ADI-BSD.txt)）限制仅用于运行在 Analog Devices 器件上或与 Analog Devices 器件直连的场景。若需将本项目自研 RTL 与上游 ADI HDL、Ettus LGPLv3+ 逻辑组合成单一预编译 FPGA 位流对外分发，分发方须自行核实最终组合作品的许可证兼容性。

## 3. 未随仓库分发的外部依赖

下列第三方组件不随本仓库分发，构建时由用户自行从官方渠道获取并遵循其各自许可证：

- **Rust crates**：见 [Cargo.lock](Cargo.lock)（均来自 crates.io，含 `libc`、`bindgen` 等）。
- **Mbed TLS 3.6.7**：`Apache-2.0 OR GPL-2.0-or-later`。
- **zlib 1.3.2**：`Zlib`。
- **ARM GNU Toolchain 14.2.rel1**：`GPL-3.0-or-later WITH GCC-exception-3.1` 等官方工具链许可。
- **Linux 6.18.67（ANTSDR）**：`GPL-2.0-only`。
- **HiSpark WS63 SDK (`fbb_ws63` 1.10.108)**：以官方仓库 `LICENSE` / `LICENSE.OpenSource` 为准。
- **AES 外部 RTL 源清单**：[build-support/fpga/sec/aes8-source.json](build-support/fpga/sec/aes8-source.json)（`MIT`），仓库仅记录源地址、版本与校验和。
