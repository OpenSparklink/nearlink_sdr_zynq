<!-- SPDX-License-Identifier: AGPL-3.0-only -->
# 720p30 HEVC 与 FT2 分组

在本目录运行 `python3 test_sle_video.py`，只依赖 Python 标准库。测试覆盖分组重组、序号回绕和拥塞反馈。应用可用 `frame_groups` 分拆访问单元，将接收端核验结果交给 `VideoRate.feedback` 调整下一帧码率。

可选编码演示通过 ctypes 加载本地编译的共享库，动态链接系统 FFmpeg 的 libavcodec 和 libavutil。仓库不捆绑编码器二进制。编译需要相应开发头文件、C 编译器和 pkg-config，运行还需要支持 `hevc_qsv` 的 FFmpeg、Intel QSV 硬件及驱动。

```sh
cc -O2 -shared -fPIC sle_hevc.c $(pkg-config --cflags --libs libavcodec libavutil) -o /tmp/sle_hevc.so
ffmpeg -v error -re -f lavfi -i testsrc2=size=1280x720:rate=30 -t 3 -pix_fmt nv12 -f rawvideo - |
  python3 sle_video.py --library /tmp/sle_hevc.so --kbps 1150 > demo.hevc
```

命令从标准输入逐帧读取 1280×720 NV12，以固定目标码率输出 Annex B HEVC。上例用系统 ffmpeg 命令生成测试图，无需摄像头或无线链路。
