<!-- SPDX-License-Identifier: AGPL-3.0-only -->

# FT2 接收回放

## 普通连接 A2

从工程根目录执行以下命令。先用独立合成波形验证接收器，再回放 TX RTL
实际产生的空包、13 B 和 255 B 波形，检查两种 NESN。最后连续回放长短包，
验证未读快照的载荷和时间戳保持稳定，以及释放后另一银行的发布。

```sh
python verification/fpga/phy/ft2_rx/check_ft2_a2_rx.py
tx=local/build/ft2-tx-replay
python verification/fpga/phy/ft2_tx/check_ft2_tx.py --work "$tx"
python verification/fpga/phy/ft2_rx/check_ft2_a2_rx.py --tx-replay "$tx"
python verification/fpga/phy/ft2_rx/check_ft2_rx.py --tx-replay "$tx"
```

`sle_phy_ft2_rx_shared` 使用相干与差分前端、1024 项 LLR FIFO、Polar SC
和双缓冲字节 RAM。连接态固定 16 MS/s，普通 A2 按通过 CRC12 的头选择 MCS6（Polar 3/4）或 MCS8（从同一白化还原 FIFO 取 QPSK 硬判决）。控制头仍经 Polar 译码。符号率支持 1/2/4 Msym/s，控制头导频为 16:1，载荷支持 4:1、16:1，或独立协商第一发送方向无数据导频。无数据导频时省略最后一个控制导频。接收器支持
0..255 个线上字节。配置端先由 `sle_phy_ft2_sync` 从 LID 生成同步字，再使能接收。
从使能到结束保持同步字，从获得同步处装入事件初始时隙低六位和对端 CRC24 种子。
切换模式应先取消或结束当前候选。样本编号必须连续，流中断由输入端发出 `cancel`。

| 接口 | 下游含义 |
| --- | --- |
| `candidate_start`、`candidate_abort` | 单周期脉冲。新同步抢占未完成连接帧时两个脉冲可同拍，废弃旧候选的临时数据。`candidate_busy` 标出活动译码时段。 |
| `header_valid`、`header_info`、`header_lqi` | CRC12 和本模式的头字段通过时输出 20 位普通 A2 信息和 8 位 LQI，可开始准备回复和流式认证。 |
| `wire_valid`、`wire_index`、`wire_data` | 按索引输出原始线上字节，包括可选 MIC。`crc24_remainder` 是已译出比特的当前 CRC24A 余数。 |
| `air_end_valid`、`a2_sync_sample`、`a2_last_sample` | 同步首符号与帧末调制符号的判决中心来自输入 ADC 标签。非空包的末标签在实际接到末符号后输出。空包在 CRC12 通过后输出最后一个控制符号的实收标签。 |
| `frame_done`、`crc24_present`、`crc24_ok` | 空包完成时后二者为零。非空包在所有码块译完后给出 CRC24 结果；受保护的非空帧还要经 CCM 校验和连接状态检查才能提交。 |
| `frame_valid`、`frame_a2`、`frame_header`、`rd_addr/rd_data`、`frame_pop` | 空包或 CRC24 正确的非空包发布一次快照。`frame_a2=1` 的头按 `{8'd0, info[19:0], lqi[7:0]}` 排列。读地址一周期后返回，以 `frame_pop` 释放。未读快照优先，后来的成功帧仍输出连接判据。被动接收的三个计数输出恒为零。 |

独立 13 B 短包按固定附录 E 可靠序列、生成矩阵和 CRC 多项式除法得出空口符号，
固定密文含 MIC 为 `4525c246e09e429d5e978ee275`。测试还覆盖 CRC12 错、CRC24 错、
截断并取消、重算 CRC 后改变 MIC、64 位采样计数跨低 32 位回卷。改变 MIC 后 PHY
仍能交付线上字节，安全判定属于下游 CCM。

合成 RRC 波形的首符号中心在样本 80，同步首符号中心在 240（2 Msym/s），空、13 B 和 255 B
帧的末符号中心在 752、1568 和 12720。测试台用 `terminal_cycles_after_last`
报告实收末符号中心到 PHY 判据的时钟数。
回复时限还取决于 ADC/DAC 时基、约定的空口尾界、认证和发射启动。该回放不含普通
2M A2 的实机测量。

## LLR 与 Polar 检查

`tb_ft2_a2_rx` 在去白化前逐位比较合成空口参考和 LLR 符号，检查 64 位控制域、
可变长数据域、首末标志和候选边界。空 A2 只校验控制域，译码器确认空标志之前
前端可能继续采样。截断测试由取消终止，正常完成的帧必须收齐全部编码位。

`python -B verification/fpga/phy/ft2_rx/check_polar_sc.py` 检查 64 至 1024 位
零冻结位译码、弱符号错误和饱和边界。参考算法从公开 RTL 提取附录 E 的
1024 项可靠序列并核对独立摘要，再推导各码长信息位位置。收发测试均使用
[独立的 Python 分段与编解码算法](polar_oracle.py)。

## 可选布线检查

在 Vivado 中打开 E310 双路径设计的布线结果后执行
`source verification/fpga/phy/ft2_rx/check_ft2_dual_mapping.tcl`。
脚本检查布线完成状态、两份历史存储的 RAMB 原语和四组 DSP48E1 乘法器。
离线仿真无需布线产物。
