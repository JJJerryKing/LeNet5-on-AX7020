# LeNet5 on AX7020

基于 Xilinx Zynq-7000 AX7020（XC7Z020-1CLG400）的 LeNet-5 FPGA 推理工程。PS基于LwIP TCP接收可变尺寸RGB图片及宽高，写入固定DDR并刷新缓存；PL通过AXI Master读取图片，完成灰度化、缩放到28×28及LeNet推理；PS和PL进一步流水线化，PS收到一行就写一行，PL就处理一行，处理完就等待下一行；推理结束后产生中断，PS读取result并转发给PC；PL中的预处理模块使用verilog而不是HLS。

当前版本为 **v2.1**，支持28×28至1920×1080的RGB888输入。PS将完整源图行写入8槽DDR环形缓冲，刷新缓存后通过GPIO发布`produced_row`；PL处理完成后更新`consumed_row`，PS据此复用槽位。版本变更见[更新日志](CHANGELOG.md)。

## 环境要求

- ALINX AX7020 开发板（XC7Z020-1CLG400）
- Xilinx Vivado 2017.4
- Xilinx SDK 2017.4
- PC 和开发板通过有线以太网接入同一局域网
- USB-UART 驱动（查看启动和调试日志时使用）
- Python 3 和 Pillow

## 目录说明

```text
LeNet5.xpr                          Vivado 工程入口，默认顶层 design_1_v2_wrapper
LeNet5.srcs/sources_1/
├── new/                            PL 端 RTL、测试程序和报告
│   ├── preprocessing_v2/           Verilog 预处理模块及 PL_v2 顶层
│   ├── coe/                        LeNet 权重、偏置等存储器初始化数据
│   └── PC/                         Ethernet/UART 客户端及测试图片
│       └── test/delay_ethernet/     延迟采集、绘图及各版本测试结果
├── ip/                             权重/偏置 ROM 及旧版 HLS IP 配置
└── bd/
    ├── design_1_v2/                Verilog 预处理版 Block Design 及 HDL Wrapper
    ├── design_1/                   旧版 HLS Block Design 及 HDL Wrapper
    └── mref/                       PL、PL_v2 的模块引用元数据
LeNet5.sdk/
├── v2/
│   ├── PS_Ethernet/                当前 PS 网络应用、PL 调度及链接脚本
│   ├── PS_Ethernet_bsp/            当前 BSP 配置，包含 lwIP 接收窗口等设置
│   └── patches/                    网口 DMA 接收缓存修复补丁及应用说明
├── PS_Ethernet/                    旧版 PS 网络应用
├── PS_Ethernet_bsp/                旧版 BSP 配置
└── PS/                             旧 UART 方案源码
hls/                                旧版 HLS 预处理源码、构建脚本及导出 IP
sw_repo/sw_services/lwip141_v2_1/   项目本地 lwIP 库，包含 DMA 接收缓存修复
docs/                              DDR 行环形缓冲流水设计说明
```

更详细的网络结构和各模块实现思路见 [`LeNet5.srcs/sources_1/new/README.md`](LeNet5.srcs/sources_1/new/README.md)。

## 使用步骤

### 1. 获取工程

```bash
git clone https://github.com/JJJerryKing/LeNet5-on-AX7020.git
cd LeNet5-on-AX7020
```

### 2. PL

打开 `LeNet5.xpr`依次执行 **Generate Output Products → Run Synthesis → Run Implementation → Generate Bitstream**


### 3. PS

Export Hardware → Launch SDK，使用`LeNet5.sdk/v2`下的`PS_Ethernet_bsp`和`PS_Ethernet`工程。

在SDK的 **Xilinx → Repositories** 中添加项目根目录下的`sw_repo`绝对路径，再打开 **Board Support Package Settings**，选择`lwip141`的 **2.1** 版本，确认`tcp_wnd=65535`，重新生成并编译BSP和应用。本地库已包含DMA接收缓存修复，重新生成BSP后无需重复手工打补丁。具体说明见[网口缓存修复说明](LeNet5.sdk/v2/patches/README.md)。

### 4. 启动

连接电源、JTAG 和网线，SDK中同时运行PL和PS

### 5. 配置网络

PC和PS处于同一局域网

### 6. 发送图片并查看结果

```bash
cd LeNet5.srcs/sources_1/new/PC
python ethernet.py test_dataset/test_1.png
```

当前`pipeline_v7`中每张图片100次测试的PC平均总耗时分别为：28×28 **1.149 ms**、640×480 **13.339 ms**、1920×1080 **86.443 ms**。PS接收和PL处理并行，两项时间不能直接相加。完整结果见[延迟优化记录](LeNet5.srcs/sources_1/new/PC/test/delay_ethernet/delay.md)，行缓冲和GPIO接口见[预处理说明](LeNet5.srcs/sources_1/new/preprocessing_v2/README.md)。
