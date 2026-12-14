<!-- SPDX-License-Identifier: AGPL-3.0-only -->

# IQ 窗口同源 RTL 回放参考

工具将原始 IQ 和真实样本首编号送入现有
`sle_phy_rx_frame_chain`，保留四 lane、满槽与去重实现。它只生成诊断证据，
不判 RF 根因，不修改候选门禁，也不证明回放初态等于硬件初态。

## 输入与命令

`--iq` 必须恰为 294912 字节，即 73728 对 little-endian signed I16/Q16，
每对先 I 后 Q。`--first` 是首对 IQ 的原始 64 位样本编号；不自动换成 0。
编号连续递增，允许最后一对恰为 UINT64_MAX，拒绝溢出。

```sh
python -B verification/fpga/phy/iq_replay/run.py \
  --iq /absolute/path/capture.iq --first 1000003 \
  --lid 0x66a275 --seed 0x4c --crc-init 0xa5c3e1 \
  --out local/build/phy-iq-replay-unique
```

上例的 IQ 路径与 first 必须替换为同次捕获实际值，目录名每次唯一。
参数使用空格或 `=`，例如 `--seed=0x4c`。默认连接模式、CRC24；
`--broadcast` 仅用于 A1 输入，要求 LID=0xffffff、CRC init=0x555555。
输出目录按调用者提供的路径创建。
拒绝复用输出目录。工具不安装依赖，要求本机已有 Python 3、iverilog、vvp。`--selftest` 另需宿主机上的 C 和 Rust 编译器及 GNU Make。

## 时序与帧所有权

TB 重置并加载 parser 配置，从窗口首样本启动，每两个源时钟送一个样本，
在真实 `s_sample=first+n` 上保留相位 `sample[1:0]`。默认 `IQ_SMOOTH=1`，用 signed18 计算 `[1,2,1]/4` 并向负无穷取整，
再进行原lag1差分。第4个连续原始样本产生首判决，标签从 `first+2` 开始、
至 `last-1`，补偿固定一采样群延迟；冷启动/原始gap均重新建立完整历史。
`--no-smooth` 直接对原始 IQ 判频，首判决标签为 `first+1`。
输入端若意外 backpressure 立即失败，不停住编号或丢样掩盖它。

`frame_ready` 恒为 0，没有主动 pop。首个仲裁帧保持至结束；每 lane 的其他
成功、满槽 exact-sync、overflow 和原链去重逻辑仍运行。未消费首帧时原链
`have_last` 尚未建立，duplicates=0 是该初态下的预期。`frames.jsonl` 记录的是
held 描述符，不是已经交付或消费的帧；所有 lane 的成功看 `body_ok`。
不读出 payload；链内原有 rd_addr=0 的自动读不触发消费。

EOF 后只空跑 32 时钟排空流水线，不追加 IQ，不伪造 gap。
RTL 的 `truncated` 必须来自真实编号不连续；正常连续窗口的 EOF 仅可能留下
未完成候选，单列为 `window_end_pending`，不能改写成硬件 truncated。

## 关联边界

实际 capture 设计有 4096 样本保护区；本工具没有该区之前的 parser、
discriminator、fullslot、仲裁或去重历史，重放从空状态开始。
所有原始事件都输出，不因关联 guard 被丢弃。
只有 `sync >= first+1024` 的候选标记 `guard_pass=true`，这是保守的必要筛选，
不是已证明 parser 状态收敛。窗前已占槽等状态不会因 guard 自动消失。

回放 segment 从本地初始化重新计数：首个差分的 discontinuity 使正常候选
segment=1。不得把它与原硬件 segment 数字直接判等。
报告明确写 `hardware_segment_mapping=unproved`，关联须比较同次 capture 的
真实 sample、头 rawinfo、lane/位序和事件类型，并独立证明历史及 segment 映射。

## 输出字段

