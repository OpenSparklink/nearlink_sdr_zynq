# 从源码构建 E310 位流、Linux 内核与候选 FIT 启动包

按以下四个阶段构建 ANTSDR E310 的启动包。前两阶段可以独立进行。请保留完整的构建目录，后续步骤会读取其中的源码、清单和报告。

| 阶段 | 输入 | 输出与去向 |
| --- | --- | --- |
| 1. FPGA | 固定版本的 ANT HDL、工程 RTL、AES8、VCXO 约束 | `system_top.bit`、集成清单和布线报告，供阶段 4 使用 |
| 2. Linux 6.18.67 | Linux 源码、E310 补丁、ARM 交叉工具链 | `obj/` 中的 `zImage`、`zynq-ant.dtb`、`System.map`、`Module.symvers`，供阶段 3 和 4 使用 |
| 3. PL I/O 驱动 | 阶段 2 的内核构建树、驱动与 UAPI 源码 | `sle_pl_io_rx.ko` 和 `build-manifest.json`，供阶段 4 使用 |
| 4. 设备树与启动包 | 前三阶段产物、原厂 E310 FIT、板端程序和审查记录 | 候选 DTB、`sle-io.itb`、独立模块、用户态工具与校验清单 |

先按 [prerequisites.md](prerequisites.md) 准备 `fpga` 和 `kernel` 两个 profile。使用 Python 3.11 或更高版本，报告汇总需要 Matplotlib，设备树和 FIT 操作需要能 `import libfdt`。宿主机还需提供 `modinfo`、`modprobe` 和 `sha256sum`。

**正式组装前需要自行准备原厂 FIT、静态 ARM 版 `timeout`、板端配置脚本和针对本次构建的审查记录。** 缺少审查记录时仍可完成设备树与打包预检。正式打包还会读取 Git `HEAD` 中的驱动源码，请从有提交历史的 Git 工作副本开始。

在仓库根目录打开一个 Bash 会话，激活项目 Python 环境。以下命令沿用同一组变量。每次重建请换一个未使用的 `RUN`，让脚本创建各自的输出目录。

```bash
source .venv/bin/activate
RUN=e310-ft2-12ns-01
PL=build-support/fpga/pl_io
BOARD=$PL/board-build
DRIVER=$PL/board-driver
FPGA=local/build/pl_io-board-build-$RUN
KERNEL=local/build/$RUN-kernel
OBJ=$KERNEL/obj
MOD=local/build/$RUN-module
DT=local/build/$RUN-dt
PKG=local/build/$RUN-package
BASELINE=dependencies/sources/hdl-fixed-1978df29-v038/hdl-ant-derived
export SLE_AES8_SOURCE="$PWD/dependencies/third-party/aes8"
```

## 阶段 1　用 Vivado 2025.2 构建 E310 位流

目标器件为 `xc7z020clg400-2`，默认板型为 `e310`。位流组合了 AGPLv3 自研 RTL 和 ADI、Ettus 上游逻辑，公开仓库不分发预编译位流。请在本地构建使用，分发前参阅 [THIRD_PARTY_LICENSES.md](../THIRD_PARTY_LICENSES.md)。

### 选择 Vivado 执行环境

将 `SLE_VIVADO_BIN` 指向包含 `vivado` 的目录。以下为默认路径，按安装位置调整。

```bash
export SLE_VIVADO_BIN=/opt/Xilinx/2025.2/Vivado/bin
```

[vivado_local.py](../build-support/fpga/vivado_local.py) 仅在环境中的 `CONTAINER_ID` 与 `SLE_VIVADO_CONTAINER` 相等时直接执行命令。按所处环境选择一种方式。

- **Distrobox** 默认调用 `distrobox enter -n vivado -- …`。容器名可通过 `SLE_VIVADO_CONTAINER` 修改。确保容器内工具目录正确，并能按相同绝对路径访问构建树。已在匹配的容器内时，执行器会直接调用工具。
- **原生 Vivado** 在专用的宿主机 Bash 会话执行下行命令，让两个变量显式相等。仅把容器名设为空、同时让 `CONTAINER_ID` 保持未定义，仍会调用 Distrobox。执行器写入摘要的 `executor` 字段固定为 `local-distrobox`，可查 `commands.json` 确认实际命令。

