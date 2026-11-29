# SDK v2 网口接收缓存修复

`lwip141_rx_cache.patch` 保存 SDK 2017.4、`lwip141_v2_0` 网口驱动的修改：GEM DMA 接收完成后，在报文进入接收队列前，使接收数据对应的 CPU 缓存失效，避免协议栈读取旧报文内容。仅在 `IsCacheCoherent == 0` 时执行。

仓库保留 PS 应用源码和 BSP 配置；硬件导出文件、生成的 BSP 驱动、库文件和编译产物由工具重新生成。

## 重新生成工程后应用补丁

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
