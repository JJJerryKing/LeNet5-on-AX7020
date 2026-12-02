# 板端验收和发布门槛

板端验收由使用者执行。本次不自动下载、复位或操作板卡，不预填验收结果。
设备约定：AX7020，串口COM4/115200，板卡IP 10.4.162.19，TCP端口6001。

## 1. 配套构建及下载

1. 按根README使用Vivado界面构建PL并导出包含bitstream的HDF，再在SDK界面基于该HDF构建BSP和PS。
2. 确认综合、实现、DRC和时序通过，记录Git提交号、bitstream和ELF的SHA256。
3. BSP必须使用本地lwip141库2.1，检查生成头文件TCP_WND=65535、PBUF_POOL_SIZE=512。
4. 在SDK选用同一构建输出的HDF、bitstream、ELF；禁止将新ELF与旧bitstream混用。
   bitstream通常位于`LeNet5.runs/impl_1/design_1_v2_wrapper.bit`，HDF位于界面导出时选择的目录，
   ELF位于SDK工作区应用工程的`Debug/PS_Ethernet.elf`。
   旧`build`目录已删除，构建记录中的哈希只描述之前的重建，验收时记录本次新产物哈希。
5. 上电，接JTAG、网线、串口；下载该bitstream，初始化PS并运行该ELF。
6. 查看串口启动日志，确认TCP服务10.4.162.19:6001，PC与板卡在同一局域网。
7. 运行以太网客户端，确认test_1、test_2、test_3依次分类为7、2、1。

## 2. 连续收发与统计

在PC目录执行，替换固件提交号，不要使用旧版本CSV作为本次数据：

```powershell
python test/delay_ethernet/delay_ethernet.py --uart COM4 --ip 10.4.162.19 --trials 100 --firmware-commit <下载固件的实际提交号>
python test/delay_ethernet/plot.py test/delay_ethernet/results/<生成目录>
```

- 三张不同尺寸图片各100帧，全部分类正确、无断连、超时或frame_error，axierr全部为0。
- 检查CSV含qmax/qfull/errmem/retry/desc/hold_max_us/axierr；qmax不得超过256。
- qfull/errmem/retry可以反映背压，不能把非零直接等同数据错误；须结合是否恢复、延迟尾部判断。
- 对pc_us按图片统计最小、中位、P95、最大值，保留原始CSV、run.json和图。
- 先确认run.json的固件提交号、下载产物身份与本次实现一致，再引用性能结论。
- 当前脚本对默认图片名检查已知类别，使用自定义图片时应另行提供并核对标签。

## 3. 异常与长期运行

- PC连接后只发送半个协议头再关闭，重新连接后正常图片应能处理。
- 发送非法RGB8标识、非法尺寸或超出声明长度的数据，连接应被拒绝/中止，不能死锁。
- 大图发送中途断开，再用新连接发送正常图片，检查旧pbuf回收及后续分类恢复。
- 连续运行至少1小时并记录帧数、错误数和运行时长；可增加trials后重复采集。
- 原始TCP不自动重连，预期异常连接测试与正常性能采集分开执行。
- AXI错误注入及FIFO边界此前有临时RTL仿真覆盖；板端未注入错误时不得标为已验收。
- 需要额外诊断时使用GPIO/ILA核对dma_fault和axierr，不能伪造故障覆盖。

## 4. 发布

全部验收完成后填写：构建提交号、Vivado/SDK版本、产物哈希、样本结果、帧数、
时长、恢复场景结果、性能统计及未解决问题。失败项必须修复并重新构建/复测。
只有用户确认通过后才创建新的稳定标签（例如v2.3，需确认未占用），不移动已有v2.2标签。
当前清理提交可作为候选版本，未确认前不得称为已通过板端稳定性验收。
如需推送远端，单独授权后推送提交和新标签。
