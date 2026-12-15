<!-- SPDX-License-Identifier: AGPL-3.0-only -->

# IQ 定点判频前端

实现：[sle_phy_fm_discriminator.v](../../../../gateware/rtl/phy/ft1/sle_phy_fm_discriminator.v)。
适用范围是当前中心频点、4 MSps、软件 FIR 旁路的 IQ 输入；不含
NCO、可编程 FIR、时钟域跨越或射频引脚；固定三抽头 IQ 平滑见下文。
复共轭乘积判频与三抽头平滑均是本项目的接收工程算法，
不是标准要求的接收算法，也不是对任意浮点输入或有符号浮点零的逐位等价声明。
数学来源是 `software/controller/phy/demod.rs` 的 FM discriminator 段；
测试按固定 4 MS/s、FIR 旁路输入。现行 RF 配置由 [E310 runtime](../../../../platforms/e310/runtime/) 管理。

## 接口与时序

所有端口同 `clk` 域；输入在 `s_valid && s_ready` 的上升沿接受，输出在
`m_valid && m_ready` 的上升沿消费。上游必须在等待 ready 时保持有效输入。

| 端口 | 方向 / 位宽 | 含义 |
|---|---|---|
| `clk`, `rst`, `cancel` | 输入，各 1 bit | 上升沿同步复位/取消；二者也组合屏蔽两端握手 |
| `s_valid`, `s_ready` | 输入 / 输出，各 1 bit | IQ 接受握手 |
| `s_i`, `s_q` | 输入，各 signed 16 bit | 未截断的整数 IQ |
| `s_sample` | 输入，64 bit | 当前 IQ 的原始样本编号 |
| `m_valid`, `m_ready` | 输出 / 输入，各 1 bit | 判频 bit 消费握手 |
| `m_bit`, `m_sample` | 输出，1 / 64 bit | 判决及对应原始时间标签；直通模式 n，平滑模式 n−1 |
| `m_discontinuity` | 输出，1 bit | 与输出同行的段首标志 |
| `primed` | 输出，1 bit | 已接受一个历史 IQ，不表示输出有效 |
| `discontinuities` | 输出，32 bit | 自最近复位/取消以来已接受的断号/回绕，饱和于 UINT32_MAX |

三级寄存流水：接受沿 N 锁存四个 32 位有符号乘积；N+1 锁存符号扩展后的
33 位和差；N+2 沿后输出有效，最早 N+3 沿消费。此处 N 是接受当前样本的沿，
不是 priming 沿。无阻塞时每拍接受一个 IQ；直通模式段内第 2 个样本起、平滑模式
段内第 4 个样本起每拍产生一个 bit，均保持上述三级延迟。

输出有效而下游未 ready 时，全流水和历史样本统一保持，输入 ready 为零。
这不是弹性 FIFO，不会在输出阻塞时继续填充内部空洞；上游必须能停顿，或在
发生丢样后提供真实编号。不能将该握手直接当成不可停 ADC 的缓冲保障。

## 数学、段边界与取消

```text
im = q * prev_i - i * prev_q
re = i * prev_i + q * prev_q
bit = (im > 0) || (im == 0 && re < 0)
```

四个乘积均完整保留 32 位，先符号扩展至 33 位再加减，无截断、舍入或饱和。
整数零没有正负之分：`im=0,re<0` 判 1；`im=0,re>=0` 判 0；全零 IQ 仍是
被接受的样本，不额外作能量门控。

独立 RTL 参数 `IQ_SMOOTH` 默认 0，直接对原始 IQ 使用上述公式。设为 1 时，对每个连续
原始样本段先计算（I/Q 两分量各自独立）：

```text
y[n] = floor((x[n-2] + 2*x[n-1] + x[n]) / 4)
判频 = y[n] * conj(y[n-1])
m_sample = n - 1
```

三抽头和用完整 signed 18 bit（范围 −131072…131068），算术右移 2 位得到
signed 16 bit；负数向负无穷舍入，不向零截断。后续乘积/和差仍保持 32/33 bit。
新段前三个 raw accepted 不产生输出；第 4 个样本 n 才能形成两个完整卷积窗口，
产生首输出并标记 `m_discontinuity=1`。`primed` 从第 1 个 raw accepted 即为 1，
不代表滤波历史完整。输入 n 和期望输出 n−1 分开核对，不能平移输入编号来造参考。

两模式都只按原始输入编号判连续性。只有 `prev_sample != UINT64_MAX` 且
`s_sample == prev_sample+1` 才产生乘积。跳号、重复、倒退，以及 MAX 之后的任何
样本均重新 priming，不产生跨段乘积；该样本成为新段的第 1 个 raw accepted。
平滑模式重新需要 4 个连续样本，禁止使用旧段历史形成有效输出。
无效或未被接受的输入不影响历史或计数。直通模式下 MAX 本身可与 MAX−1 形成最后一个 bit；
平滑模式在历史齐全时可接受 raw MAX，最后输出标签为 MAX−1。

gap 不撤销已经在流水内的旧段输出，它们按序排出；新段首个有效 bit 携带真实
`m_sample` 和 `m_discontinuity=1`。后级应在该 bit 被接受时先清候选，再处理该 bit。
不能仅比较 tag：例如已输出 tag=10，重复输入 tag=10 被重新 priming，随后输出
tag=11，单看输出编号会漏掉断点。连续多次 gap 合并为下一个有效 bit 的一个段首标志，
计数仍逐次累加。复位/取消后的首个有效 bit 同样带段首标志。
平滑模式的另一反例：raw 100…103 的最后输出 tag=102，接着 raw 倒退到 101，
新段 101…104 的首输出 tag=103；输出标签仍相邻，但必须有段首标志且 raw gap 计数 +1。

`rst/cancel` 优先于输入和输出握手，屏蔽旧 valid，并在时钟沿清空全部在途
有效位、数据、历史、primed 和计数器；必须跨过至少一个上升沿。取消不会增加
discontinuities。计数在输入接受时更新，可能早于对应输出，不能替代同行段首标志。

## 有限检查

从仓库根执行：

```sh
python -B verification/fpga/phy/rx_frontend/check_discriminator.py
python -B verification/fpga/phy/rx_frontend/check_discriminator.py --no-smooth
```

默认检查生产配置 `IQ_SMOOTH=1`。加 `--no-smooth` 可核对直通模式。
需要 Python 标准库、Icarus Verilog 和 vvp。默认使用临时目录。
用 `--out` 指定新目录可保留输入哈希、向量、命令、日志和结果 JSON。

Python 任意精度整数 oracle 从完整连续 raw 段切片卷积，再做相邻共轭乘积，
不模拟 RTL 寄存器或流水。向量含独立输入/输出 tag，检查涵盖 5^4 个 I/Q 有符号
边界组合、另 5^4 个四样本时间窗口端点组合、正负四种余数舍入、512 个固定种子
内部值、全零/反向共线、33 位正和、满速流水延迟、无效输入、背压、前跳/重复/倒退、
MAX 回绕/重复/冷启动及取消/复位。scoreboard 比较实际输出序列和 33 位内部和差，
核对全部输出的三个 advance 延迟、诊断计数、全部历史与流水的阻塞保持；专门等待
有效输出进入背压状态后再触发两种冲刷，并要求命中输出 tag 相邻的段边界反例。
