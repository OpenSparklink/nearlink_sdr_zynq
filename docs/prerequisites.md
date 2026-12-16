# 准备构建环境和外部依赖

在 Linux 宿主机上按目标准备工具、下载并校验外部依赖，随后就能开始构建软件栈、E310 FPGA 位流、内核与驱动，或 WS63 固件。以下命令都在仓库根目录执行，仓库和工具链路径请避开空格。

先从[依赖清单](../build-support/environment/deps-manifest.json)中选一个满足目标的最小 `--profile`。**首次构建完整软件栈，即使只运行 `make host`，也选 `arm`**。构建规则会校验宿主与 ARMv7 两套 zlib。

| 构建目标 | profile | 脚本准备的输入 |
| --- | --- | --- |
| 准备宿主依赖，已有两套 zlib 时构建宿主软件栈 | `host` | `mbedtls` 3.6.7、`zlib` 1.3.2 |
| 从零构建宿主或 ARMv7 软件栈 | `arm` | `mbedtls`、`zlib`、`arm-gnu-toolchain` 14.2.rel1 |
| E310 FPGA 位流及使用外部 AES 核的仿真 | `fpga` | `aes8`、`adi-hdl` |
| E310 内核与驱动 | `kernel` | `arm` 的三项输入和 `linux` 6.18.67 |
| WS63 固件 | `ws63` | `ws63` SDK |
| 准备全部外部输入 | `all` | 上述七项 |

只编译独立工具时，`make e310-tools` 使用宿主 C 工具链即可，`make e310-tools-arm` 可以单独获取 `--only arm-gnu-toolchain`。

## 1. 安装原生 Linux 构建工具

准备 Git、Bash、GNU Make、GNU coreutils、C 编译器及 binutils、Python 3.11+ 和 venv。解包需要支持 `tarfile.data_filter` 的 Python 补丁版本。使用清单中的 Arm GNU 工具链时，`uname -m` 须为 `x86_64` 或 `aarch64`。

以下以 Ubuntu 24.04 x86_64 为例。完整构建 E310 时安装以下三组工具。FPGA 阶段假定本机已有 Vivado 2025.2。若已用其他方式安装 rustup，可从第二组中去掉 `rustup`。

```sh
sudo apt-get update
sudo apt-get install -y --no-install-recommends \
  ca-certificates git build-essential python3 python3-venv python3-dev swig
python3 -B -c 'import sys, tarfile; assert sys.version_info >= (3, 11) and hasattr(tarfile, "data_filter")'

# Rust/C 软件栈、bindgen 和 ARMv7 zlib 自检
sudo apt-get install -y --no-install-recommends \
  rustup clang libclang-dev pkg-config qemu-user-static
test -x /usr/bin/qemu-arm-static

# E310 内核、驱动、设备树和启动包
sudo apt-get install -y --no-install-recommends \
  bc bison flex libssl-dev libelf-dev kmod device-tree-compiler
command -v modinfo && command -v modprobe && command -v dtc
```

| 目标 | 需要准备的工具 |
| --- | --- |
| ARMv7 软件与内核 | 第 3 节的 `arm` 和 `kernel` 组均提供 Arm GNU 14.2.Rel1（`arm-none-linux-gnueabihf`）。构建内核时显式使用 `build_kernel.py --native`。 |
| ARMv7 测试 | 软件栈测试可用 `QEMU_ARM=qemu-arm`。zlib 脚本固定调用 `/usr/bin/qemu-arm-static`。 |
| 驱动、设备树与打包 | `kmod` 提供 `modinfo` 和 `modprobe`。第 2 节的 `pylibfdt` 提供 Python 模块 `libfdt`。 |
| 可选的音频缓冲测试 | `pkg-config` 和 `libspa-0.2-dev` |
| WS63 固件 | `flock`（util-linux）、CMake 和 HiSpark SDK 要求的 RISC-V 工具链。仅运行 `make ws63-check` 时使用 SDK 和虚拟环境中的 `kconfiglib`，无需编译固件 |

`fetch_deps.py` 只准备清单内的输入，HiSpark 编译器需单独提供。

### 可选的 RTL 仿真工具

完整 PL I/O 和 SEC 回归需要同一套 Icarus Verilog 13 或更高版本的 `iverilog` 和 `vvp`。Ubuntu 24.04 自带的 12 版不支持传输和 ECDH 测试台中的 SystemVerilog `break`。已有合适版本时可跳过编译。

以下命令将 13.0 安装到用户目录，保留系统版本。源码和编译文件位于临时目录。

