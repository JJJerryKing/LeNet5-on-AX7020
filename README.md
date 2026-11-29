# LeNet5 on AX7020

基于 Xilinx Zynq-7000 AX7020（XC7Z020-1CLG400）的 LeNet-5 FPGA 推理工程。PS基于LwIP TCP接收可变尺寸RGB图片及宽高，写入固定DDR并刷新缓存；PL通过AXI Master读取图片，完成灰度化、缩放到28×28及LeNet推理；推理结束后产生中断，PS读取result并转发给PC；PL中的预处理模块使用verilog而不是HLS。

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

Export Hardware → Launch SDK，编译PS_Ethernet_bsp和PS_Ethernet

### 4. 启动

连接电源、JTAG 和网线，SDK中同时运行PL和PS

### 5. 配置网络

PC和PS处于同一局域网

### 6. 发送图片并查看结果

```bash
cd LeNet5.srcs/sources_1/new/PC
python ethernet.py test_dataset/test_1.png
```
