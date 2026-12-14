# WS63 定时测试源

统一签名应用的定时模块提供 FT1 GFSK 1M、2M、4M，FT2 QPSK 2M 和静默五档。上电后等待 UART0（115200、8N1、CRLF）命令。控制器按设定周期发包，板端任务负责启动和定时停发。主机只需在接收端就绪后发送一条 RUN，拔掉串口不影响本次操作的本地 END。

## 终端操作

| 命令 | 用途 |
| --- | --- |
| `AT+TMRHELP` | 列出四条控制命令及参数范围 |
| `AT+TMRSTATUS` | 查询 idle、busy 或 fault，以及本次或上次测试的运行编号、结果、已确认段数和包数 |
| `AT+TMRRUN=profile,on_ms,gap_ms,interval` | 激活一次测试 |
| `AT+TMRSTOP` | 取消当前测试并请求本地停发，等待同一 id 的 DONE 确认收尾 |

`0` 为静默，`1/2/3` 分别为 FT1 的 1M、2M、4M，`4` 为 FT2/A3 的 2M。每段 `on_ms` 为 100–1000 ms。`gap_ms=0` 选择单段，100–800 ms 选择双段；静默档使用 0。`interval` 为 50–255 个 125 µs 单位，50 即 6.25 ms。双段的间隙从第一段 END 回调计到第二段 START 提交，单次发射测试从首次启动到最后一次 END 提交设置 2.85 s 上限，预留结束回调时间。板端在每段提交 END 后等待最多 120 ms，确认结果后才继续。准备、关闭协议栈的等待单独计时。

| 示例 | 操作 |
| --- | --- |
| `AT+TMRRUN=2,800,0,50` | FT1 2M，800 ms 单段 |
| `AT+TMRRUN=3,300,500,50` | FT1 4M，两段各 300 ms，中间停发 500 ms |
| `AT+TMRRUN=4,400,500,50` | FT2 2M，两段各 400 ms，供接收端测重获 |
| `AT+TMRRUN=0,800,0,50` | 800 ms 静默对照，协议栈保持关闭 |

所有发射档固定厂测信道 39（2441 MHz）、功率档 0（SDK 标称 −14 dBm）、255 B PRBS9。FT1 三档的 SDK 发送参数 `phy=0/1/4, format=0, rate=0, pilots=0, polar=0`。FT2 使用实测通过的 `phy=1, format=2, rate=2, pilots=3, polar=2`（QPSK、MCS6、16:1 导频、Polar 3/4），沿用 [255 B 发送缓冲对齐](modules/timing/factory_tx_alignment.c)。每次非静默 RUN 自行注册回调、启用 SLE，结束后关闭 SLE。测试期间只使用表中的命令。

## 返回数据

`OK` 表示 AT 命令已受理。接收端应按相同 `id` 关联以下记录。

| 记录 | 字段与解释 |
| --- | --- |
| `+TMR BEGIN` | `id profile on_ms gap_ms interval` 为本次接受的参数 |
| `+TMR RF` | `channel power len prbs phy format rate pilots polar interval` 为交给 SDK 的发射设置 |
| `+TMR END` | `burst` 从 1 起；`status=0` 确认 END，`packets` 取 SDK 回调中的 `num_packets`，`status=-1` 表示缺少 END 确认 |
| `+TMR DONE` | `result=ok` 正常结束；`stopped` 为提前停止。`bursts` 与 `packets` 汇总收到成功 END 的段；发射测试应同时检查预期段数、正包数和 `end_ok=1` |
| `+TMR STATUS` | 正常收尾后为 `state=idle`。缺少 END 确认或协议栈关闭失败时锁定为 `fault`，须复位再运行 |

静默档只输出 BEGIN 和 DONE，段数和包数均为零。`submit_us/start_us/end_req_us/end_cb_us` 为每段的 START 提交、START 回调、END 提交和 END 回调软件时刻，使用 TCXO 微秒值低 32 位，做差按模 2³²。SDK 未提供首包、末包的实际空口时标。包间隔和失锁重获时间由接收端同一采样域的帧时标测量；跨设备绝对软件时刻不可直接相减。

## 构建与 FWPKG

从工程根目录执行 `make ws63-build`，所得 `build/ws63/nearlink/package/ws63-nearlink.fwpkg` 同时包含定时测试、发现和用户角色。串口选择模式和分区说明见[工程入口](README.md)。
