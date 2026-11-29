# PS PL DDR 行环形缓冲流水设计

## 1. 目标

将当前“PS 收完整帧后通知 PL、PL 再读取整帧”的串行流程改为行级流水：PS 每收到一行完整的 RGB888 数据，就把该行写入 DDR 环形缓冲区；PL 发现有未消费行后立即读取并送入现有预处理流水线。PS 接收后续行与 PL 处理前一行可以并行进行。

设计保持现有 PC 端数据协议、RGB888 格式、最近邻灰度预处理、28×28 行输出和 LeNet 网络结构不变。变化只发生在 PS 接收调度、PS/PL 行所有权协议、预处理 DDR 读取控制和 Block Design 控制连接。

## 2. 非目标

- 不修改 PC 端发送协议；TCP 数据仍为 `RGB8`、宽、高和连续 RGB888 像素。
- 不改变缩放、灰度计算、LeNet 行接口和分类结果接口。
- 不将 `produced_row`、`consumed_row` 放入 DDR 控制块。
- 不为 PL 增加 DDR 写事务。
- 不修改旧版 `PL.v`、`preprocessing.v` 和 HLS 工程。
- 本阶段只形成设计，不修改 PS、RTL 或 Block Design 实现。

## 3. 已选方案

### 3.1 DDR 保存行槽，GPIO 传递计数器

DDR 中只保存图片参数头和固定大小的行槽。PS 通过 AXI GPIO 向 PL 发布 `produced_row`，PL 在本地维护 `consumed_row`，并通过另一个 AXI GPIO 返回给 PS。

选用该方案的原因：

- PL 可以直接比较两个同步寄存器，不需要反复读取 DDR 控制字；
- `aq_axi_master_v2` 继续保持只读，不需要实现 AXI 写通道；
- PS 发布计数器前完成行数据缓存刷新，数据与所有权的先后关系清晰；
- 可以复用当前工程已有的双通道 AXI GPIO，不增加新的 AXI 从设备。

### 3.2 未选方案

- **计数器放入 DDR**：PL 需要轮询 `produced_row` 并写回 `consumed_row`，必须扩展 AXI Master 写通道，同时增加 PS 端缓存失效和内存顺序处理，控制复杂度更高。
- **整帧双缓冲**：能够让接收和推理跨帧重叠，但不能实现同一帧内的逐行流水，占用的 DDR 空间也更大。
- **每行由 PS 产生启动脉冲**：脉冲与行数据所有权耦合，环满和 PS/PL 速率不一致时难以表达积压行数，不如单调计数器可靠。

## 4. 总体数据流

```text
PC TCP 字节流
      │
      ▼
PS ethernet.c
  拼成一行 RGB888
      │ 写入空闲槽、刷新该槽缓存
      ▼
DDR D-Cache 环形行缓冲
      │                     PS 通过 GPIO 发布 produced_row
      │                                      │
      └───────────────► preprocessing_v2 ◄───┘
                              │
                              │ 读取 consumed_row 对应槽
                              ▼
                    RGB 解包和最近邻灰度
                              │ 28×13-bit 行
                              ▼
                         LeNet_top
                              │
                              ▼
                           分类结果

PL 完整取走一个源图行后：consumed_row = consumed_row + 1
PS 读取 consumed_row 后：释放相应 DDR 槽位
```

## 5. DDR 布局

### 5.1 固定参数

| 参数 | 建议值 | 说明 |
|---|---:|---|
| `IMAGE_DDR_BASE` | `0x1000_0000` | 保持当前图片区域基址 |
| `IMAGE_HEADER_SIZE` | 16 字节 | 保存宽、高和保留字段 |
| `D_CACHE_BASE` | `0x1000_1000` | 与参数头分离，并满足缓存行和 AXI 对齐 |
| `MAX_WIDTH` | 1920 | 保持当前输入上限 |
| `MAX_ROW_BYTES` | 5760 | `1920 × 3` |
| `ROW_SLOT_STRIDE` | 5760 字节 | 每槽固定大小，64 字节和8字节对齐 |
| `ROW_RING_DEPTH` | 8 | 默认8槽，后续可作为统一配置参数调整 |
| D-Cache 总大小 | 46080 字节 | `5760 × 8` |

参数头保持当前小端格式：

| 偏移 | 长度 | 内容 |
|---:|---:|---|
| `0x00` | 4 | `src_width` |
| `0x04` | 4 | `src_height` |
| `0x08` | 4 | 保留，写0 |
| `0x0C` | 4 | 保留，写0 |

