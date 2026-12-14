# VCXO SPI 与 CDC 增量

本目录是固定 ANT VCXO 的派生增量，面向 Zynq7020 `projects/ant`。固定上游原件保持只读；`manifest.json` 登记每个目标路径、修改前后 SHA-256、新文件、约束和测试证据。

`prepared/src/axi_vcxo_ctrl_v1_0.v` 以 19 位配置快照把 `{ref_sel, mode, user_value}` 从 AXI 域传到 200 MHz 域，并以 17 位状态快照传回 `{locked, dyn_dac_value}`。`dyn_dac_value` 保持原有“已选择的自动或手动 DAC 值”语义。两方向使用原样 ADI `up_xfer_cntrl`；`up_xfer_status` 会按位累计事件，不能传数值快照。

自写 `pl_io_vcxo_cdc.v` 在两个域建立三拍本地就绪和两拍远端就绪。共同复位异步撤销就绪，本地时钟必须真正执行 ADI 源端同步复位后才能宣告就绪。停止一侧时钟后断言、解除复位不会让旧请求被对端接收。AXI 域直接使用 AXI reset，采样域通过三级同步器异步置位复位、同步释放复位。远端就绪信号通过无级间组合逻辑的两级同步器。PLL 锁定信号经各域两级同步后控制本域就绪，两域各自寄存目标端复位。

`ltc2630_spi.v` 持续捕获输入，下一拍注册比较及其对应值，原 IDLE 再按注册比较装载同一个对应值。帧和 `last_data` 始终一致。允许帧启动增加两拍；24 位 `{4'h3, 4'h0, value}`、MSB 顺序、16 拍 SCLK 周期、高 7/低 9 拍、393 拍片选低宽保持原行为。发送中输入可合并，最终稳定值会补发。接口是最新寄存器状态，不承诺每次 AXI 写都产生 DAC 事务。

`b205_ref_pll.v` 把原四拍参考输入移位拆成显式两级同步器和两级边沿历史，保持原有边沿检测延迟。前两级标 `ASYNC_REG`、禁 SRL；PLL 参数、默认 DAC 42580、参考选择编码和缺参考策略不改。原 `refclk_div` 没有复位或初始值，此增量保留该事实，功能测试使用明确注明的初始化 fixture。

构建负责人先核 `manifest.json` 的基线哈希，再把五个 `files` 映射复制到独立派生 `library/axi_vcxo_ctrl/src/`。S00 AXI 文件按 `unchanged_required` 核对，不替换。原样依赖 `dependencies/up_xfer_cntrl.v` 来自固定 ADI HDL 提交 `1978df2985ce230f3a50b717accd7066609866ec` 的 `library/common/up_xfer_cntrl.v`，SHA-256 为 `02cb76d84c2b07ce798b38cb6f466349882c1d318e82280f8dc86b3b6260be6e`。其原版权头和 GPL-2.0 / ADI BSD 双许可保留在文件及 `dependencies/licenses/`；`b205_ref_pll` 保留 Ettus LGPL-3.0-or-later 头，并在 `dependencies/licenses/` 随附 `LICENSE_LGPL3` 与 `LICENSE_GPL3` 正文。自写胶水、约束和测试是 AGPL-3.0-only，不把第三方整体重标为自写。

`patches/0001-vcxo-spi-cdc.patch` 保存三个派生文件与固定源的差异；不应用到固定原件。新胶水和依赖通过 manifest 加入。加载 `pl_io_vcxo_cdc_constr.xdc` 时必须在设计链接后进行：选择器核数量，false path 作用于指定跨域同步器第一拍及采样域三级复位同步器的 PRE 引脚，19/17 位稳定束按目标时钟周期施加 datapath max delay 和 bus skew。不要导入 ADI 通用束 false path，否则可能覆盖这项物理界限；SPI 同域路径保持真实 5 ns STA。

[VCXO 回归测试](../../../verification/fpga/pl_io/vcxo/README.md)仅覆盖所测数字行为。部署前请按目标 E310 的原理图核对参考输入引脚，并完成综合、路由、setup/hold、CDC 和板级验证。