```sh
sudo apt-get install -y --no-install-recommends autoconf gperf bison flex
(
  set -e
  src=$(mktemp -d)
  git clone --depth 1 --branch v13_0 https://github.com/steveicarus/iverilog.git "$src"
  cd "$src"
  bash autoconf.sh
  ./configure --prefix="$HOME/.local/iverilog-13"
  make -j"$(nproc)"
  make install
)
```

使用上面的安装位置时，在运行仿真的同一会话中执行以下命令，确认两者都来自 `$HOME/.local/iverilog-13/bin` 且版本均为 13.0。

```sh
export PATH="$HOME/.local/iverilog-13/bin:$PATH"
command -v iverilog && command -v vvp
iverilog -V
vvp -V
```

## 2. 配置 Python 和 Rust

按 [requirements.lock](../build-support/environment/requirements.lock) 在仓库内安装 Python 依赖。[requirements.in](../build-support/environment/requirements.in) 列出直接依赖。若某个锁定版本不支持当前 Python，请用该包支持的较新 Python 创建虚拟环境，保留锁定版本。

```sh
python3 -m venv .venv
.venv/bin/python -m pip install -r build-support/environment/requirements.lock
.venv/bin/python -m pip check
build-support/environment/python.sh -B -c 'import kconfiglib, libfdt, numpy, scipy, serial, elftools'
```

[python.sh](../build-support/environment/python.sh) 和 Make 默认使用 `.venv/bin/python`，无需激活虚拟环境。仅运行依赖获取脚本时，系统 Python 的标准库即可满足 Python 依赖。

构建软件栈时，用 rustup 安装 [rust-toolchain.toml](../rust-toolchain.toml) 指定的 Rust 1.99.1、两个组件和 ARMv7 目标。Make 使用 Cargo 的 `--locked --offline` 模式，首次构建前先联网缓存依赖。

```sh
rustup toolchain install 1.99.1 --profile minimal --component rustfmt,clippy \
  --target armv7-unknown-linux-gnueabihf
rustc --version
cargo fmt --version
cargo clippy --version
rustup target list --installed | grep -Fx armv7-unknown-linux-gnueabihf
cargo fetch --locked
```

## 3. 获取并校验外部依赖

用 [fetch_deps.py](../build-support/environment/fetch_deps.py) 查看源地址、归档名和目标目录。下面以 `arm` 为例，按需替换 profile。

```sh
python3 -B build-support/environment/fetch_deps.py --list
python3 -B build-support/environment/fetch_deps.py --dry-run --profile arm
```

- `--list`、`--dry-run`、`--check` 三选一，默认查看 `all`。`--dry-run` 校验已有目标并列出缺失项的获取计划，全程不写文件、不联网。
- 省略这三个选项时执行获取，默认 profile 为 `host`。已有目标只在原地校验，脚本不会覆盖或修复它们。
- `--only NAME` 单独选择一项及其补丁，默认从 `all` 中选。若同时传 `--profile`，该项必须属于指定组。

### 选择归档校验方式

清单已固定 Mbed TLS 和 zlib 的归档 SHA-256。`--profile host` 无需手动传入摘要。`arm-gnu-toolchain` 和 `linux` 的 `archive_sha256` 为 `null`。首次获取这两项时，从官方可信渠道核对与 `--list` 中**归档名、版本及宿主架构**对应的 SHA-256，用可重复的 `--sha256 NAME=HEX` 传入每项的 64 位十六进制摘要。该参数只接受本次选中且缺少摘要的项。

例如，准备 `arm` 时，运行前将 `ARM_GNU_SHA256` 设为对应的官方摘要。

```sh
python3 -B build-support/environment/fetch_deps.py --profile arm \
  --sha256 "arm-gnu-toolchain=${ARM_GNU_SHA256:?}"
```

准备 `kernel` 或 `all` 时，改用相应 profile，并在同一命令中追加 `--sha256 "linux=${LINUX_SHA256:?}"`。若已获取过目标，事后追加摘要不会重新校验原始下载包。

如果接受缺少归档认证的风险，可显式选择下列方式。脚本会报告实际观察到的摘要，仍会执行清单规定的文件或目录检查。未固定摘要时，Linux 只核对指定文件，Arm 工具链只检查目标声明、工具可执行性和 sysroot 头文件，不能据此确认整个归档的来源。

```sh
python3 -B build-support/environment/fetch_deps.py --profile arm --accept-unpinned
```

### 准备 FPGA、内核和 WS63 源码

只构建 FPGA 或 WS63 时，直接运行对应的一组命令，无需为这两个 profile 补充归档摘要。