每个槽只使用前 `src_width × 3` 字节，剩余部分不要求清零。固定槽跨度保证任意宽度下每个槽的起始地址都满足 `aq_axi_master_v2` 的8字节对齐要求。

槽地址计算如下：

```text
slot_index = row_counter % ROW_RING_DEPTH
slot_addr  = D_CACHE_BASE + slot_index × ROW_SLOT_STRIDE
row_bytes  = src_width × 3
```

`ROW_RING_DEPTH` 取2的幂时，PL 中的取模可直接使用计数器低位。PS 与 PL 必须使用相同的深度、槽跨度和基地址。

## 6. 生产消费协议

### 6.1 计数器含义

`produced_row` 和 `consumed_row` 都是从0开始、按行单调递增的32位计数器，不是物理槽号。每帧开始前，两者都复位为0；当前图片最大1080行，因此一帧内不存在计数器回卷问题。

```text
缓冲区为空：produced_row == consumed_row
待处理行数：produced_row - consumed_row
缓冲区已满：produced_row - consumed_row == ROW_RING_DEPTH
```

生产者只能写 `produced_row % ROW_RING_DEPTH` 对应的槽；消费者只能读 `consumed_row % ROW_RING_DEPTH` 对应的槽。

### 6.2 发布顺序

PS 发布一行必须严格遵守：

1. 确认环形缓冲未满；
2. 将完整一行写入当前生产槽；
3. 对该槽的有效字节范围执行 `Xil_DCacheFlushRange`；
4. 完成必要的内存屏障；
5. 最后通过 AXI GPIO 写入新的 `produced_row`。

PL 只有观察到新的 `produced_row` 后才允许读取对应槽，因此不能看到尚未刷新完成的行。

### 6.3 消费完成语义

`consumed_row` 表示对应源图行已经完全离开 DDR 和 RGB 解包缓存，该槽可以被 PS 覆盖。它不表示 LeNet 已经完成一个输出行。

源图宽高可大于等于28，最近邻缩放会丢弃部分源行，也可能在消费某个源图行时才生成一行28像素数据，因此源图行和 LeNet 输入行不是一一对应关系。PL 应在以下条件同时满足后递增 `consumed_row`：

- 当前行 AXI 读命令已经完成；
- `axi64_rgb888_unpack_v2` 已经排空该行的全部字节；
- 该行所有 RGB 像素已经被 `nearest_gray_v2` 接收。

如果 `nearest_gray_v2` 正持有一行待 LeNet 接收的数据，它会通过 ready/valid 背压阻止解包器排空，因此消费计数不会提前推进。

## 7. 帧级时序

### 7.1 帧开始

PS 收齐12字节 TCP 头后即可获得宽和高，并执行：

1. 检查尺寸合法性；
2. 写入并刷新16字节 DDR 参数头；
3. 将 `produced_row` 清零；
4. 确认 PL 返回的 `consumed_row` 为0且处于可启动状态；
5. 通过现有 start/ready 握手启动本帧预处理；
6. 开始把后续 TCP RGB 字节拼成行并写入 D-Cache。

PL 接受帧启动后只读取一次参数头，配置 `nearest_gray_v2`，随后进入等待行状态。PS 不需要为每一行产生额外启动脉冲。

### 7.2 行流水

当 `produced_row != consumed_row` 时，PL 发起一次行读命令：

```text
地址 = D_CACHE_BASE
     + (consumed_row % ROW_RING_DEPTH) × ROW_SLOT_STRIDE
长度 = src_width × 3
```

当前行完成后，PL 将 `consumed_row` 加1；如果仍有积压行，立即处理下一行，否则回到等待状态。PS 可同时继续接收、写入和发布后续行。

### 7.3 帧结束

PS 收到并发布第 `src_height` 行后，停止增加 `produced_row`，但继续处理网络和 GPIO 事件。PL 在 `consumed_row == src_height` 后不再读取新槽，并等待：

- 最近邻模块完成整帧源像素消费；
- 28行灰度结果均已交给 `LeNet_top`；
- LeNet 产生最终分类结果。

PS 完成原有分类结果确认和 TCP 回复后，才能复位帧级计数器并接受下一帧。

## 8. PS 软件设计

### 8.1 `ethernet.c`

当前代码直接把 TCP payload 连续写到 `IMAGE_DDR_BASE + 16`，并在整帧接收完成后一次刷新。需要改成以下职责：

