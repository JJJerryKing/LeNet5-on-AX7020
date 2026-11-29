# 更新日志

## v2.1

- PS和PL改为同帧行级流水，通过DDR环形行缓冲和GPIO交换`produced_row`、`consumed_row`。
- PS增加pbuf队列、环满背压及帧异常恢复；PL按行读取和释放DDR槽位。
- 预处理支持原生28×28输入，最大输入保持1920×1080。
- 增加项目本地lwIP 2.1库，保留DMA接收缓存失效修复，避免重新生成BSP时丢失；TCP接收窗口保持65535字节。
- 增加pbuf队列与refused_data诊断统计，保存pipeline_v7延迟数据及绘图。
- 当前每张图片100次测试的PC平均总耗时：28×28为1.149 ms、640×480为13.339 ms、1920×1080为86.443 ms。

## v2

- 使用Verilog重写preprocessing模块，替换HLS预处理IP。
- 增加v2顶层、Block Design及SDK工程，保留旧版实现。
- 修复网口DMA接收缓存一致性问题。

## v1.3

- 优化收帧延迟和PL处理延迟

## v1.2

- PS新增Ethernet传输。

## v1.1

- 增加预处理模块。

## v1

- Stable main release v1
