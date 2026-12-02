# LeNet5 on AX7020

本仓库是 ALINX AX7020（XC7Z020CLG400-1）上的LeNet-5推理实现。PC通过TCP发送28<=width<=1920，28<=height<=1080的RGB888图片，PS解析12字节应用头，把GEM DMA已写入DDR的pbuf(这一部分由lwip协议栈完成)转换为8字节{addr,len}DDR描述符环；PL自主读取描述符，及其指向的像素，用Verilog完成灰度化、缩放和LeNet推理，中断触发PS读取分类结果后返回PC。

##  Quick Start（快速开始）

1. 配置PS ip和PC ip为同一网段

2. sdk中运行PL和PS

3. PC
   ```powershell
   pip install -r LeNet5.srcs/sources_1/new/PC/requirements.txt
   cd LeNet5.srcs/sources_1/new/PC
   python ethernet.py test_dataset/test_1.png test_dataset/test_2.png test_dataset/test_3.png
   ```
4. （可选）采集端到端延迟
   ```powershell
   python test/delay_ethernet/delay_ethernet.py --uart COM4 --ip 10.4.162.19 --trials 100
   python test/delay_ethernet/plot.py test/delay_ethernet/results/<本次运行目录> --show
   ```

## 目录说明

```text
LeNet5.xpr                                   Vivado 工程入口，顶层 design_1_v2_wrapper
LeNet5.srcs/sources_1/
├── new/
│   ├── preprocessing_v2/                    DDR 描述符环预处理，PL 顶层 PL_v2.v
│   ├── LeNet_top.v 等                       LeNet-5 推理 RTL 及共用子模块（16 个 .v）
│   ├── coe/                                 权重、偏置初始化数据（10 个 .coe）
│   └── PC/                                  TCP 客户端、延迟采集/绘图脚本及测试图片
├── ip/blkmem_*/                             10 个权重、偏置 ROM XCI
└── bd/design_1_v2/                          Block Design 及 HDL Wrapper
LeNet5.runs/impl_1/design_1_v2_wrapper.bit   PL bitstream
LeNet5.sdk/
├── design_1_v2_wrapper.hdf                  硬件描述文件（含 bitstream）
├── design_1_v2_wrapper_hw_platform_1/       硬件平台：bit、ps7_init、system.hdf
├── PS_Ethernet/                             PS 应用工程，Debug/PS_Ethernet.elf 可直接下载
├── PS_Ethernet_bsp/                         BSP：lwip141 2.1、TCP_WND=65535、pbuf 池 512
└── patches/README.md                        网口 DMA 接收缓存修复说明
sw_repo/sw_services/lwip141_v2_1/            本地 lwIP 1.4.1（BSP 库版本 2.1，含缓存修复）
docs/                                        构建记录、板端验收清单、保留清单
CHANGELOG.md                                 版本变更与历史实现记录
```

## 在Vivado和SDK中重建

1. 用Vivado 2017.4打开`LeNet5.xpr`，确认顶层为`design_1_v2_wrapper`，打开`design_1_v2`并执行Validate Design、Generate Output Products。
2. 依次运行综合、实现、Generate Bitstream，检查错误、DRC和时序结果。
3. 通过File → Export → Export Hardware导出HDF，勾选Include bitstream。
4. 在SDK 2017.4导入`PS_Ethernet`和`PS_Ethernet_bsp`，用本次HDF创建或更新硬件平台；现有工程引用`design_1_v2_wrapper_hw_platform_1`。
5. 在SDK Repositories注册本地`sw_repo`，BSP选择lwip141库版本2.1，确认TCP_WND=65535、PBUF_POOL_SIZE=512、PBUF_POOL_BUFSIZE=1700，重新生成BSP并编译应用。
6. 保留应用中的`lscript.ld`及其位于`0x3FF00000`的描述符段，下载本次配套bitstream和ELF。

当前可下载产物及其SHA256见[产物清单](docs/firmware-manifest.json)，包含的实现报告位于`LeNet5.runs/impl_1`。
本次上传收集现有本地产物，没有重新执行综合、实现或PS编译；历史离线重建记录见[构建记录](docs/build-verification.md)。
Vivado缓存、SDK工作区元数据和编译中间文件由界面重新生成。

PC的`results`目录保留现存测量数据。其`run.json`仍保留采集时的原始固件身份和源码状态，
`firmware_commit=unverified`的记录不能用来证明某个ELF的板端验收已经完成。
切换图片组时当前采集脚本等待1秒，这段等待发生在帧计时之外。
长时间运行及异常恢复验收按[验收清单](docs/acceptance.md)由用户完成，本次合并不另建版本标签。