- 保存 `width`、`height`、`row_bytes`、当前行已收字节数和当前生产计数；
- TCP 数据可以在任意字节处分段，必须跨 pbuf 保存行组装进度；
- 一行收齐后刷新当前槽并发布 `produced_row`；
- 一个 pbuf 中包含多行时，循环发布多行；
- 环满时保留尚未处理的 pbuf 和偏移，不释放 pbuf，也不调用对应长度的 `tcp_recved`；
- 主循环发现 `consumed_row` 推进后继续消费保留的 pbuf，使 lwIP 接收窗口形成自然背压；
- 最后一行发布后设置“网络帧接收完成”，但不复位环形缓冲状态。

正在写入但尚未发布的槽由 PS 独占。只要开始写该槽时缓冲区未满，消费者只能释放更多槽，不会使该槽在行中途失效。

### 8.2 `ethernet.h`

对外接口从单一 `frame_ready` 扩展为帧配置、接收服务和完成状态，例如：

```c
int  ethernet_frame_config_ready(void);
int  ethernet_frame_rx_done(void);
void ethernet_service_rx(u32 consumed_row);
u32  ethernet_produced_row(void);
```

具体函数名可在实现时调整，但 `main.c` 不应直接操作 `ethernet.c` 内部的 pbuf 和行组装状态。

### 8.3 `main.c`

主状态机由“等待整帧后启动 PL”改为“收到参数后启动 PL、接收与处理并行”。建议状态为：

```text
WAIT_HEADER
START_FRAME
START_ACK
STREAM_FRAME
WAIT_RESULT
RESULT_ACK
```

`STREAM_FRAME` 中每次循环均执行：

- 读取 PL 返回的 `consumed_row`；
- 调用 Ethernet 接收服务继续处理可能被环满阻塞的 pbuf；
- 将最新 `produced_row` 写入控制 GPIO；
- 保持 lwIP 定时器和网口输入处理；
- 独立观察分类完成中断。

分类结果确认流程保持当前设计，但不能再通过复位 PL 来释放每一行；复位仅用于帧边界初始化和异常恢复。

## 9. PL RTL 设计

### 9.1 `PL_v2.v`

顶层增加：

```verilog
input  [31:0] produced_row;
output [31:0] consumed_row;
```

这两个端口连接 `preprocessing_v2`。现有 `I_data_valid/I_data_ready` 继续表示帧配置启动握手，`O_data_valid/O_data_ready` 继续表示最终分类结果确认，不能复用为行级通知。

### 9.2 `preprocessing_v2.v`

现有状态机在读取参数头后提交一条整帧图片读命令。新状态机改为：

```verilog
localparam S_IDLE       = 4'd0;
localparam S_HDR_CMD    = 4'd1;
localparam S_HDR_DATA   = 4'd2;
localparam S_WAIT_ROW   = 4'd3;
localparam S_ROW_CMD    = 4'd4;
localparam S_ROW_STREAM = 4'd5;
localparam S_ROW_DRAIN  = 4'd6;
localparam S_FRAME_END  = 4'd7;
```

流程如下：

1. `S_IDLE` 接受一次帧启动；
2. `S_HDR_CMD/S_HDR_DATA` 读取并锁存宽、高，配置 `nearest_gray_v2`；
3. `S_WAIT_ROW` 比较 `produced_row` 和本地 `consumed_row`；
4. 有新行时，`S_ROW_CMD` 按槽地址和 `row_bytes` 提交一条 AXI 读命令；
5. `S_ROW_STREAM` 将数据交给现有解包器和最近邻模块；
6. `S_ROW_DRAIN` 等待读命令完成且解包器排空，然后递增 `consumed_row`；
7. 未消费完 `src_height` 行时返回 `S_WAIT_ROW`，否则进入 `S_FRAME_END`；
8. 帧内流水全部排空后回到 `S_IDLE`，等待下一帧配置。

`produced_row` 由 AXI GPIO 寄存输出，同 `preprocessing_v2` 使用同一 `FCLK_CLK0` 时钟域，不需要额外异步跨时钟处理。

### 9.3 保持不变的 RTL

- `aq_axi_master_v2.v`：已经支持8字节对齐地址、指定字节长度和一次一个读命令，可直接用于逐行读取；
- `axi64_rgb888_unpack_v2.v`：允许输入间歇并支持最后一拍 `keep`，行与行之间停顿不会破坏 RGB 解包；
- `nearest_gray_v2.v`：源坐标寄存器在 valid/ready 没有握手时保持，能够跨行等待；
- `LeNet_top.v` 及下级模块：继续接收28次整行 valid/ready 数据；
- `argmax.v` 和分类结果通路：不受 DDR 行缓冲影响。

## 10. Block Design 控制映射

建议重新分配现有两个双通道 AXI GPIO：

