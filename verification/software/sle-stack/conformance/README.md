# SLE 协议字段与接入检查

[用例清单](known-failures.json)登记 24 项手工构造的字段测试。输入和期望字节独立于生产编解码器。

| 测试 | 项数 | 校验内容 |
| --- | ---: | --- |
| [链路层资源字](test_link_standard.c) | 4 | 偏移量占第 8 至 19 位，第 31 位选择 125 µs 或 1250 µs 单位，两种单位分别检查编解码。 |
| [接入资源列表](test_link_standard.c) | 10 | 共用六字节前缀，选择项可各带六字节标识。请求窗口数与选择项数分别取值。覆盖标识截断和构建空间不足。 |
| [SSAP 接收](test_ssap_standard.c) | 10 | EXCHANGE 按存在位读取 MTU 和版本。WRITE 区分成功回显与错误列表。READ 多项响应只按成功项长度消费值，失败项保留错误码。 |

资源布局参照 GB/T 46803.2—2025 第 6.1.4.2、6.1.4.3 节。SSAP 字段参照 T/XS 20001—2025 表 52、72、76、77。MTU 520 仅是测试输入。截断错误码和输出缓冲行为由 C 接口定义。

在工程根目录运行以下命令。ARM 检查需要交叉工具链和 QEMU。

```sh
make -f build-support/software/sle-stack/Makefile check-conformance
make -f build-support/software/sle-stack/Makefile check-conformance-arm
```

[检查程序](../tools/conformance_gate.py)会核对用例集合、输出和退出码。漏测、额外用例、崩溃、新失败、预期失败的诊断变化或意外通过都会导致检查失败。

[接入测试](test_access_received.c)另测 G 侧接入计划、发送截止点和预算。T 侧接收窗口由响应时间、发送提前量和帧长决定，首个连接事件还受发送顺序与射频配置影响。相关实现见 [T 侧收发](../../../../software/compatibility/pl_terminal_radio.rs) 和 [广播与接入](../../../../software/compatibility/pl_terminal_advertise.rs)。离线结果不代表实机时序或空口互通。

## 独立配对向量

```sh
python3 -B verification/software/sle-stack/staging/gen_pair_vectors.py --check
make -f build-support/software/sle-stack/Makefile build/software/sle-stack/host/test_sle_pair
build/software/sle-stack/host/test_sle_pair
python3 -B verification/software/sle-stack/staging/gen_pair_vectors.py --check-rust build
```

Python 需要 cryptography，用固定的合成输入生成共享值、链路密钥、两种会话密钥和 IV。C 测试用公开加密接口独立计算并验证移交。最后一条命令需要干净的主机构建目录，使用同一份 Rust 库从 ECDH 完成后的状态检查生产配对流程及两种派生方式。该检查不验证对端身份认证。