```bash
export CONTAINER_ID='' SLE_VIVADO_CONTAINER=''
```

### 可选预检原厂块设计

若要先验证 Vivado 能生成原厂块设计（BD）和 IP，在单独目录执行以下命令。`--baseline-bd` 跳过 PL I/O 集成，随后 `run.py` 会启动 Vivado，但不进行整板综合或生成位流。

```bash
BD=local/build/pl_io-board-build-$RUN-bd
python3 -B "$BOARD/integrate.py" --out "$BD" --baseline "$BASELINE" --baseline-bd
python3 -B "$BOARD/run.py" --out "$BD" --prepared
```

### 集成 FT2、SEC 和 VCXO

确认 `$BASELINE` 含 `projects/ant` 和 `library`，`$SLE_AES8_SOURCE` 指向含 `LICENSE` 的解包根目录。集成脚本核对[基线文件](../build-support/fpga/pl_io/reset/baseline-sha256.json)和 [AES8 清单](../build-support/fpga/sec/aes8-source.json)，在新建的 `local/build/pl_io-board-build-*` 副本内修改设计。

**本教程的 E310 FT2 配置使用 FCLK0 83.333 MHz（周期 12 ns）。** 集成时务必传入 `--cpu-period-ns 12`。省略该参数会采用脚本默认值 10 ns（100 MHz）。切换频率时请使用新的 `RUN`，重新集成并构建位流。

集成脚本同时修改构建副本中的 PS7 时钟配置和 `clk_fpga_0` 的 XDC 约束。IO PLL 为 1000 MHz，两级分频为 4 和 3。跨域保持总线和格雷码路径仍使用独立的 10 ns 数据路径时限。

`--vcxo-clock` 为 40 MHz 输入添加时钟约束，`--vcxo-manifest` 校验并安装 VCXO 逻辑与跨时钟域（CDC）约束。按需在集成命令中追加以下参数。

- `--timed-fastlock` 要求 `--ft2-link`，让 PL 通过 AD9361 控制引脚定时切换两组预载配置。阶段 4 会据此生成配套设备树。
- `--self-mask-tail-pairs N` 仅填写本板实测的回复自遮蔽尾长，范围为 0 至 4000 对采样。省略时写入 `0xffffffff` 表示未知，终端可能在首次广播前返回 `EOPNOTSUPP`。不要用 0 代替未知值。

```bash
python3 -B "$BOARD/integrate.py" --out "$FPGA" --baseline "$BASELINE" \
  --control gateware/rtl/control/rx_control/sle_pl_io_rx_control.v \
  --cdc gateware/rtl/control/constraints.tcl \
  --secure-aes8-source "$SLE_AES8_SOURCE" --ft2-link --cpu-period-ns 12 \
  --vcxo-clock --vcxo-manifest gateware/clocking/vcxo/manifest.json
INTEGRATION=$FPGA/candidate-integration.json
python3 -B "$BOARD/run.py" --out "$FPGA" --prepared --dry-run
```

核对 `$INTEGRATION` 中的 `io_v1.build_id` 和集成选项。确认 `cpu_clock.period_ns` 为 `12`、`divisors` 为 `[4, 3]`、`requires_preload_clock_setup` 为 `true`。`--dry-run` 只校验板型、构建标识、已准备的输入和绑定的脚本，不写文件，也不启动 Vivado。通过后在同一目录执行一次正式构建。

```bash
python3 -B "$BOARD/run.py" --out "$FPGA" --prepared --summary
python3 -B "$BOARD/audit_release.py" --inventory "local/build/$RUN-inventory.json"
```

### 核对位流与布线报告

先在 `$FPGA/summary.json` 确认 `vivado_rc` 为 0、`inputs_unchanged` 为 `true`。位流位于 **`$FPGA/results/projects/ant/ant.runs/impl_1/system_top.bit`**。`results-manifest.json` 记录结果文件的 SHA-256。已有 `commands.json` 或 `results/` 的目录不能再次运行正式构建。

`--summary` 将汇总写入 `$FPGA/report-summary/`，包含 `summary.md`、`reports.json` 和 `comparison.png`。若仅汇总失败，修复依赖后可运行 `python3 -B "$BOARD/summarize_reports.py" "$FPGA" --out "$FPGA/report-summary"`。审计脚本的 `--inventory` 会收集本地所有已有明确返回码的 E310 构建，包括失败记录。它不判定本次构建是否合格。

