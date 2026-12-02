# 更新日志

## v2.2

- 改为pbuf零拷贝DDR描述符环：PS解析应用协议头，将GEM DMA已写入DDR的payload转换为8字节 `{addr,len}` 描述符，不再复制图片payload或执行应用层payload缓存刷新；底层DMA接收缓存维护保留。
- 增加256项描述符环及独立非缓存DDR段。PS批量发布生产索引，PL自主读取描述符和payload，PS根据累计完成索引批量释放pbuf，取消逐描述符GPIO握手。
- 增加非对齐AXI读取适配，RGB888解包支持跨拍、跨描述符拼接；输入尺寸保持28×28至1920×1080。
- 恢复队列最大占用、容量不足拒收、`ERR_MEM`、`refused_data`重试、每帧描述符数量及pbuf最长持有时间统计；回收腾出空间后主动重试已拒收数据。
- 增加AXI响应错误计数、描述符合法性检查和安全停止机制；异常时先排空已接受的读命令，再复位PL并释放残留pbuf。
- 更新Block Design的DMA状态连接，增加诊断GPIO；pbuf池配置增至512，TCP接收窗口保持lwIP 1.4.1支持的上限65535字节。
- PL顶层临时testbench覆盖非对齐分段、环回绕、背压、错误注入及停止排空，项目实际 `test_1.png` 仿真分类为7；PS通过严格编译检查，新增临时测试文件及产物已清理。
- 更新根目录README的简介和目录说明，明确区分历史行缓冲方案、逐描述符握手方案与当前描述符环实现；已有 `pipeline_v7/`、`pipeline_v8/` 数据不作为v2.2性能结果。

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
