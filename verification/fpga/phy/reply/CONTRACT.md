<!-- SPDX-License-Identifier: AGPL-3.0-only -->

# 条件回复与事件所有权

现行硬件路径使用 [Transport](../../../../gateware/rtl/control/transport/sle_io_transport.v)
和[单执行器](../../../../gateware/rtl/phy/tx_dac/sle_phy_reply_exec.v)。驱动配置
窗口、上下文和发射对象，PL 根据实际 RX 和样本时钟提交 DAC 输出。


## 定时与最终授予

- 从第一个落入窗口且 CRC12 通过的未屏蔽头选择同步组。各 lane
  以 epoch、组、同步范围与 info 匹配，正文和发布许可跟随实际候选。
- 保持 scope 到真实组结算。只允许当前 EVENT、连接和窗口内有资格的
  候选影响 ACK、重传和业务交付。CRC12 有效、CRC24 失败的头只用于
  对应版本允许的有限头部反馈。
- FT1 参考实际帧尾、协商 IFS 和样本时标。FT2 将对端空口长度加 IFS
  取整到调度时隙，再用 DAC 标定换算到本机释放点。空帧头与结束可能
  同拍，使用本事件的新起点。样本时刻比较按约定宽度处理回绕。
- 发射前最终沿检查 live identity、时间、健康、取消和剩余预算。
  预填不足或错过截止时静默退出。FIRE 及最后一次数字写入只说明本地
  提交，结果使用真实首 DAC take 的时间与身份。
- SELF 屏蔽使用物理发送观测和绝对样本域。跨正常 epoch 时保持自收
  历史，未知尾界按相应能力拒绝。同步器传控制，束线在确认前保持稳定。
  STOP 关闭新授予，等待所有参与者排空。

[RX 交付契约](../frame_rx/CONTRACT.md) 说明接收和发布边界。

## 驱动与执行器边界

事件所有权由 `SLE_IO_SCHEDULE` 管理。驱动提交目标槽后等待执行域确认，旧槽回执与 FRAME 必须按原身份释放。一次只执行一个射频事件。异步 KEYGEN 和 ECDH 可跨越另一槽的 EVENT，私钥与派生结果始终留在 PL。

检查失败时区分 EVENT 和 RX 两类终态。`FAILED/DUPLICATE` 无有效链路状态时，只有[规定的空回执](../../../../platforms/e310/runtime/pl_receipts.rs)可以回收，不能据此交付数据、更新计数或认定对端收到 ACK。

## 离线检查

```sh
python -B verification/fpga/phy/reply/test_timed_reply_contract.py
python -B verification/fpga/phy/reply/run.py
```

第一项验证 Python 语义模型，第二项验证 RTL 执行器在已知与未知尾界下的行为。
物理 CDC、RF 时刻和实机擦除均需单独验证。
