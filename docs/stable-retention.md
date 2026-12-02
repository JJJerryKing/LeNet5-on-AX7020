# 当前唯一实现清单

当前保留DDR描述符环版本，RTL保留v2模块名称；SDK应用及BSP已移至LeNet5.sdk根目录，硬件平台为新建的_1。
整理前快照为`1f24c35`，额外旧配置归档为`9237c56`。旧实现和历史测量结果从本地移除，
可从这些提交或原版本标签恢复；不改写已有历史。

## 保留入口

- `LeNet5.xpr`，顶层`design_1_v2_wrapper`，BD为`design_1_v2`。
- `preprocessing_v2/PL_v2.v`、`preprocessing_v2.v`、`aq_axi_master_v2.v`、
  `axi64_unaligned_adapter.v`、`axi64_rgb888_unpack_v2.v`、`nearest_gray_v2.v`。
- 共用RTL为`LeNet_top.v`、`line_loader_plus.v`、`mac.v`、`relu_plus.v`、
  `average_pooling.v`、`AverPooling.v`、`Line_Cache2.v`、`Line_Out_Cache.v`、
  `fullconnect.v`、`argmax.v`。共16个RTL，池化和行缓存模块均保留真实依赖。
- `LeNet5.srcs/sources_1/bd/design_1_v2`及`bd/mref/PL_v2`的当前配置、wrapper和元数据。
- c1/c3/c5/f6/output各一组weight、bias，共10个ROM XCI与10个COE。
  用户约束集为空，当前BD/IP生成约束由保留输入重建，不删除手工维护约束。
- `LeNet5.sdk/PS_Ethernet`的工程配置及完整应用源码；
  `PS_Ethernet_bsp`的项目配置和system.mss；
  硬件平台名为`design_1_v2_wrapper_hw_platform_1`，处理器为`ps7_cortexa9_0`。
- 当前bitstream、HDF、硬件平台初始化文件及应用ELF；产物路径和SHA256见`docs/firmware-manifest.json`。
- 本次Vivado时序、DRC及利用率报告，以及PC results下现存的CSV、图片和运行记录。
- `sw_repo/sw_services/lwip141_v2_1`完整本地网络库。
- PC TCP客户端、采集脚本、绘图脚本、依赖版本文件以及test_1/2/3.png。
- 根README、CHANGELOG、当前接口说明、历史构建记录及验收清单。

## 历史与生成物

旧UART和SDK网络应用、旧BD/mref、HLS源码及旧IP、archive、替代Lenet实现、
旧输入模块和测试程序均不再是本地可选运行链。
旧性能目录从工作树移除，本次新数据写入独立results目录，不混用旧CSV。
删除的已跟踪内容可从Git恢复，生成缓存、日志和输出通过Vivado/SDK界面重新生成。
按用户要求移除`.Xil`、`build`及`scripts`，旧自动构建和维护脚本保留在Git历史中。

`sim_1`顶层为`PL_v2`，只是当前模块入口，不附带持久化testbench。
本次不增加测试文件，脚本检查采用临时数据并在结束后清理。

## 状态与限制

引用清理、唯一实现范围、采集口径和文档已统一。
本地Vivado曾在扫描生成网表时报告缺少系统math_real.vhd；本次干净重建的实际结果
以[构建记录](build-verification.md)为准，不能用以前的bitstream/HDF/ELF替代。
[板端验收](acceptance.md)由用户执行；通过前保留为候选版本，不创建新的稳定标签。
