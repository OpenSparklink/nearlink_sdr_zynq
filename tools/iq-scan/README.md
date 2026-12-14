<!-- SPDX-License-Identifier: AGPL-3.0-only -->
# 离线 IQ16 扫描

在本目录执行。采集目录含交错小端 I、Q 有符号 16 位样本 `capture.iq16` 和 `metadata.json`，例如 `{"fs":4000000,"lo_hz":2424000000}`。两项单位均为 Hz。采样率 `fs` 须为 1 MS/s 的整数倍，最低 2 MS/s。连接模式还要求采样率不超过 16 MS/s。可用 `--iq-file` 指定其他样本路径。

## FT1 广播

Python 3 与 NumPy 调用仓内[广播参考解码器](../../verification/software/sle-stack/tools/sle_frame_reference.py)，无需编译。扫描要求同步字完全匹配。结果包含 CRC 检查，未检出帧不能证明没有信号。

```sh
python3 scan_sle_capture.py "$CAPTURE_DIR" --channels 2424 --dur 1 --out frames.json
```

## FT1 连接

先按[工程说明](../../README.md)准备依赖并在仓库根目录运行 `make host`。回到本目录，将 C 扫描器与宿主 Rust FFI 静态库链接。以下命令适用于小端 Linux 宿主。

```sh
cc -std=c11 -O2 sle_capture_scan.c \
  "../../build/rust/$(uname -m)-unknown-linux-gnu/release/libsle_codec_ffi.a" \
  -Wl,--gc-sections -lm -ldl -pthread -o /tmp/sle_capture_scan
python3 scan_sle_capture.py "$CAPTURE_DIR" --scanner /tmp/sle_capture_scan \
  --lid "$LID_HEX" --crc-init "$CRC_INIT" --channels 2424
```

从对应连接的接入指示取得十六进制 LID 和 CRC 初值（十进制或 `0x` 前缀）。连接模式扫描整份文件，可指定单个信道或省略 `--channels` 扫描带内所有信道。每行输出一条通过 CRC 的帧记录（JSONL）。也可直接运行 C 程序，省去 Python 和元数据文件。

```sh
/tmp/sle_capture_scan "$IQ_FILE" 4000000 2424000000 "$LID_HEX" "$CRC_INIT" 2424
```
