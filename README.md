# SparkLink HW (NearLink SLE SDR)

本工程在 ANTSDR E310（Zynq-7020 + AD9361）上实现星闪 SLE 数字 PHY、硬实时链路控制（PL I/O + LMAC）、片上安全处理（SEC：P-256 / KDF / CCM / Key Vault）与用户态 Rust/C 协议栈，并提供配套的 Linux 内核驱动与 WS63 终端测试固件源码。

单个射频执行器按事件调度支持最多 8 个硬件连接槽；用户态射频入口为 `sle_pl_io_gnode`、`sle_pl_io_tnode` 与 `sle_io_probe`。

## 仓库目录结构

| 目录 | 内容 | 许可 |
| :--- | :--- | :--- |
| [software/](software/) | Rust + C FFI SLE 协议栈（PHY/LL、SM/SSAP/TM、应用编排与兼容层） | `AGPL-3.0-only` |
| [gateware/](gateware/) | E310 PL I/O + SEC + FT1/FT2 PHY RTL、行为模型、VCXO 增量与上游补丁 | 自研 `AGPL-3.0-only`；第三方原件保留原许可 |
| [platforms/e310/](platforms/e310/) | E310 板级 FPGA 脚本、Linux 内核驱动与 UAPI、板端运行时及配置模板 | 驱动 `GPL-2.0-only`；UAPI 带 `Linux-syscall-note`；运行时 `AGPL-3.0-only` |
| [platforms/e310/tools/](platforms/e310/tools/) | 独立的 E310 发射配置、性能分析、观测和服务管理工具 | `AGPL-3.0-only` |
| [platforms/ws63/](platforms/ws63/) | WS63 SDK 1.10.108 统一常驻测试应用与 OpenOCD 调试配置 | 应用 `AGPL-3.0-only`；`flashboot/main.c` 保留原 `Apache-2.0` |
| [platforms/ws73e/](platforms/ws73e/) | WS73E udev 规则配置 | `AGPL-3.0-only` |
| [build-support/](build-support/) | Rust/C 交叉编译、FPGA 综合与打包、Linux 内核与 WS63 构建脚本 | 自研 `AGPL-3.0-only`；内核补丁 `GPL-2.0-only` |
| [verification/](verification/) | 离线协议、FPGA 与驱动验证套件 | 默认 `AGPL-3.0-only`，部分驱动测试文件采用 `GPL-2.0-only` |
| [examples/](examples/) | 音频、视频传输与吞吐测试示例 | `AGPL-3.0-only` |
| [tools/](tools/) | IQ 扫描、WS63 跟踪解码与串口采集工具 | `AGPL-3.0-only` |
| [docs/](docs/) | 构建教程与制品指南 | `AGPL-3.0-only` |
| [LICENSES/](LICENSES/) | 项目与第三方组件完整许可证文本 | 见 [THIRD_PARTY_LICENSES.md](THIRD_PARTY_LICENSES.md) |

## 构建教程

从[构建指南总览](docs/README.md)选择目标，按[前置条件](docs/prerequisites.md)准备依赖，再阅读相应教程。

- [宿主离线测试与 E310 用户态软件](docs/build-software.md)
- [E310 FPGA 位流、Linux 内核、驱动与候选 FIT](docs/build-e310-fpga-kernel.md)
- [WS63 常驻测试固件](docs/build-ws63-firmware.md)

## 外部依赖准备

仓库不捆绑第三方工具链、厂商 SDK 或大体积上游仓库。用 [fetch_deps.py](build-support/environment/fetch_deps.py) 的 `--list` 查看依赖组和默认路径，`--profile` 选择依赖组，`--check` 校验本地输入。首次获取清单中缺少归档摘要的依赖时，请按前置条件用 `--sha256 NAME=HEX` 提供可信摘要。

首次构建软件栈（含宿主测试）请选择 `arm` 组，再用 `build_zlib.py` 一次构建宿主和 ARMv7 两套 zlib。E310 内核可用 `python3 -B build-support/environment/kernel/build_kernel.py --native --work local/build/e310-kernel` 调用本机 ARM 交叉工具链，工作目录须尚不存在。可选的 `--fastlock-pio` 追加 SPI 轮询补丁。

本项目内置原生 C 实现的 LMAC 镜像，构建和验证均无需外部数值计算平台或其代码生成工具。

## 构建与检查入口

```sh
# 查看根目录可用目标
make help

# 仅列出依赖，按目标参照前置条件获取
make fetch-deps

# 独立 E310 工具的宿主和 ARMv7 构建
make e310-tools
make e310-tools-arm

# 构建宿主程序、比对协议向量并运行 Rust 测试与格式、Clippy 检查
make host
make vectors
make rust-test
CARGO_NET_OFFLINE=true make rust-check

# 交叉编译 E310 ARMv7 Rust 库与用户态工具
make rust-arm
make arm

# 检查并构建 WS63 常驻测试固件
make ws63-check
make ws63-build

# 检查源码命名
make source-check

# 仓库规范与 Markdown 链接检查
make tree-check
```

## 许可证

- 本项目自有代码默认采用 **GNU Affero General Public License v3.0 only (`AGPL-3.0-only`)**，完整文本见 [LICENSE](LICENSE)。
- Linux 内核驱动（[platforms/e310/linux/pl_io-driver/](platforms/e310/linux/pl_io-driver/)）及内核补丁采用 **`GPL-2.0-only`**；用户态内核接口头文件（[platforms/e310/linux/uapi/](platforms/e310/linux/uapi/)）采用 **`GPL-2.0-only WITH Linux-syscall-note`**。
- 仓库中包含的第三方原始文件与补丁遵循其各自原始许可证，完整清单与条款见 [THIRD_PARTY_LICENSES.md](THIRD_PARTY_LICENSES.md)。