| 文件 | 内容 | 解释 |
|---|---|---|
| `inputs.json`, `sources/` | 原 IQ/工具/四个 RTL 的 SHA-256；同一运行共用一份实际编译的 RTL/TB 快照 | 输入在退出前复核不变；可对照硬件构建源 hash |
| `metadata.json`, `commands.json` | first/last/config/guard/初态/测试注入；argv/退出码/超时 | 编译仿真均使用唯一 build 目录 |
| `events.jsonl` | 每 lane 的 sync、header_ok/fail、body_ok/fail、truncated、fullslot_sync | 在接受沿、NBA 更新前记录原始总线 |
| `taps.csv` | lane/segment/sync/sample/kind/bit_index/plain/raw_bit/progress/rawinfo | payload 与 CRC 的逐位输出，两个 kind 分别从 bit_index=0 开始 |
| `decisions.csv` | sample/raw_bit/discontinuity | actual RTL 的逐样本硬判决 |
| `frames.jsonl` | 成功 held 帧元数据、consumed=false | 不含 payload，不等于所有 lane 的成功数 |
| `lanes_final.jsonl` | 四 lane 窗末状态 | state 1/2/3/4 且 !full 是未完成候选 |
| `analysis.json` | 候选汇总、guard、幅度/IQ 端点计数、im 分布、窗末状态 | 统计与诊断，不输出根因判决 |
| `result.json` | 工具 PASS/FAIL、terminal 计数、产物哈希 | PASS 只表示回放工具及一致性检查完成，允许 NO_FRAME/CRC 失败 |

事件的 `sync/terminal/last/progress/rawinfo` 来自原链端口；sync 发现沿尚未锁存
新 sync/segment，因此该事件用本沿 `bit_sample-124` 与 decoder 当前 segment。
`fullslot_sync` 也用本次检测到的 sync，rawinfo=0；它不是已经解析的头或坏帧。
`last` 保持原端口语义：body_fail 包括本沿，其他事件可为上一接受样本。
`truncated` 的 terminal 可属于别的 lane，不能强加 terminal%4==lane。
`progress` 原样保存，state=bits[7:0]、byte_index=bits[23:8]、bit_count=bits[31:24]。

分析器按整数 `im=q[n]*i[n-1]-i[n]*q[n-1]`、
`re=i[n]*i[n-1]+q[n]*q[n-1]` 检查决策和绝对编号；
零判决规则为 `im>0 || (im==0 && re<0)`，不重新解调替换 RTL 结果。
clipping 统计只计 I16 数值端点，不据此推断 ADC 模拟饱和。

## 有限自测

`--selftest` 通过 Make 构建宿主 Rust PHY 库，用 `cc` 编译并链接 `fixture.c`，再用合成正交 FSK 输入自测。默认使用临时目录，传入 `--out` 可保留全部结果。
同一轮只编译一次 `tb_replay`，通过 `+IQ`、`+FIRST` 和其他运行参数切换输入。
自测还在正负 150 kHz 频偏下分别对四分之一和半采样偏移做载荷逐位核对。

```sh
python -B verification/fpga/phy/iq_replay/run.py --selftest
python -B verification/fpga/phy/iq_replay/test_model.py
```

自测先用独立编码的 37 B 帧验证 1M、2M、4M 连接和 16 MS/s 接入。每档要求四相都通过 CRC12、CRC24，且每相载荷逐位匹配。

另有四个窗口检查：非零 first=1000003、移位 11 样本的 first=1000014、
测试专用 gap、EOF 处未完成候选。完整窗口包含两次编码帧，验证不 pop 后
四槽占用和 overflow；每 lane 的 payload tap 与原 C payload 位序核对。
gap 仅通过 selftest 的内部入口开启，metadata 明确标记 `synthetic_test=true`，
CLI 没有修改 sample 连续性的选项。该测试跳过两个编号以触发真实 RTL truncated。
这些检查只覆盖数字回放和有限信道扰动，无法确认硬件段号映射、射频性能或板级时序。
