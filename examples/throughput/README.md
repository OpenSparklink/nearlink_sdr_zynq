<!-- SPDX-License-Identifier: AGPL-3.0-only -->
# FT2 应用净吞吐

本目录下使用 Python 3.9+，仅需标准库。先检查分组和校验逻辑。

```sh
python3 sle_ft2_goodput.py --loopback --groups 400 --window 18 --payload 1472
```

回环速率只体现本机处理速度。接入已就绪的链路时，在发送端报告 `FT2_TX_READY` 后执行下例，两个环境变量分别指向已接通的接收和发送管道。

```sh
python3 sle_ft2_goodput.py --stdio --groups 12000 --window 18 --payload 1440 \
  < "$PEER_RX_FIFO" > "$TX_FIFO" 2> result.json
```

标准输出接发送端的二进制标准输入，每条记录为 16 位小端长度和通知内容。标准输入每行一条对端收到的十六进制通知，可带 `TERM RX ` 前缀。建链、停止和最终排空由外部调用方负责。

每组三条通知，净载荷不计长度字段和每条 4 字节序号。JSON 中 `delivery_ms` 从整组写入前计至主机逐行收到通知，包含排队时间。`net_bps` 截止于最后一条到达，`verified_bps` 截止于内容核验完成。
