/**
 * @file ethernet.h
 * @brief PS端TCP图片接收和pbuf零拷贝描述符接口。
 */

#ifndef ETHERNET_H
#define ETHERNET_H

#include "xil_types.h"
#include "xtime_l.h"

/**
 * @name DDR描述符环参数
 * @brief 与PL和链接脚本一致，整个1MiB段专用于非缓存描述符。
 * @{
 */
#define RX_DESC_DEPTH 256U
#define RX_DESC_BASE  0x3FF00000U
/** @} */

/**
 * @brief 当前帧PS接收统计。
 * @details queue_full统计首次容量不足拒收，err_mem统计所有失败尝试；
 *          pbuf_hold_max为链入队到实际释放的最长计时器tick数。
 */
struct rx_stats {
    u32 queue_max;
    u32 queue_full;
    u32 err_mem;
    u32 refused_retry;
    XTime pbuf_hold_max;
};

/**
 * @name 当前帧接收时间
 * @brief rx_start记录首个TCP数据到达时间，rx_end记录最后一个图片字节入队时间。
 * @{
 */
extern XTime rx_start;
extern XTime rx_end;
/** @} */

/**
 * @brief 初始化TCP监听端口和帧接收状态。
 * @return 0表示成功，-1表示PCB创建、绑定或监听失败。
 */
int ethernet_init(void);

/**
 * @brief 返回当前帧的协议头是否已经解析完成。
 * @return 非0表示宽高有效，可以向PL提交帧配置。
 */
int ethernet_frame_config_ready(void);

/**
 * @brief 返回当前帧的全部图片字节是否已经进入描述符FIFO。
 * @return 非0表示网络帧接收完成，但可能仍有描述符等待PL读取。
 */
int ethernet_frame_rx_done(void);

/**
 * @brief 返回当前帧是否发生网络、协议或描述符完成计数异常。
 * @return 非0表示主循环须停止并排空AXI、复位PL后调用ethernet_cancel_frame。
 */
int ethernet_frame_rx_error(void);

/**
 * @brief 返回当前帧源图宽度。
 * @return 协议头解析得到的像素宽度。
 */
u32 ethernet_frame_width(void);

/**
 * @brief 返回当前帧源图高度。
 * @return 协议头解析得到的像素高度。
 */
u32 ethernet_frame_height(void);

/**
 * @brief 返回已完整写入DDR的累计描述符数量，也是每帧描述符数量。
 */
u32 ethernet_desc_prod(void);

/**
 * @brief 返回当前帧统计，完成打印后才能清除帧状态。
 */
const struct rx_stats *ethernet_rx_stats(void);

/**
 * @brief 根据PL完成计数释放已经消费的队首描述符。
 * @param pl_completed_desc 从状态GPIO读取的PL描述符完成计数。
 * @details 支持完成索引一次前进多个；链末描述符完成后才释放整条pbuf链。
 */
void ethernet_service_rx(u32 pl_completed_desc);

/**
 * @brief 返回当前帧是否已经接收完成且所有描述符均已释放。
 * @return 非0表示网络输入和pbuf所有权均已处理完成。
 */
int ethernet_frame_drained(void);

/**
 * @brief 在PL复位完成后取消当前帧并释放所有残留pbuf。
 */
void ethernet_cancel_frame(void);

/**
 * @brief 向PC返回分类编号，成功后由主循环打印统计并清除帧状态。
 * @param result 0至9的分类编号。
 * @return 非0表示结果已经提交给TCP发送队列。
 */
int ethernet_reply(u8 result);

/**
 * @brief 正常帧回复和统计输出结束后清除状态，不关闭TCP连接。
 * @note 调用前必须已经回收全部pbuf并复位PL。
 */
void ethernet_finish_frame(void);

#endif