### 10.1 PS 到 PL 的控制 GPIO

| 通道 | 宽度 | 内容 |
|---|---:|---|
| Channel 1 | 32 | `produced_row` |
| Channel 2 | 3 | 帧启动、计算复位、分类结果确认 |

Channel 2 的具体位序应在 `main.c` 和 Block Design 中统一定义，替代当前分别散落在两个 GPIO 通道中的 start/reset/ready 控制。

### 10.2 PL 到 PS 的状态 GPIO

| 通道 | 宽度 | 内容 |
|---|---:|---|
| Channel 1 | 12 | `[9:0] result_q`、`I_data_ready`、`O_data_valid` |
| Channel 2 | 32 | `consumed_row` |

`O_data_valid` 仍直接连接 `IRQ_F2P[0]` 产生分类完成中断，同时在状态 GPIO 中保留电平供 PS 状态机确认。

Block Design 中需要更新 AXI GPIO 宽度、Slice/Concat 连接以及 ILA 观测信号。`design_1_v2_wrapper.v` 和 `bd/mref/PL_v2` 元数据由 Vivado 刷新，不手工编辑。

## 11. 需要修改的文件

### 11.1 必须修改

| 文件 | 主要变化 |
|---|---|
| `LeNet5.sdk/v2/PS_Ethernet/src/ethernet.c` | TCP 字节流逐行组装、环满背压、逐槽缓存刷新和行发布 |
| `LeNet5.sdk/v2/PS_Ethernet/src/ethernet.h` | 暴露帧配置、接收服务、生产计数和接收完成状态 |
| `LeNet5.sdk/v2/PS_Ethernet/src/main.c` | 帧启动时机、流式状态机、GPIO 生产消费计数交互 |
| `LeNet5.srcs/sources_1/new/preprocessing_v2/preprocessing_v2.v` | 整帧读控制改为逐行等待、寻址、读取和消费计数更新 |
| `LeNet5.srcs/sources_1/new/preprocessing_v2/PL_v2.v` | 增加生产计数输入、消费计数输出并连接预处理模块 |
| `LeNet5.srcs/sources_1/bd/design_1_v2/design_1_v2.bd` | GPIO 宽度、位域、Slice/Concat 和 PL 端口连接 |

### 11.2 文档同步

| 文件 | 主要变化 |
|---|---|
| `README.md` | 顶层数据流由整帧串行改为 PS/PL 行级流水 |
| `LeNet5.srcs/sources_1/new/README.md` | 更新 PL、预处理和握手结构说明 |
| `LeNet5.srcs/sources_1/new/preprocessing_v2/README.md` | 记录 D-Cache 布局、计数器协议、GPIO 映射和缓存顺序 |

### 11.3 工具刷新但不手工编辑

- `LeNet5.srcs/sources_1/bd/mref/PL_v2/component.xml`；
- `LeNet5.srcs/sources_1/bd/mref/PL_v2/xgui/PL_v2_v1_0.tcl`；
- `LeNet5.srcs/sources_1/bd/design_1_v2/hdl/design_1_v2_wrapper.v`；
- Vivado 导出的硬件平台描述和 SDK BSP 元数据。

## 12. 关键约束与风险

- TCP pbuf 边界与图像行边界无关，PS 必须支持一行跨多个 pbuf，以及一个 pbuf 包含多行。
- PS 只能在缓存刷新完成后增加 `produced_row`；反过来的顺序会让 PL 读到旧缓存内容。
- 环满时不能丢弃已交给回调但尚未写入 DDR 的 pbuf，必须保留并延迟确认接收窗口。
- `ROW_SLOT_STRIDE` 必须至少容纳最大行，并满足 AXI Master 的8字节地址对齐；建议同时保持64字节缓存行对齐。
- PS 和 PL 对环深度、槽跨度、基址及计数器复位时机必须完全一致。
- `consumed_row` 只能在整行离开解包缓存后更新，不能仅以 AXI `rd_done` 作为槽位释放条件。
- 帧结束以 `src_height` 行均被消费为输入侧条件，以28行均交付和分类结果产生为计算侧条件，两者不能混为一个完成信号。
- PL 异常复位时 PS 必须丢弃当前帧并重新建立两个计数器，不能沿用复位前的槽所有权状态。

## 13. 实现边界

本设计的功能边界是：同一帧内，PS 接收第 `n+1` 行时，PL 可以读取或处理第 `n` 行；PL 没有可消费行时等待，PS 发现环满时通过 TCP 接收窗口背压等待。分类结果仍然在完整图片的28行网络输入全部处理后产生，对 PC 的回复协议保持不变。
