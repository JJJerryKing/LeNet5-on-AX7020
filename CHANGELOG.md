# 更新日志

## v2.3

- 清理旧版本文件，统一当前源码、工程及配套产物。
- SDK应用及BSP移至LeNet5.sdk根目录，统一引用新硬件平台design_1_v2_wrapper_hw_platform_1。
- 保存当前bitstream、HDF、PS ELF、硬件初始化文件、实现报告和现存PC测量结果，增加产物SHA256清单；继续忽略缓存及工作区日志。

## v2.2

- 增加256项描述符环及独立非缓存DDR段，PS解析应用协议头，将GEM DMA已写入DDR的payload转换为8字节 `{addr,len}` 描述符，不再复制图片payload或执行应用层payload缓存刷新；底层DMA接收缓存维护保留。
- PS批量发布生产索引，PL自主读取描述符和payload，PS根据累计完成索引批量释放pbuf，取消逐描述符GPIO握手。
- 增加非对齐AXI读取适配，RGB888解包支持跨拍、跨描述符拼接；输入尺寸保持28×28至1920×1080。

## v2.1

- PS和PL改为同帧行级流水，通过DDR环形行缓冲和GPIO交换`produced_row`、`consumed_row`。
- PS增加pbuf队列、环满背压及帧异常恢复；PL按行读取和释放DDR槽位。
- 增加项目本地lwIP 2.1库，保留DMA接收缓存失效修复，避免重新生成BSP时丢失；TCP接收窗口保持65535字节。

## v2

- 使用Verilog重写preprocessing模块，替换HLS预处理IP
- 修复网口DMA接收缓存一致性问题

## v1.3

- 优化收帧延迟和PL处理延迟

## v1.2

- PS新增Ethernet传输。

## v1.1

- 增加预处理模块。

## v1

- Stable main release v1
