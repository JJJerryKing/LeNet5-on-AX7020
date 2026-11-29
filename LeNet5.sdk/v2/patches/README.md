# SDK v2 网口接收缓存修复

`lwip141_rx_cache.patch` 保存 SDK 2017.4、`lwip141_v2_0` 网口驱动的修改：GEM DMA 接收完成后，在报文进入接收队列前，使接收数据对应的 CPU 缓存失效，避免协议栈读取旧报文内容。仅在 `IsCacheCoherent == 0` 时执行。

仓库保留 PS 应用源码和 BSP 配置；硬件导出文件、生成的 BSP 驱动、库文件和编译产物由工具重新生成。

## v2.1：使用项目本地库

项目已将修复保存在根目录`sw_repo/sw_services/lwip141_v2_1`中。此库基于SDK 2017.4的`lwip141_v2_0`，库版本标记为2.1，底层lwIP协议栈仍为1.4.1。

1. 在SDK的 **Xilinx → Repositories** 中添加项目根目录下`sw_repo`的绝对路径；换电脑或新建工作区时重新注册。
2. 在 **Board Support Package Settings** 中选择`lwip141`版本 **2.1**，确认`tcp_wnd=65535`及其他网络参数，再生成BSP。
3. 确认生成的`libsrc/lwip141_v2_1/src/contrib/ports/xilinx/netif/xemacpsif_dma.c`在`pbuf_realloc(p, rx_bytes)`后、入接收队列前包含缓存失效代码，重新编译BSP和应用。

后续驱动修复应维护在`sw_repo`源库中。BSP设置仍通过设置界面保存到`system.mss`，不要只改生成目录。旧补丁保留用于原版2.0库，不能直接用于路径已改成2.1的生成文件。

## 旧版2.0：重新生成工程后应用补丁

1. 在 Vivado 2017.4 中以 `design_1_v2_wrapper` 为顶层生成并导出硬件。
2. 使用独立的 SDK 工作区导入 `LeNet5.sdk/v2/PS_Ethernet` 和 `LeNet5.sdk/v2/PS_Ethernet_bsp`，并关联导出的硬件平台。BSP 当前引用的硬件工程名为 `design_1_v2_wrapper_hw_platform_0`。旧版工程与 v2 的 SDK 项目名称相同，需要分别使用工作区。
3. 生成 BSP 源码后，在仓库根目录检查并应用补丁：

   ```powershell
   git apply --check LeNet5.sdk/v2/patches/lwip141_rx_cache.patch
   git apply LeNet5.sdk/v2/patches/lwip141_rx_cache.patch
   ```

4. 重新编译 BSP 和 PS 应用，再下载新的 ELF。重新生成 BSP 源码后，需要再次检查补丁是否仍然存在。

如果正向检查失败，可检查驱动是否已经包含补丁：

```powershell
git apply --reverse --check LeNet5.sdk/v2/patches/lwip141_rx_cache.patch
```

反向检查成功表示补丁已经存在，无需重复应用。两种检查均失败时，应核对生成的驱动版本和对应代码，避免强行套用。
