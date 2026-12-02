# LeNet5 on AX7020

基于 Xilinx Zynq-7000 AX7020（XC7Z020-1CLG400）的 LeNet-5 FPGA 推理工程，支持28×28至1920×1080的RGB888输入。PC通过TCP发送图片及宽高；PS解析应用协议头，将已经由GEM DMA写入DDR的pbuf转换为8字节 `{addr,len}` 描述符，无需再次复制图片payload或执行应用层payload缓存刷新；PL通过AXI Master直接读取图片，使用Verilog完成灰度化、缩放到28×28及LeNet推理；推理结束后产生中断，PS读取分类结果并返回PC。底层GEM驱动仍负责DMA接收缓存一致性维护。

当前开发实现采用256项DDR描述符环。PS批量写入描述符并通过GPIO发布生产索引，PL自主消费并返回累计完成索引，PS据此批量释放pbuf，不再逐描述符握手。描述符区使用独立非缓存DDR段；系统提供队列占用、拒收重试、pbuf持有时间及AXI响应错误统计，并支持异常停止与读事务排空。历史v2.1使用8槽DDR行缓冲及 `produced_row/consumed_row` 接口，与当前实现不同；历史版本变更见[更新日志](CHANGELOG.md)。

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
├── new/                            PL 端 RTL、历史测试程序和报告
│   ├── preprocessing_v2/           当前 DDR 描述符环预处理实现
│   │   ├── PL_v2.v                 PL 顶层，连接预处理、LeNet 及 DMA 状态
│   │   ├── preprocessing_v2.v      描述符环消费、AXI 读取、错误统计及异常排空
│   │   ├── axi64_unaligned_adapter.v  任意字节地址的 64 位 AXI 读取适配
│   │   ├── axi64_rgb888_unpack_v2.v   跨拍、跨描述符的 RGB888 字节重组
│   │   ├── aq_axi_master_v2.v      64 位只读 AXI Master
│   │   ├── nearest_gray_v2.v       最近邻缩放及灰度化
│   │   └── update_desc_ring.tcl    更新描述符环所需的 Vivado 连接
│   ├── coe/                        LeNet 权重、偏置等存储器初始化数据
│   └── PC/                         Ethernet/UART 客户端及测试图片
│       └── test/delay_ethernet/     延迟采集、绘图及历史测试结果
│           ├── pipeline_v7/        历史行缓冲方案的延迟数据与图片
│           └── pipeline_v8/        历史逐描述符握手方案的延迟数据与图片
├── ip/                             权重/偏置 ROM 及旧版 HLS IP 配置
└── bd/
    ├── design_1_v2/                Verilog 预处理版 Block Design 及 HDL Wrapper
    ├── design_1/                   旧版 HLS Block Design 及 HDL Wrapper
    └── mref/                       PL、PL_v2 的模块引用元数据
LeNet5.sdk/
├── v2/
│   ├── PS_Ethernet/src/
│   │   ├── ethernet.c / ethernet.h TCP 接收、描述符环、pbuf 回收及统计
│   │   ├── main.c                 帧配置、生产索引发布及异常恢复
│   │   └── lscript.ld             独立 DDR 描述符区的链接布局
│   ├── PS_Ethernet_bsp/            BSP 配置：TCP 窗口 65535、pbuf 池 512
│   └── patches/                    网口 DMA 接收缓存修复补丁及应用说明
├── PS_Ethernet/                    旧版 PS 网络应用
├── PS_Ethernet_bsp/                旧版 BSP 配置
└── PS/                             旧 UART 方案源码
hls/                                旧版 HLS 预处理源码、构建脚本及导出 IP
sw_repo/sw_services/lwip141_v2_1/   本地 lwIP 1.4.1（BSP 库版本 2.1），含 DMA 缓存修复
docs/                              历史 DDR 行环形缓冲流水设计说明
```

现有 `pipeline_v7/` 和 `pipeline_v8/` 是历史采集结果，不代表当前DDR描述符环实现的性能或正确性。BSP参数修改后须重新生成BSP才能生效。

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
