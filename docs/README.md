# 构建教程与制品指南

先读[前置条件](prerequisites.md)，按目标选择依赖组（profile）。随后只需阅读对应的构建教程。所有命令从仓库根目录执行。

| 教程 | 适用人群 | 主要输入 | 输出 |
| --- | --- | --- | --- |
| [准备构建环境和外部依赖](prerequisites.md) | 首次构建或更换宿主机的开发者 | Linux 宿主机、依赖清单、所需归档的可信摘要 | Python 虚拟环境、校验过的依赖，软件栈还需宿主与 ARMv7 两套 zlib |
| [宿主测试与 E310 用户态软件](build-software.md) | 协议栈开发者、板端应用开发者 | Rust、C 工具链、Cargo 缓存、Mbed TLS、两套 zlib | 宿主测试程序、Rust 静态库、网关和终端程序、探针与独立工具 |
| [E310 位流、内核、驱动与 FIT](build-e310-fpga-kernel.md) | E310 板级集成与验证人员 | HDL、AES8、Vivado、Linux 源码和 ARM 工具链，打包另需板端程序、原厂 FIT 与审查记录 | `system_top.bit`、`zImage`、候选设备树、独立模块 `sle_pl_io_rx.ko` 和候选启动包 `sle-io.itb` |
| [WS63 常驻测试固件](build-ws63-firmware.md) | 配套终端开发者 | HiSpark SDK、RISC-V 工具链、项目配置 | 签名应用和 `build/ws63/nearlink/package/ws63-nearlink.fwpkg` |

## 按目标选择最短路线

首次构建软件栈请选 `arm` 组，按前置条件缓存 Cargo 依赖，再运行 `build_zlib.py` 一次构建两套 zlib。即使只运行宿主测试，Make 也会校验两套安装。

- **仅宿主离线测试**　准备好软件栈依赖后，运行 `make rust-test` 和 `make -f build-support/software/sle-stack/Makefile test`。后者已包含协议向量比对。
- **E310 用户态软件**　准备好软件栈依赖后，运行 `make arm`，从 `build/software/sle-stack/armv7/` 取出三个主程序。独立辅助工具用 `make e310-tools-arm` 生成到 `build/e310-tools/armv7/`。
- **E310 完整启动包**　选 `fpga` 和 `kernel` 两组，后者已包含 `arm` 组的输入。按 E310 教程构建位流和内核，用同一内核构建树编译驱动，再生成设备树并预检。正式组装 FIT 前需完成上面的两项用户态构建，准备原厂 FIT、静态 ARM 版 `timeout`、配置脚本和审查记录。打包器还会比对 Git `HEAD` 中的驱动源码。
- **WS63 固件**　选 `ws63` 组，运行 `make ws63-check` 校验配置，再运行 `make ws63-build` 编译并打包。该固件包只更新应用区。

## 参考

- [E310 板级位流构建与报告核对](../build-support/fpga/pl_io/board-build/README.md)
- [音频、视频与吞吐示例](../examples/)
- [IQ 扫描、WS63 跟踪解码与串口工具](../tools/)
- [第三方组件与许可说明](../THIRD_PARTY_LICENSES.md)
