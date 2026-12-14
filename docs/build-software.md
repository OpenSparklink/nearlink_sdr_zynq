<!-- SPDX-License-Identifier: AGPL-3.0-only -->
# 构建宿主机工具与 E310 ARMv7 用户态程序

在 Linux 宿主机的仓库根目录执行下列命令，无需连接开发板。构建结果包括宿主机链路跟踪工具和离线测试、两种架构的 Rust 静态库、E310 上的 `sle_pl_io_gnode`、`sle_pl_io_tnode`、`sle_io_probe` 以及四个独立辅助工具。

## 1. 准备构建环境

按[前置条件](prerequisites.md)准备 `.venv`、C 工具链、libclang、[指定的 Rust 工具链](../rust-toolchain.toml)和 `Cargo.lock` 对应的本地依赖缓存。路径中不要包含空格。

- `host` profile 包含 Mbed TLS 3.6.7 和 zlib 1.3.2 源码包。`arm` profile 还包含 Arm GNU Toolchain 14.2.rel1。**从零构建软件栈时选 `arm`**。
- 获取 zlib 后还需单独构建。即使只运行 `make host`，构建规则也会核验原始归档、解包源码及 `host` 和 `armv7` 两套安装清单与文件。首次用仓库脚本构建 ARM 版 zlib 还需 `/usr/bin/qemu-arm-static`。

用以下命令单独核验 zlib。若只需四个独立 C 工具，可直接跳到第 4 节。

```sh
python3 -B build-support/environment/build_zlib.py --verify-only
```

## 2. 构建宿主机软件栈并离线验证

先构建工具，再运行 Rust 测试和协议向量比对。

```sh
make host
make rust-test
make vectors
```

| 目标 | 检查内容与产物 |
| --- | --- |
| `make host` | 在 `build/software/sle-stack/host/` 生成 `sle_link_trace`、三个主程序的宿主机版本、`libsle_mbedcrypto.a`、`test_*` 和 `conformance/` 下的测试程序。自动对两个节点执行 `--validate-only 1`，其余协议测试需另行运行。 |
| `make rust-test` | 运行 `cargo test --locked --offline --workspace`，Cargo 构建目录为 `build/rust/`。 |
| `make vectors` | 按需生成 `build/software/sle-stack/generated/` 下的 `test_vectors.h` 和 `test_access_vectors.h`，用 `cmp` 与 `verification/software/sle-stack/gen/` 下的同名文件逐一比对。 |

`make host` 还会生成 `build/rust/$(uname -m)-unknown-linux-gnu/release/libsle_codec_ffi.a`，其中 `$(uname -m)` 对应宿主机架构。宿主机链接使用静态归档，默认不强制整个可执行文件静态链接。

要离线检查 Rust 格式和警告，先确保已安装 rustfmt 与 Clippy，且本地缓存完整。

```sh
CARGO_NET_OFFLINE=true make rust-check
```

`make rust-check` 先运行 `cargo fmt --all -- --check` 检查格式，不改写源码。随后运行 `cargo clippy --locked --offline --workspace --all-targets -- -D warnings`，将警告视为错误。

要运行宿主机协议测试，直接调用[软件栈 Makefile](../build-support/software/sle-stack/Makefile)。

```sh
make -f build-support/software/sle-stack/Makefile test
```

`test` 覆盖核心协议测试、参数与向量校验、配对和链路交叉检查、协议一致性及 PL I/O 接收测试。也可把命令末尾的 `test` 换为以下目标。

| 目标 | 用途 |
| --- | --- |
| `pair-xcheck`、`link-xcheck`、`connect-vectors` | 分别核对配对向量、链路场景跟踪和连接帧向量。 |
| `test-conformance-host`、`test-pl_io-rx` | 分别运行宿主机一致性检查和接收测试。 |
| `check` | 在 `test` 基础上增加源码命名、分层和禁用厂商扩展的符号检查。 |

只在宿主机上运行合成信号解调测试时，单独构建并执行测试程序。

```sh
make -f build-support/software/sle-stack/Makefile build/software/sle-stack/host/test_sle_demod
build/software/sle-stack/host/test_sle_demod
```

## 3. 交叉编译 E310 ARMv7 主程序

确认已安装 Rust 目标 `armv7-unknown-linux-gnueabihf`。默认交叉编译器是工具链 `bin/` 下的 `arm-none-linux-gnueabihf-gcc`，Rust 的 bindgen 使用同一工具链下的 `arm-none-linux-gnueabihf/libc` 作为 sysroot。使用其他安装目录时，分别设置 `ARM_CC` 和 `SLE_ARM_SYSROOT`，并确保有匹配的 `ARM_AR`。Rust 构建脚本仍按仓库默认路径查找 Mbed TLS 与 zlib 头文件。

先构建 Rust 归档，再链接 ARMv7 程序。若无需单独检查归档，可直接执行 `make arm`，它会按依赖构建归档。

```sh
make rust-arm
make arm
```

`make rust-arm` 生成 `build/rust/armv7-unknown-linux-gnueabihf/release/libsle_codec_ffi.a`。`make arm` 默认采用 Cortex-A9、NEON、硬浮点 ABI 和 `-static`，需要工具链提供静态系统库。三个程序都链接 Rust 归档和 `sle_radio_pl_abi.o`。两个节点还链接 `build/software/sle-stack/armv7/libsle_mbedcrypto.a` 和 `dependencies/toolchains/zlib-1.3.2/armv7/lib/libz.a`。