```sh
# FPGA
python3 -B build-support/environment/fetch_deps.py --profile fpga
export SLE_AES8_SOURCE="$PWD/dependencies/third-party/aes8"
test -f "$SLE_AES8_SOURCE/LICENSE"

# WS63
python3 -B build-support/environment/fetch_deps.py --profile ws63
```

- `aes8` 按[固定版本清单](../build-support/fpga/sec/aes8-source.json)核对归档和文件。仿真用 `SLE_AES8_SOURCE` 指向解包后包含 `LICENSE` 的源码根目录。集成位流时，向 `integrate.py` 显式传入 `--secure-aes8-source "$SLE_AES8_SOURCE"`。
- `adi-hdl` 自动校验源码和补丁归档，应用 ANTSDR v0.38 补丁，再校验[基线文件摘要](../build-support/fpga/pl_io/reset/baseline-sha256.json)和完整源码树摘要。
- `linux` 自动校验并依次应用 [6 个 ANTSDR 基础补丁](../build-support/environment/kernel/patches/6.18.67/base/)，写入 `.ant-series`，复核指定文件并在源码树上级生成 `SHA256SUMS`。无需手动重复打补丁。
- `ws63` 按标签 `1.10.108` 浅克隆，核对固定提交 `e5358b13…` 和 `src/build.py` 的执行权限。

获取 `arm` 或 `kernel` 组后，在默认安装路径核对交叉编译器。预期目标为 `arm-none-linux-gnueabihf`，Arm GNU 14.2.Rel1 对应的 GCC 版本为 `14.2.1`。

```sh
toolchain=dependencies/toolchains/arm-gnu-toolchain-14.2.rel1-$(uname -m)-arm-none-linux-gnueabihf
"$toolchain/bin/arm-none-linux-gnueabihf-gcc" -dumpmachine
"$toolchain/bin/arm-none-linux-gnueabihf-gcc" -dumpfullversion
```

### 从本地归档获取依赖

将归档按 `--list` 给出的文件名放入缓存目录。用 `--archive-cache DIR` 只从该目录读取，摘要要求与联网时相同。例如只准备 HDL 时，缓存中须同时有 ADI HDL 和 ANTSDR 补丁归档。

```sh
python3 -B build-support/environment/fetch_deps.py --only adi-hdl \
  --archive-cache dependencies/archives
```

`--offline` 默认读取依赖根目录下的 `archives/`，显式指定的 `--archive-cache` 优先。离线获取包含 `ws63` 的组时，SDK 必须已在目标目录中，且保留 `.git`。

## 4. 编译宿主和 ARMv7 的 zlib 1.3.2

完整软件栈需要这一步。只构建 FPGA、内核驱动、WS63 固件或独立 E310 工具时可跳过。`fetch_deps.py` 只准备 zlib 归档，[build_zlib.py](../build-support/environment/build_zlib.py) 在一次调用中依次构建 `host` 和 `armv7`，没有单架构开关。

确认 `arm` 组已就绪，且 `/usr/bin/qemu-arm-static` 可执行。先创建父目录，再将 `--out` 设为尚不存在的 `local/build/pl_io-zlib-*` 直接子目录。再次执行请换新目录名。

```sh
mkdir -p local/build
python3 -B build-support/environment/build_zlib.py --out local/build/pl_io-zlib-01
python3 -B build-support/environment/build_zlib.py --verify-only
```

第一条 Python 命令对宿主运行 `make test`，对 ARMv7 用 QEMU 运行上游示例，并复用已通过校验的安装。日志和 `result.json` 放在 `--out` 中。第二条命令复验归档、原始源码和两套安装清单。默认安装位置如下。

| 架构 | 静态库 | 同一安装前缀下的其他文件 |
| --- | --- | --- |
| 宿主 | `dependencies/toolchains/zlib-1.3.2/host/lib/libz.a` | `include/zlib.h`、`include/zconf.h`、`build-manifest.json` |
| ARMv7 | `dependencies/toolchains/zlib-1.3.2/armv7/lib/libz.a` | `include/zlib.h`、`include/zconf.h`、`build-manifest.json` |

## 5. 核对目录和环境变量

默认沿用以下目录即可。表中路径相对于 `dependencies/`，`<arch>` 取自 `uname -m`。

