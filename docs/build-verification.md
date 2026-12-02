# 离线重建与检查记录

日期：2026-12-02。工具：Windows上的Vivado 2017.4、SDK 2017.4。

本文件保留之前的离线重建记录。用户随后要求删除`.Xil`、`build`及`scripts`，
下文输出文件和脚本路径已不在当前工作树中；对应脚本可在提交`a5aa884`中查看。
后续通过Vivado/SDK界面重新生成的产物，应单独记录哈希并验收。

## 来源与边界

- 从候选提交`22f59b92817d751e68e70f9e2b01bc389c5eaa32`创建独立干净Git检出后构建。
- 未复制原工作区的生成BD/IP目录、checkpoint、HDF或ELF；当前BD及10个ROM产物重新生成。
- 清理旧实现后，当前RTL、PS C/H/链接脚本、MSS及本地lwIP源码与该构建输入一致。
  后续改动为PC采集/绘图保护、文档、构建结果检查及工程排序/缓存代理元数据，不改变固件功能源码。
- 工程的38个输入注册、当前顶层和器件经复核保持一致；旧HLS仓库和旧源码引用均不再参与构建。
- 本记录不代表已做板端分类、网络性能、异常恢复或长期运行验收；这些由用户执行。

## PL结果：通过离线构建

在干净检出中运行`vivado.bat -mode batch -source scripts/build_pl.tcl`：
当前BD生成、所有IP综合、顶层综合、实现、bitstream和HDF导出均完成。

| 指标 | 实测构建结果 |
| --- | --- |
| 器件 | xc7z020clg400-1 |
| WNS / TNS | +2.822 ns / 0 |
| WHS / THS | +0.020 ns / 0 |
| 建立 / 保持失败端点 | 0 / 0 |
| 最差脉宽余量 | +8.750 ns |
| bitgen报告 | 0 Errors，0 Critical Warnings，222 Warnings |
| DRC报告 | 0错误，265条普通警告 |

时序报告明确为“All user specified timing constraints are met”。
普通警告主要涉及DSP流水建议、LUT项检查、无可布线负载，以及BD信号类型/ILA可选USER属性；
不将这些警告描述为“零警告”。完整报告原保留在本机构建输出中，现已随`build`删除。
此前自动网表扫描出现过math_real.vhd缺失诊断；本次批处理生成、综合和实现没有因此失败，
没有修改工具安装文件，也没有用旧输出绕过重建。

## PS结果：通过编译和链接

使用上述新HDF，在新`build/sdk`工作区创建硬件平台，注册干净检出内的`sw_repo`，
导入BSP和应用，重新生成BSP并构建PS应用。

- 本地lwip141库版本2.1，生成头文件：PBUF_POOL_SIZE=512、PBUF_POOL_BUFSIZE=1700、TCP_WND=65535。
- 生成的GEM接收代码仍在pbuf_realloc后、交给lwIP前执行非一致性接收数据缓存失效。
- ELF为32位小端ARM可执行文件，入口`0x00100000`。
- `.rx_desc`为NOBITS段，地址`0x3FF00000`、大小`0x800`（256×8），不与普通BSS重叠。
- text/data/bss分别为104232/3884/3268912字节，ELF文件363236字节。

SDK 2017.4的CDT输出解析器记录了ConsoleOutputSniffer空指针异常，退出时有TCF断链日志。
为避免仅凭IDE退出码判断成功，又直接用生成Makefile强制重建BSP和应用，均返回0；
补齐SDK/bin、ARM编译器及gnuwin路径后，应用没有缺少预构建助手或被忽略的make失败。
独立重建前后ELF的SHA256一致。SDK服务日志原保留于构建输出，现已随`build`删除，IDE诊断在此记录。

厂商代码仍有编译警告：tcp.c的16位窗口上限比较、GEM BD终止指针可能未初始化。
本次没有擅自重写厂商驱动；板端异常恢复和长时间运行仍必须验收。

## 配套产物及SHA256

以下是之前重建产物的路径和哈希。产物未加入Git，现已按用户要求删除，需从源码重建。

| 文件 | SHA256 |
| --- | --- |
| `build/hardware/design_1_v2_wrapper.bit` | `B3A9F0009CA820022164ED1B958F7692BFF8E51A83869236DEDA7E698502B6EA` |
| `build/hardware/design_1_v2_wrapper.hdf` | `84F2AE74A875A259BE4C2AAFEC1BA5AD0B2BB97A04EEFB79FAB37FC4994913D2` |
| `build/software/PS_Ethernet.elf` | `024E4344C91DEF7786486A61060F1657E459580974445492E997D6DBB69331C9` |

时序和DRC报告原位于`build/hardware`。
PL日志、SDK服务/Eclipse日志、独立BSP和应用make日志原位于`build/verification`。
临时干净检出在检查结束后移除，下载产物及日志随后随`build`一并删除；本文件保留检查结论。

## PC离线检查

- 当前9个串口统计字段按独立字面量样例逐项比对通过。
- 旧rx/pl-only日志和frame_error被拒绝，不静默丢失统计。
- Python语法检查、当前CSV无界面绘图和P95汇总通过。
- 缺少新统计字段的历史CSV被拒绝。
- 已存在的输出目录被拒绝，且检查发生在打开UART/网络前。
- 临时CSV、PNG及测试脚本已清理，没有伪造本次板端性能数据。

## 待用户完成

设备：COM4、115200 baud、10.4.162.19:6001。
按[验收清单](acceptance.md)下载本次配套文件，检查7/2/1分类、多尺寸连续收发、
异常恢复及至少1小时运行，保存新的CSV/run.json/图和产物身份。
未得到用户通过确认前，不创建新的稳定发布标签，不推送远端；v2.2及之前标签保持不变。