在 `$FPGA/results/reports/` 逐项复核以下报告。缺失或异常时先查明原因。

| 报告 | 检查内容 |
| --- | --- |
| `clocks.rpt` | `clk_fpga_0` 的周期为 `12.000` ns（83.333 MHz），源为 PS7 的 `FCLKCLK[0]`。 |
| `route-status.rpt`、`timing-route.rpt`、`timing-gate.tsv` | 全部可布线网络完成布线且无错误。建立、保持、脉宽均有有效端点，失败数为 0，WNS、WHS、WPWS 非负。交叉核对建立和保持裕量。 |
| `check-timing.rpt`、`cdc-route.rpt`、`exceptions.rpt` | 排查无时钟和未约束的内部端点，核查外部 I/O 延迟。逐条复核关键跨域路径、同步器和例外约束，尤其是停机协调逻辑。 |
| `bus-skew.rpt`、`drc-route.rpt`、`methodology-route.rpt` | 可比较总线的偏斜裕量非负，核实 `NA` 是否只涉及单端点。排除 DRC 错误和严重警告，复核方法学告警。 |
| `vcxo-release-endpoints.tsv`、`vcxo-release-every-clr-max.rpt`、`vcxo-release-every-clr-min.rpt` | 对照 [VCXO 检查脚本](../platforms/e310/fpga/ant/board_vcxo_checks.tcl)核实同一实例的 44 个复位 CLR 端点，逐个检查最大和最小路径及恢复、移除时序。 |

`deployment_allowed` 始终为 `false`，表示构建流程不批准部署，也不向板卡写入内容。更多细节见 [board-build/README.md](../build-support/fpga/pl_io/board-build/README.md)。

## 阶段 2　交叉编译 Linux 6.18.67

推荐用宿主机的 ARM GNU 工具链。以下示例使用 `kernel` profile 准备的源码。若工具链装在其他位置，可设 `ARM_GCC_DIR` 指向工具链根目录，或设 `ARM_CC` 指向名称以 `gcc` 结尾的 ARM 交叉编译器。

```bash
python3 -B build-support/environment/kernel/build_kernel.py --native \
  --work "$KERNEL" --source dependencies/sources/linux-6.18.67/linux-ant --jobs 10
cat "$OBJ/include/config/kernel.release"
```

[内核脚本](../build-support/environment/kernel/build_kernel.py) 要求使用 `--work` 指定源码树外尚不存在的工作目录，不接受 `--out`。`--jobs` 默认为 10，必须为正整数。`SLE_KERNEL_NATIVE=1` 与传入 `--native` 等效。原生构建将交叉编译前缀保存在 `$KERNEL/.native-cross-compile`，供模块构建复用。

省略 `--source` 时优先使用上例目录，若该目录不存在则使用其父目录。也可直接传入含 `Makefile` 的原版 Linux 6.18.67 解包目录。脚本复制源码到 `$KERNEL/linux`，校验[基础补丁](../build-support/environment/kernel/patches/6.18.67/base/)并按清单顺序应用 6 个补丁。带匹配 `.ant-series` 的源树跳过这 6 个补丁。随后脚本检查板级 defconfig 并应用以下增量。

| 补丁 | 应用条件及用途 |
| --- | --- |
| `board-identity.patch` | 始终应用，增加 SPI NOR 唯一标识输出并按设备树别名固定 IIO 编号。 |
| `fastlock-spi.patch` | 始终应用，将每组 AD9361 Fastlock 配置的加载或保存合并为一次 SPI 消息。脚本没有 `--fastlock-spi` 选项。 |
| `fastlock-pio.patch` | 仅指定 `--fastlock-pio` 时追加。预先准备 SPI 消息，Cadence 控制器对符合条件的短传输尝试轮询，未及时就绪时回到中断路径。 |

这些 SPI 补丁影响配置读写。阶段 1 的 `--timed-fastlock` 控制引脚切换，配套设置由阶段 4 的设备树完成。两阶段脚本没有要求同时启用 `--fastlock-pio` 和 `--timed-fastlock`。

