# 构建 WS63 常驻测试固件

从仓库根目录运行以下命令，默认生成 **`build/ws63/nearlink/package/ws63-nearlink.fwpkg`**。同一份应用支持多种测试角色，复位后进入空闲态，通过串口选择模式。

```sh
make ws63-check
make ws63-build
```

## 1. 准备 SDK 和构建环境

首次构建请按[前置条件](prerequisites.md)准备 Linux 构建环境。使用 `ws63` profile 获取 HiSpark `fbb_ws63` 1.10.108（`e5358b13`），保留 SDK 配套的 RISC-V 交叉工具链及其目录结构。脚本调用 SDK 的 `build.py` 选择工具链。

```sh
make fetch-deps PROFILE=ws63
```

[构建脚本](../build-support/ws63/build.sh)固定使用仓库根目录的 `.venv/bin/python`。若尚未创建虚拟环境，可先执行以下命令。校验配置需要 `kconfiglib`，完整编译还需满足 SDK 的构建依赖。

```sh
python3 -m venv .venv
.venv/bin/python -m pip install kconfiglib
```

如需复用已有 SDK 或分开存放产物，在运行命令前设置相应环境变量。下表中的默认路径均相对仓库根目录。

| 变量 | 默认路径 | 用途 |
| --- | --- | --- |
| `FBB_SDK_DIR` | `dependencies/sdk/ws63-1.10.108-e5358b13/src` | 含可执行 `build.py` 的 SDK 源目录 |
| `FBB_CONFIG` | `platforms/ws63/firmware/nearlink/ws63_liteos_app.config` | 已存在的项目配置文件 |
| `FBB_BUILD_ROOT_PATH` | `build/ws63/nearlink` | 编译和打包输出根目录 |
| `FBB_SDK_WORK_ROOT` | `build/ws63` | SDK 工作目录，每次构建都会替换其中的 `sdk-shared` |

## 2. 校验或调整 Kconfig

运行 `make ws63-check`，等价于 `./build-support/ws63/build.sh check`。它只检查配置。脚本从 [fbb-project.toml](../platforms/ws63/firmware/nearlink/fbb-project.toml) 读取目标 `ws63-liteos-app`，把连字符换成下划线，再加 `.config` 得到默认文件名。

校验器用 SDK 的 `config.in` 和[项目 Kconfig](../platforms/ws63/firmware/nearlink/Kconfig) 解析配置，逐行比较 `CONFIG_名称=值` 与实际生效值。拼错名称、依赖未满足、选项互斥或数值越界导致赋值失效时，脚本报告行号并退出。通过时显示 `config check: OK`。

需要调整时，打开菜单，保存到当前项目配置，退出后重新校验。

```sh
./build-support/ws63/build.sh menuconfig
make ws63-check
```

保留 `CONFIG_AT_GLE=y` 和 `CONFIG_WS63_UNIFIED_APP=y`，关闭 `CONFIG_SAMPLE_ENABLE` 与 `CONFIG_ENABLE_PRODUCTS_SAMPLE`。统一应用会选中 `CONFIG_WS63_TIMING_SUITE` 和 `CONFIG_WS63_FACTORY_TX_ALIGNMENT`。

## 3. 构建并核对固件包

日常修改后运行 `make ws63-build` 增量构建。若需清理后全量重建，改用以下命令。它向 SDK 传入 `-c ws63-liteos-app`，随后继续打包。

```sh
./build-support/ws63/build.sh clean
```

两种构建都会先校验配置，再加锁复制 SDK，在工作副本中编译，避免中间库和其他生成文件写入源 SDK。脚本核对[项目 flashboot/main.c](../platforms/ws63/firmware/nearlink/flashboot/main.c) 与 SDK 原文件，确认唯一差异是 SWD 初始化后才覆盖副本。该初始化将 GPIO_13 设为 SWDIO、GPIO_14 设为 SWCLK。

[package-app.py](../build-support/ws63/package-app.py) 接收构建根目录和其下的 `package` 目录。它检查生成的 `mconfig.h`、SDK 默认应用分区偏移和容量，调用 SDK 打包器，再核对包头、CRC、两个目录项、载荷和填充。构建成功后，用最后打印的包大小和 SHA-256 核对制品。

| 相对 `FBB_BUILD_ROOT_PATH` 的路径 | 内容 |
| --- | --- |
| `output/ws63/acore/boot_bin/root_loaderboot_sign.bin` | RAM 加载器 |
| `output/ws63/acore/ws63-liteos-app/ws63-liteos-app-sign.bin` | 签名应用 |
| `package/ws63-nearlink.fwpkg` | 烧录用双条目包，文件名固定 |
| `package/ws63-liteos-app-sign.bin` | 校验后另存的签名应用 |

## 4. 烧录并检查启动状态

**此包只更新应用区。** 包内 RAM 加载器不会替换板上常驻的 FlashBoot，因此烧录此包不会更新 FlashBoot 的 SWD 引脚设置。保留板上引导程序和 NV，避免整片擦除。

1. 核对目标板的分区表与 SDK 默认布局，确认应用区偏移为 `0x30000`（XIP 地址 `0x230000`），容量可容纳签名应用。若不匹配，停止烧录。
2. 在支持 WS63 的厂商烧录工具（如 BurnTool）中选择目标板串口，载入 `ws63-nearlink.fwpkg`。按板卡说明和工具提示进入下载模式，完成烧录后复位。
3. 释放烧录串口，用串口终端连接 UART0（115200、8N1、CRLF）。依次发送 `AT+SLEVERSION` 和 `AT+SLESTATUS`，核对应用版本及空闲状态。更多命令见[常驻应用说明](../platforms/ws63/firmware/nearlink/README.md)。

## 5. 调试并解码跟踪记录（可选）

使用带有 `target/ws63.cfg` 的 OpenOCD 和配套脚本。根据探针从 [OpenOCD 配置目录](../platforms/ws63/config/) 选择 `ws63-cmsis-dap.cfg` 或 `ws63-jlink.cfg`，通过 `-f` 传入配置文件路径。两者默认关闭 Flash 写入。

通过串口触发测试后，用调试器暂停处理器，将完整的 `g_sle_debug_trace` 对象导出为 `trace.bin`（v1 共 10,272 字节）。[跟踪解码工具](../tools/ws63-trace/) 只接收停核后的二进制 RAM 快照，无法直接解析串口日志。

```sh
python3 tools/ws63-trace/ws63_trace_decode.py trace.bin \
  --output trace.json --events-jsonl events.jsonl
```

在 `trace.json` 中查看完整性和 API 调用时间，按事件查看时可用 `events.jsonl`。时间戳使用设备本地时钟。

## 许可与下一步

受 HiSpark SDK 许可边界约束，公开仓库仅分发应用源码与构建脚本，不分发预编译的 `.fwpkg`。详见[第三方许可说明](../THIRD_PARTY_LICENSES.md)。

继续[构建配套软件](build-software.md)，或返回[文档目录](README.md)。
