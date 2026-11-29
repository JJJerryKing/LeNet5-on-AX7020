/**
 * @file ethernet.h
 * @brief PS端TCP图片接收和DDR行环形缓冲接口。
 */

#ifndef ETHERNET_H
#define ETHERNET_H

#include "xil_types.h"
#include "xtime_l.h"

/**
 * @name 接收时间
 * @brief 首字节接收时间和最后一行发布时间。
 * @{
 */
extern XTime rx_start;
extern XTime rx_end;
/** @} */

/**
 * @name TCP接收诊断统计
 * @brief 统计值自系统启动后累计，供串口输出和调试器读取。
 * @{
 */
extern u32 pbuf_queue_full_cnt;
extern u32 pbuf_queue_max_cnt;
extern u32 refused_retry_cnt;
/** @} */

/**
 * @brief 初始化TCP监听端口和帧接收状态。
 * @return 0表示成功，-1表示初始化失败。
 */
int ethernet_init(void);

/**
 * @brief 返回参数头是否已经写入DDR并完成缓存刷新。
 * @return 非0表示当前帧可以启动PL。
 */
int ethernet_frame_config_ready(void);

/**
 * @brief 返回当前帧的全部源图行是否已经发布。
 * @return 非0表示网络帧接收完成。
 */
int ethernet_frame_rx_done(void);

/**
 * @brief 返回当前帧是否因网络、协议或PL计数异常而终止。
 * @return 非0表示主循环须复位PL并取消当前帧。
 */
int ethernet_frame_rx_error(void);

/**
 * @brief 返回已经发布给PL的源图行数。
 * @return 当前帧内从0开始单调递增的生产计数。
 */
u32 ethernet_produced_row(void);

/**
 * @brief 在调用tcp_fasttmr前统计其是否需要重投refused_data。
 */
void ethernet_note_fast_tmr(void);

/**
 * @brief 确认PL已启动、更新消费计数并继续处理保留的TCP数据。
 * @param pl_consumed_row 从状态GPIO读取的PL消费计数。
 * @details 参数头就绪前调用无效；首次合法调用允许接收层开始生产DDR行。
 */
void ethernet_service_rx(u32 pl_consumed_row);

/**
 * @brief 在PL异常复位完成后取消当前帧并释放接收状态。
 */
void ethernet_cancel_frame(void);

/**
 * @brief 向PC返回分类结果并释放当前帧状态。
 * @param result 0至9的分类编号。
 * @return 非0表示结果已提交给TCP发送队列。
 */
int ethernet_reply(u8 result);

#endif