**可选离线 Podman 构建**。省略 `--native` 并取消 `SLE_KERNEL_NATIVE`，将新工作目录放在 `local/build/` 下。需自行准备脚本指定 ID 的本地镜像，或将匹配的归档放在 `dependencies/toolchains/antsdr-e310-linux-6.18.67-amd64/builder-amd64.tar.zst`。脚本核对归档摘要后导入，构建时禁用网络和镜像拉取。

确认版本为 **`6.18.67-antsdr-sle-pl_io`**，并检查 `$KERNEL/` 下的四个关键产物。保留同一次构建的完整工作目录。

| 路径 | 后续用途 |
| --- | --- |
| `obj/arch/arm/boot/zImage` | 装入 FIT 的 ARM 内核镜像 |
| `obj/arch/arm/boot/dts/xilinx/zynq-ant.dtb` | 生成候选设备树的固定基底 |
| `obj/System.map` | 打包时在内核中定位导出符号和 CRC 表 |
| `obj/Module.symvers` | 树外模块编译时使用的导出符号与版本信息 |

```bash
BASE_DTB=$OBJ/arch/arm/boot/dts/xilinx/zynq-ant.dtb
ls -l "$OBJ/arch/arm/boot/zImage" "$BASE_DTB" "$OBJ/System.map" "$OBJ/Module.symvers"
```

## 阶段 3　编译 PL I/O 树外内核模块

将阶段 2 可写的 `obj/` 目录传给 `--kernel-build`。脚本先核对 `include/generated/utsrelease.h` 和 `Module.symvers`，再使用同一内核树编译、链接模块。

```bash
python3 -B "$DRIVER/build_module.py" --kernel-build "$OBJ" --out "$MOD"
modinfo -F vermagic "$MOD/sle_pl_io_rx.ko"
```

脚本自动调用 `modinfo`，若 `vermagic` 与下行不符，脚本会删除该模块并报错。

```text
6.18.67-antsdr-sle-pl_io SMP preempt mod_unload modversions ARMv7 p2v8
```

成功后保留 `$MOD/sle_pl_io_rx.ko` 和同目录的 `build-manifest.json`。清单记录构建命令、退出码、源码与模块摘要及版本信息。排错时查看 `build.stdout`、`build.stderr` 和 `modinfo.txt`。

## 阶段 4　准备设备树并组装候选 FIT

这一阶段涉及三份设备树。内核构建出的 `zynq-ant.dtb` 是编辑基底，原厂 FIT 内嵌的 DTB 用来确认镜像来源，生成的候选 DTB 才与新位流配套。

### 生成候选设备树

将内核的基底 DTB 和阶段 1 构建根目录中的集成清单传给 [prepare_dt.py](../build-support/fpga/pl_io/board-driver/prepare_dt.py)。

```bash
python3 -B "$DRIVER/prepare_dt.py" --base "$BASE_DTB" \
  --integration "$INTEGRATION" --out "$DT"
```

脚本核对基底 DTB 的固定摘要和位流能力，移除原厂收发 DMA 节点与相应引用，为 `sle,phy-frame` 配置控制和传输两个窗口、中断及 HP1 DMA。若集成了定时 Fastlock，还会设置 `sle,timed-fastlock` 和 AD9361 收发引脚控制属性。检查 `$DT/pl_io-record-candidate.dtb` 及 `$DT/dt-manifest.json`，确认 `all_non_target_properties_equal` 为 `true`。

### 核对原厂 FIT 并预检

从自己的 E310 原厂启动介质取得与板型匹配的 FIT，先保存可恢复的完整原件。以下假设已核实来源的工作副本位于 `local/inputs/e310-factory.itb`。在可信副本上计算并保存两项 SHA-256，之后用这组值核对输入。单独对未知文件计算摘要不能证明来源。

```bash
FIT=local/inputs/e310-factory.itb
FIT_SHA=$(sha256sum "$FIT" | cut -d ' ' -f 1)
FIT_DT_SHA=$(python3 -B - "$FIT" <<'PY'
import hashlib, libfdt, pathlib, sys
tree = libfdt.Fdt(pathlib.Path(sys.argv[1]).read_bytes())
data = tree.getprop(tree.path_offset("/images/fdt@1"), "data")
print(hashlib.sha256(data).hexdigest())
PY
)
printf '%s\n' "$FIT_SHA" "$FIT_DT_SHA"
```

预检时可同时省略三个 FIT 参数。只要传入其中一个，就必须提供全部三个。`--dtb` 仅供预检逐字节比对候选设备树。