| 依赖 | 默认目录或文件 | 自定义路径的入口 |
| --- | --- | --- |
| `mbedtls` | `third-party/mbedtls-3.6.7` | Make 的 `MBEDTLS_DIR` |
| `zlib` | `toolchains/zlib-1.3.2/archives/zlib-1.3.2.tar.gz` | `SLE_TOOLCHAINS` 或 `build_zlib.py --toolchains` |
| `arm-gnu-toolchain` | `toolchains/arm-gnu-toolchain-14.2.rel1-<arch>-arm-none-linux-gnueabihf` | `SLE_TOOLCHAINS`、`ARM_GCC_DIR`、`ARM_CC` |
| `aes8` | `third-party/aes8` | 仿真用 `SLE_AES8_SOURCE` 或 `--aes8-source` |
| `adi-hdl` | `sources/hdl-fixed-1978df29-v038/hdl-ant-derived` | 板级集成脚本的 `--baseline` |
| `linux` | `sources/linux-6.18.67/linux-ant` | `build_kernel.py --source`，默认目录不存在时回退到上级目录 |
| `ws63` | `sdk/ws63-1.10.108-e5358b13` | `FBB_SDK_DIR` 指向其中的 `src/` |

`fetch_deps.py --deps-root DIR` 只改变获取和检查的根目录。该脚本不读取下表的构建变量。使用自定义目录时，检查也要传同一个 `--deps-root`。

| 入口 | 可调整的变量与默认行为 |
| --- | --- |
| [Make 工具链](../build-support/environment/toolchains.mk) | `SLE_TOOLCHAINS` 默认为 `dependencies/toolchains`。`ARM_GCC_DIR` 默认为其下与宿主架构匹配的工具链目录。`ARM_CC` 默认为该目录下的 `bin/arm-none-linux-gnueabihf-gcc`。用 Make 命令行变量 `PYTHON=...` 可覆盖解释器 |
| [软件栈](../build-support/software/sle-stack/mk/common.mk) | `CC`、`AR`、`CARGO` 选择宿主工具。`ARM_AR` 默认把 `ARM_CC` 中的 `-gcc` 换成 `-ar`。`QEMU_ARM` 默认是 `/usr/bin/qemu-arm-static` |
| [Rust 绑定](../software/common/build.rs) | `SLE_ARM_SYSROOT` 默认为仓库默认 Arm 工具链下的 `arm-none-linux-gnueabihf/libc`。绑定脚本固定读取默认路径的 Mbed TLS 和 zlib 头文件，[宿主测试](../software/compatibility/build.rs)也固定链接默认路径的 zlib。迁移依赖时请确保这些路径仍可访问 |
| zlib | `--toolchains` 优先于 `SLE_TOOLCHAINS`，目录下须保留默认的 Arm 工具链目录名。脚本自行选择编译器，不读取 `ARM_GCC_DIR`、`ARM_CC` 或 `QEMU_ARM` |
| [内核](../build-support/environment/kernel/build_kernel.py) | `SLE_KERNEL_NATIVE=1` 等效于 `--native`，按 `ARM_CC`、`ARM_GCC_DIR`、`SLE_TOOLCHAINS` 的优先级找交叉编译器，名称须以 `gcc` 结尾。 |
| [FPGA 构建](build-e310-fpga-kernel.md) | `SLE_VIVADO_THREADS` 默认取 CPU 数与 4 的较小值，无法检测时用 4。`SLE_VIVADO_OOC_JOBS` 默认为 1。 |
| [WS63](../build-support/ws63/build.sh) | `FBB_SDK_DIR` 默认是 `dependencies/sdk/ws63-1.10.108-e5358b13/src`。`FBB_CONFIG` 默认是 `platforms/ws63/firmware/nearlink/ws63_liteos_app.config`。`FBB_BUILD_ROOT_PATH` 默认是 `build/ws63/nearlink`。`FBB_SDK_WORK_ROOT` 默认是 `build/ws63`，构建会刷新其下的 `sdk-shared` 副本 |

## 6. 校验并开始构建

将下例的 `arm` 换成已获取的 profile。若只获取单项，改用相同的 `--only NAME`。

```sh
python3 -B build-support/environment/fetch_deps.py --check --profile arm
```

- 确认每一项均为 `READY` 且退出码为 0。`MISSING` 表示缺少目标，按第 3 步补齐。`ERROR` 表示检查出错，按提示核对路径、架构、文件或提交。任一项缺失或出错都会返回 1。
- 确认软件栈的 `build_zlib.py --verify-only` 也返回 0。`fetch_deps.py --check` 对 zlib 只检查归档。
- 确认所选目标的宿主工具可用。依赖检查不会运行 Vivado、编译器或固件构建。

按目标继续阅读[构建软件栈](build-software.md)、[构建 E310 FPGA 位流、内核与驱动](build-e310-fpga-kernel.md)或[构建 WS63 固件](build-ws63-firmware.md)。
