# VCXO 数字回归

需要 Python 3、Icarus Verilog 和原始 ANT HDL 发行版的
`library/axi_vcxo_ctrl/src/axi_vcxo_ctrl_v1_0_S00_AXI.v`。
将该文件的路径传给 `--s00-axi` 或设置环境变量 `SLE_VCXO_S00_AXI`。

```sh
python3 verification/fpga/pl_io/vcxo/run.py --out build/vcxo --s00-axi "$SLE_VCXO_S00_AXI"
```

运行器按 `gateware/clocking/vcxo/manifest.json` 校验外部 AXI 源和工程 RTL 的 SHA-256。
输出目录必须是新目录。各案日志与 `summary.json` 保存仿真结果。

- CDC 覆盖三组时钟比、双向快照、停钟复位和最终收敛。
- SPI 检查 24 位帧、装载值、片选时序和稳定值补发。
- 参考时钟测试显式初始化分频器，核对同步后的边沿延迟。
- 顶层测试使用 PLL 时钟模型，验证 AXI 连写、读回、模式切换和停钟恢复。
- 三个故障变体分别改动 SPI 装载值、复位握手和快照传递，仿真必须拒绝它们。

这些测试仅覆盖数字行为，物理时序、CDC 可靠性和板级射频需要另行验证。