```bash
python3 -B "$PL/board-candidate/package.py" --dry-run \
  --integration "$INTEGRATION" --kernel-build "$OBJ" \
  --dtb "$DT/pl_io-record-candidate.dtb" \
  --fit "$FIT" --fit-sha256 "$FIT_SHA" --fit-dt-sha256 "$FIT_DT_SHA"
```

预检检查构建标识、板型、源码与脚本摘要、`summary.json` 及其绑定的 `results-manifest.json`。它还比较构建根目录与 `results/` 下的集成清单，核对收发标记、原生位流头、器件和顶层、位流摘要及 `cpu-address-map.tsv` 中的窗口，拒绝遗留 DMA 资源。脚本从 `$OBJ` 重新生成设备树并检查引用。

预检成功会输出 `PASS: build identity, routed address map and production DT`。此时没有生成 FIT，也未检查模块 ABI、运行时文件或审查记录。

### 准备正式打包的输入

先按[构建软件栈](build-software.md)准备 Rust、Mbed TLS 和两套 zlib，再构建 ARMv7 程序。以下示例假设另行准备的文件放在 `local/inputs/` 中。路径可调整，但必须与审查记录一致。若第一条命令无法解析 `HEAD`，请先换用包含对应提交的 Git 工作副本。

```bash
git rev-parse --verify HEAD
make arm
make e310-tools-arm
RUNTIME=build/software/sle-stack/armv7
TOOLS=build/e310-tools/armv7
TIMEOUT=local/inputs/timeout
CONFIG=local/inputs/configure.sh
REVIEW=local/inputs/$RUN-acceptance.json
PROFILE_SHA=$(sha256sum "$TOOLS/profile" | cut -d ' ' -f 1)
sha256sum "$MOD/sle_pl_io_rx.ko" "$TIMEOUT" "$CONFIG" \
  "$TOOLS/profile" "$TOOLS/configure_tx" "$RUNTIME/sle_io_probe" \
  "$RUNTIME/sle_pl_io_tnode" "$RUNTIME/sle_pl_io_gnode"
```

- **模块源码与 ABI**。正式打包会用 `git show HEAD:路径` 逐一比较驱动 Makefile、源文件、私有头和 UAPI 与磁盘内容，同时核对模块构建清单。源码压缩包或没有提交的仓库无法完成这一步。脚本检查模块摘要、ARM 可重定位 ELF、`vermagic` 和 `zImage` 中的版本串，再用同次构建的 `System.map` 定位解压内核中的 CRC 表，与 `modprobe --show-modversions` 提取的每个模块符号逐项比较，必须包含 `module_layout`。遇到 `kernel module symbol ABI mismatch` 时用该内核的 `obj/` 重建模块并更新审查记录。
- **运行时文件**。上面列出的 8 个文件均须绑定摘要。除模块与 `configure.sh` 外，6 个程序都必须是静态 ARM 小端 ELF32 可执行文件，无 `DYNAMIC` 或 `INTERP` 段。自备的 `timeout` 需支持 `-s TERM -k 1s 5s`。按照本板的启动环境编写、审查 `configure.sh`，在绑定驱动前完成配置和读回，失败时停止。脚本在包内应使用重命名后的 `pl_io_configure_profile` 和 `pl_io_configure_tx`。

### 整理本次构建的审查记录

将本次工程审查记录保存到 `$REVIEW`，供 `--acceptance` 读取。仓库没有从前述构建结果自动生成完整记录的入口。以下按完整报告流程列出 [package.py](../build-support/fpga/pl_io/board-candidate/package.py) 对 JSON 的要求。请保留被引用的原始文件，使用绝对路径和小写 SHA-256。