| ARMv7 制品 | 职责与常用参数 |
| --- | --- |
| `build/software/sle-stack/armv7/sle_pl_io_gnode` | 网关侧扫描并发起接入。`--server` 指定对端地址，`--attempts` 限制尝试次数，`--connect-seconds 0` 仅执行接入。 |
| `build/software/sle-stack/armv7/sle_pl_io_tnode` | 终端侧广播、接受接入并保持连接。`--local` 指定本地地址，`--hold-seconds` 设置保持时间。配合 `--lmac` 可选 `--plain-terminal` 或 `--secure-terminal` 进行 SSAP 标准输入输出。 |
| `build/software/sle-stack/armv7/sle_io_probe` | 查询驱动状态或能力。`--backend` 可选 `legacy` 或 `v1-probe`，`--device` 指定设备路径。`legacy` 后端可用 `--check` 选择专项检查。 |

无需上板即可用宿主机版本检查两个节点的参数并查看探针帮助。

```sh
build/software/sle-stack/host/sle_pl_io_gnode --validate-only 1
build/software/sle-stack/host/sle_pl_io_tnode --validate-only 1
build/software/sle-stack/host/sle_io_probe --help
```

两个节点都支持 `--connection-format`（`ft1` 或 `ft2`）和 `--connection-rate`（1、2 或 4 Msym/s）。单独传入 `--help` 时，两个节点按参数错误处理，打印用法后返回 2。自动检查请用 `--validate-only 1`。

### 用 QEMU 运行 ARM 离线测试

若宿主机提供 `qemu-arm`，可显式指定模拟器。若已安装默认的 `/usr/bin/qemu-arm-static`，可省略 `QEMU_ARM=qemu-arm`。该变量只影响软件栈测试。

```sh
make -f build-support/software/sle-stack/Makefile QEMU_ARM=qemu-arm test-arm
make -f build-support/software/sle-stack/Makefile QEMU_ARM=qemu-arm test-demod-offline
```

`test-arm` 运行 ARM 核心协议测试、`test-conformance-arm` 和 `test-pl_io-rx-arm`。`test-demod-offline` 依次运行宿主机、ARM 普通版和 ARM NEON 版合成信号解调测试。这些检查无需射频硬件，无法验证板上驱动或空口通信。

## 4. 构建独立 E310 辅助工具

宿主机版本只需本机 C 工具链，ARMv7 版本使用第 3 节的交叉编译器。两者均无需 Rust 和 zlib。

```sh
make e310-tools
build/e310-tools/host/profile --selftest
make e310-tools-arm
```

前四个工具的宿主机版本位于 `build/e310-tools/host/`，静态链接的 ARMv7 版本位于 `build/e310-tools/armv7/`。自检使用模拟寄存器接口，检查配置逻辑、文件锁和数值解析。其余板端操作可能改变设备状态或停止服务。

| 工具 | 用途 |
| --- | --- |
| `configure_tx` | 在驱动绑定前用 `--select` 选择发射 DAC 输入，或用 `--zero` 将输入切到零源。 |
| `profile` | 在绑定前配置 ADC 通道并旁路接收 FIR，或用 `--rx-gain-db` 单独设置手动 RX1 增益。 |
| `observe` | 先发送 STOP，再按指定次数和间隔读取、校验观测快照。 |
| `stop_default_services` | 用 `--inspect` 检查或用 `--stop` 停止指定的三个默认服务。要求 `--boot UUID`，调用方须持有文件描述符 9 上的锁。 |
| [`configure_profile.py`](../platforms/e310/tools/configure_profile.py) | 用 Python 配置并回读 ADC 和 FIR，或单独设置增益。在仓库根目录运行 `python3 platforms/e310/tools/configure_profile.py`，两个构建目标均不复制它。 |

## 5. 选择应用示例与辅助工具

以下入口独立于主程序构建。各示例 README 中的命令在对应目录执行。

| 入口 | 从哪里开始 |
| --- | --- |
| [examples/audio/](../examples/audio/README.md) | 编译 PCM 缓冲测试和 PipeWire 播放器，再用 `sle_pcm_source.py` 采集。 |
| [examples/video/](../examples/video/README.md) | 运行 `python3 test_sle_video.py` 测试分组与反馈。可另编译 HEVC 编码共享库。 |
| [examples/throughput/](../examples/throughput/README.md) | 用 `python3 sle_ft2_goodput.py --loopback` 验证本机分组和校验逻辑。 |
| [tools/iq-scan/](../tools/iq-scan/README.md) | 用 `scan_sle_capture.py` 扫描 IQ16 广播。扫描连接帧需先将 C 扫描器与宿主机 Rust 归档链接。 |
| [tools/ws63-trace/](../tools/ws63-trace/ws63_trace_decode.py) | 用 `ws63_trace_decode.py` 解码停机后导出的完整跟踪缓冲区，传入二进制文件和 `--output` 指定的 JSON 路径。 |
| [tools/uart/](../tools/uart/capture_uart.py) | 用 `capture_uart.py` 采集串口，`--port` 指定端口，`--log` 指定新日志文件。 |

## 6. 检查仓库并继续构建

依次检查源码命名、受版本控制的文件和 Markdown 相对链接。

```sh
make source-check
make tree-check
```

准备上板时，继续[构建 E310 FPGA 与 Linux 内核](build-e310-fpga-kernel.md)。需要配套终端时，参见[构建 WS63 固件](build-ws63-firmware.md)。
