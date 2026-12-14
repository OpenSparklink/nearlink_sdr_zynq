<!-- SPDX-License-Identifier: AGPL-3.0-only -->
# PipeWire 实时 PCM 演示

在本目录执行。需要 C11 编译器、pkg-config、PipeWire 1.4+ 与 SPA 开发头文件。采集端另需 Python 3、`pw-cat`、`pw-link` 和 `stdbuf`。

```sh
cc -std=gnu11 -O2 test_pcm_buffer.c $(pkg-config --cflags libspa-0.2) -o /tmp/test_pcm_buffer
/tmp/test_pcm_buffer
cc -std=gnu11 -O2 sle_pcm_play.c $(pkg-config --cflags --libs libpipewire-0.3) -o /tmp/sle_pcm_play
pw-link -o
pw-link -i
```

播放器从标准输入实时读取 44.1 kHz 双声道交错 S16_LE，每 120 帧为一包（480 字节，无文件头）。首参数设置初始缓冲时间，范围 40–180 ms。标准输出报告缓冲与欠载情况。

```sh
python3 sle_pcm_source.py "$MONITOR" | /tmp/sle_pcm_play 64 "$TARGET"
```

将 `MONITOR` 设为虚拟输出的 `:monitor_FL`、`:monitor_FR` 前缀，`TARGET` 设为另一播放设备的节点名，避免反馈。采集端每次输出三包，可替换为来自传输层的实时裸 PCM。此管道仅在本机传送音频。
