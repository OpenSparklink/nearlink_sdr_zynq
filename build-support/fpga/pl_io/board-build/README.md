# E310 位流构建

在仓库根目录运行，目标器件为 `xc7z020clg400-2`，板型默认为 `e310`。
使用 Python 3.11 及以上版本，`--summary` 另需 Matplotlib。
[本地执行器](../../vivado_local.py)默认在 Distrobox 容器 `vivado` 内调用
`/opt/Xilinx/2025.2/Vivado/bin/vivado`。可通过 `SLE_VIVADO_CONTAINER` 和
`SLE_VIVADO_BIN` 指定容器和工具目录，容器需能访问同一路径下的构建树。

## 准备 FT2 构建

将 `BASELINE` 指向包含 `projects/ant` 和 `library` 的完整固定 HDL 源树，
`AES8` 指向[指定版本](../../sec/aes8-source.json)解包后包含 `LICENSE` 的源码根目录。
每次使用新的 `local/build/pl_io-board-build-*` 目录。

```sh
BASELINE=/path/to/hdl-ant-derived
AES8=/path/to/8bit_datapath_AES
BUILD=build-support/fpga/pl_io/board-build
OUT=local/build/pl_io-board-build-ft2

python3 -B "$BUILD/integrate.py" --out "$OUT" --baseline "$BASELINE" \
  --control gateware/rtl/control/rx_control/sle_pl_io_rx_control.v \
  --cdc gateware/rtl/control/constraints.tcl \
  --secure-aes8-source "$AES8" --ft2-link --cpu-period-ns 12 \
  --vcxo-clock --vcxo-manifest gateware/clocking/vcxo/manifest.json
python3 -B "$BUILD/run.py" --out "$OUT" --prepared --dry-run
```

集成脚本自动调用 [prepare.py](../ant/prepare.py) 和 [audit.py](../ant/audit.py)，
按[源文件清单](../reset/baseline-sha256.json)校验输入，仅在副本内修改设计。
[路径解析器](../../rtl_paths.py) 在控制和 PHY 源码树内按文件名递归查找，遇到缺失或重名文件即报错。
集成后的 `library/sle_pl_io_rx_control/` 和 `library/sle_io_transport/` 仍平铺存放 IP 源文件。
[板级哈希](../../../../platforms/e310/fpga/ant/e310-baseline-sha256.json)约束顶层和引脚文件。
本例指定 **FCLK0 83.333 MHz（12 ns）**。省略 `--cpu-period-ns 12` 时脚本默认使用 100 MHz（10 ns）。
在 `clocks.rpt` 中核对 `clk_fpga_0` 为 12.000 ns。加载位流前须按同包 `fclk0-boot.json` 设置并核对 PS 分频，回退步骤见[整板构建教程](../../../../docs/build-e310-fpga-kernel.md)。
`--vcxo-clock` 添加 40 MHz 输入时钟约束，
`--vcxo-manifest` 校验并安装 [VCXO 源码和 CDC 约束](../../../../gateware/clocking/vcxo/manifest.json)。

生产设计移除原厂 IQ DMA、打包和外部 TDD 路径，控制窗口为 `0x43c10000`，
传输窗口为 `0x43c40000`，对象 DMA 使用 HP1。若要启用双配置引脚切换，
集成时加 `--timed-fastlock`。仅在板上测得自遮蔽尾长后指定
`--self-mask-tail-pairs N`（0 到 4000 对采样）。默认值 `0xffffffff` 表示未知，
终端可能在首次广播前返回 `EOPNOTSUPP`。

只检查原厂 BD 和 IP 生成时，请另选输出目录，运行
`integrate.py --baseline "$BASELINE" --out "$OUT" --baseline-bd`，
再运行 `run.py --out "$OUT" --prepared`。此模式不综合，也不创建位流。

## 运行 Vivado 并核对结果

先确认上面的 `--dry-run` 已通过，再对同一份 FT2 构建树执行一次正式构建。

```sh
python3 -B "$BUILD/run.py" --out "$OUT" --prepared --summary
python3 -B "$BUILD/audit_release.py" --inventory local/build/e310-inventory.json
```

- 位流路径为 `$OUT/results/projects/ant/ant.runs/impl_1/system_top.bit`。
- `candidate-integration.json` 记录集成参数和 BUILD_ID。`summary.json` 记录工具返回码和输入完整性，`results-manifest.json` 记录结果文件的 SHA-256。
- `--summary` 将布线报告汇总到 `$OUT/report-summary/`。`--inventory` 汇总 `local/build/pl_io-board-build-*/` 下有 `summary.json` 的 E310 构建记录，包括返回非零退出码的失败运行，排除 `vivado_rc` 为 `null` 的超时记录及缺少该字段的记录。
- 在 `$OUT/results/reports/` 复核布线状态、时序、CDC、总线偏斜、DRC 和 VCXO 的 44 个复位端点。构建不会写入板卡，`deployment_allowed` 始终为 `false`。设备树、驱动和板上运行需另行验证。
