# 当前lwIP缓存修复来源

本地库唯一来源为仓库根目录`sw_repo/sw_services/lwip141_v2_1`。
库版本2.1基于SDK 2017.4的移植层，协议栈仍为lwIP 1.4.1。

BSP重新生成前，在SDK Repositories注册`sw_repo`，选择lwip141版本2.1。
当前system.mss保留TCP窗口65535、pbuf池512；不要只修改生成目录中的lwipopts.h。

GEM DMA接收完成后，本地驱动在把pbuf交给lwIP之前对接收数据范围执行必要的缓存失效，
仅在非一致性路径启用。零拷贝取消的是应用层payload复制和刷新，不是底层DMA缓存维护。
旧版手工补丁已移入Git历史，无需重复对生成的BSP应用补丁。