| 字段 | 填写依据 |
| --- | --- |
| `schema`、`scope`、`board`、`build_id` | 依次为数字 `1`、`secure-native-security`、`e310` 及集成清单的 `io_v1.build_id`，后者为 64 个小写十六进制字符。 |
| `release_qualified`、`hil_passed` | 均为布尔值 `false`。离线组装不声明发布合格或硬件在环测试通过。 |
| `checks` | 逐项审查 `source_identity`、`sta_internal`、`stop_coordinator_cdc`、`pins_ps_unchanged`、`tail_scope_retained`、`recovery_plan`。脚本要求恰好这 6 项且全部为 `true`。 |
| `artifacts.bit` | `path` 指向阶段 1 的实际 `system_top.bit`，`sha256` 为其摘要。脚本还会核对 `artifacts` 中其他条目的文件与摘要。 |
| `runtime`、`reports`、`sources` | 三个非空对象，均按文件路径映射到摘要。`runtime` 的键必须是上述 8 个输入文件解析后的绝对路径。`reports` 和 `sources` 记录所审查的实际报告和源码。脚本核对已列文件的摘要，报告内容仍需人工复核。 |
| `proofs` | 下表的 11 个键，不能增减。每项含验证结果 JSON 的 `path` 和 `sha256`，以及非空的 `inputs` 对象，按验证输入路径映射到摘要。 |

除 `driver` 外，结果 JSON 的 `status` 必须为 `PASS`，缺少 `status` 才读取 `result`。部分记录还要求以下数据。

| 验证记录键 | 额外检查 |
| --- | --- |
| `C`、`SECURE-contract`、`SECURE-ACTIVATE-contract`、`LMAC-contract` | 检查通用结果和输入摘要。 |
| `driver` | `exit_code` 为 0 且 `source_unchanged` 为 `true`。单独的驱动自检 `result.json` 不含这两项。 |
| `SECURE-DATA` | 7 个数据用例、2 个 125 µs 回复用例和缓存重传，接收生命周期通过，核对空自身帧、受保护对端、计数器和拆链。 |
| `SECURE-QUEUE` | `results` 日志覆盖接收认证模型、1、17、115、251 字节队列各 5 例、AES8 跨域、CCM 清除和安全激活的正常及异常场景。精确匹配规则见脚本的 `secure_queue_proof_valid()`。 |
| `SECURE-ACTIVATE` | 5 个用例，检查同一连接、所有权保留、公开结果和擦除。 |
| `SECURE-NATIVE` | `commands` 非空，每条命令的 `exit` 等于 `expected`，后者默认 0。 |
| `LMAC-BIDIR`、`LMAC-mirror` | 双向验证包含 5 个用例且启用安全数据路径，镜像验证包含 13 个用例。 |

全部 11 项验证都须在执行前对实际输入文件计算 SHA-256，写入结果 JSON 的 `inputs`，执行结束后重新计算并写入 `inputs_after`。两份非空路径到摘要的映射必须与审查记录中该项的 `inputs` 完全相同，打包时还会重新读取这些文件核对摘要。缺少执行前快照时请重新运行验证，不能用事后计算的摘要补填。若证据不足，请保留预检结果，补齐实际验证后再继续。不要用示例值或自填通过标记代替验证结果。

### 生成并核验启动包

正式打包要求 `--out` 是 `local/build/` 的直接子目录且尚未创建。确认原厂 FIT 的 `/images/` 下有内嵌数据的 `linux_kernel@1`、`fpga@1`、`fdt@1` 和配套 `ramdisk@1`。内核与 FPGA 的 `hash@1` 算法必须为 `md5`。脚本重新生成候选 DTB，因此本次调用省略 `--dtb`。

```bash
python3 -B "$PL/board-candidate/package.py" \
  --integration "$INTEGRATION" --kernel-build "$OBJ" \
  --fit "$FIT" --fit-sha256 "$FIT_SHA" --fit-dt-sha256 "$FIT_DT_SHA" \
  --module "$MOD/sle_pl_io_rx.ko" --acceptance "$REVIEW" \
  --profile "$TOOLS/profile" --profile-sha256 "$PROFILE_SHA" \
  --tx-config "$TOOLS/configure_tx" --retained-runtime-dir "$RUNTIME" \
  --retained-timeout "$TIMEOUT" --retained-config "$CONFIG" --out "$PKG"
(cd "$PKG" && sha256sum -c SHA256SUMS)
python3 -B verification/platform/e310/pl_io/board-candidate/run_checks.py --package "$PKG"
```

组装器要求 FIT 属性的差异恰好是内核、位流、设备树的三项 `data` 和内核、位流的两项 `hash@1/value`。其余属性和原厂根文件系统保持原样。它不会重算设备树哈希或重新签名。有额外哈希或签名的镜像需要另行确认兼容性。最后一条命令会检查包内摘要、模块格式、FIT 载荷、已有哈希和 gzip 格式的 ramdisk。

在 `$PKG/` 中应能找到以下文件。

| 用途 | 文件 |
| --- | --- |
| 启动与驱动 | `sle-io.itb`、`sle_pl_io_rx.ko`。模块单独交付，未写入 ramdisk。 |
| 板端工具 | `sle_io_probe`、`sle_pl_io_tnode`、`sle_pl_io_gnode`、`pl_io_configure_profile`、`pl_io_configure_tx`、`timeout` |
| 配置与检查 | `configure.sh`、`finite-check.sh`、`SHA256SUMS` |
| 构建记录 | `build_id`、`admission.json`、`module-build.json`、`kernel-build.json`。本例的 12 ns 构建还必须有 `fclk0-boot.json`。 |

**上板前检查 FCLK0。** 本例要求在加载位流前按同包 `fclk0-boot.json` 的 `preload` 配置并读回确认 83.333 MHz。该步骤假定原始基线为 100 MHz（分频 5 和 2）。若基线不匹配或读回失败，停止加载。回退时先按 `restore` 恢复并核实原分频，再加载原镜像。构建和离线打包不会自动修改板上时钟。

### 在自己的 E310 上试启动

先确认可以恢复原厂启动介质和引导配置。以下步骤需要按自己的启动加载器和板端环境执行，打包脚本不会连接设备。

1. 将 `sle-io.itb` 放到独立启动介质或备用启动项，保留原厂默认入口。用一次性启动选项试启动，核对串口日志及 `uname -r`。若启动失败，切回原厂镜像。
2. 将整个候选包复制到板端独立目录并保留可执行权限，在该目录运行 `sha256sum -c SHA256SUMS`。核实版本和设备树，确认没有其他进程占用设备，再执行已审查的配置流程，并在读回成功后加载同包的 `sle_pl_io_rx.ko`。
3. 按[驱动说明](../platforms/e310/linux/pl_io-driver/README.md)检查 `/dev/sle-io` 和 `/dev/sle-pl_io-rx-record`。在节点程序未运行、模块引用计数为 0 时，才可用 `./finite-check.sh` 核对构建标识和四种有限恢复场景。遇到异常先停止并按恢复方案处理，避免强制卸载。双向通信、射频和持续运行仍需独立验证。

[platforms/e310/config/](../platforms/e310/config/) 中的模板供管理主机按需配置。`e310-known-hosts.example` 需换成本板地址和独立核验过的 SSH 主机公钥，`99-e310-otg-no-automount.rules` 按本板 USB 序列号配置以避免桌面自动挂载，`e310-zynq-jtag.cfg` 用于 OpenOCD 调试。无需将这些模板写入 FIT。

## 可选　离线验证 RTL、驱动与打包逻辑

完成开头的变量设置后即可单独运行以下检查，无需 Vivado 或板卡。完整 RTL 仿真需要 [Icarus Verilog 13 或更高版本](prerequisites.md)及配套的 `vvp`。SEC 还需要 Python 的 cryptography 和正确的 `SLE_AES8_SOURCE`。驱动完整检查需要宿主 C 编译器与 Rust 软件栈依赖。

```bash
python3 -B verification/fpga/pl_io/control/run.py
python3 -B verification/fpga/pl_io/vcxo/run.py --out "local/build/$RUN-vcxo" \
  --s00-axi "$BASELINE/library/axi_vcxo_ctrl/src/axi_vcxo_ctrl_v1_0_S00_AXI.v"
python3 -B verification/fpga/phy/sec_subsystem/run.py --aes8-source "$SLE_AES8_SOURCE" \
  --out "local/build/$RUN-sec"
python3 -B verification/platform/e310/pl_io/board-driver/run_checks.py --out "local/build/$RUN-driver-check"
python3 -B verification/platform/e310/pl_io/board-candidate/run_checks.py
```

需要快速检查射频请求和 ABI 时，给驱动检查追加 `--radio-plan`。最后一条命令仅用模拟输入测试打包器的格式检查和拒绝逻辑，实际包请用阶段 4 的 `--package` 命令。要扩展仿真覆盖范围，参阅 [PL I/O 控制和传输仿真](../verification/fpga/pl_io/control/README.md)与 [PHY 离线验证](../verification/fpga/phy/README.md)。
