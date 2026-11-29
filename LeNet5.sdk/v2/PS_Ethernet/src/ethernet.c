/**
 * @file ethernet.c
 * @brief 通过lwIP接收RGB888图片，并按源图行写入DDR环形缓冲。
 * @details 参数头写入固定DDR地址；完整源图行写入D-Cache槽并刷新缓存，
 *          主循环读取生产计数后通过GPIO发布给PL。
 */

#include <string.h>
#include "lwip/tcp.h"
#include "xil_cache.h"
#include "xil_io.h"
#include "ethernet.h"

/**
 * @name DDR环形行缓冲参数
 * @brief 地址、槽跨度和环深须与PL端preprocessing_v2保持一致。
 * @{
 */
#define IMAGE_DDR_BASE   0x10000000U
#define IMAGE_HDR_SIZE   16U
#define D_CACHE_BASE     0x10001000U
#define ROW_SLOT_STRIDE  5760U
#define ROW_RING_DEPTH   8U
/** @} */

/**
 * @name 图片和网络参数
 * @brief 输入尺寸沿用预处理模块限制，TCP协议头固定为12字节。
 * @{
 */
#define IMAGE_MIN_WIDTH  28U
#define IMAGE_MIN_HEIGHT 28U
#define IMAGE_MAX_WIDTH  1920U
#define IMAGE_MAX_HEIGHT 1080U
#define TCP_PORT         6001U
/** @} */

/**
 * @name TCP pbuf队列参数
 * @brief 队列深度覆盖一个65535字节TCP接收窗口中的全部MSS数据段。
 * @{
 */
#define PBUF_QUEUE_DEPTH 64U
/** @} */

/**
 * @name 接收时间
 * @brief 供主循环统计首字节到最后一行发布的接收时间。
 * @{
 */
XTime rx_start;
XTime rx_end;
/** @} */

/**
 * @name TCP接收诊断统计
 * @brief 统计值自系统启动后累计，用于定位pbuf队列和refused_data等待。
 * @{
 */
u32 pbuf_queue_full_cnt;
u32 pbuf_queue_max_cnt;
u32 refused_retry_cnt;
/** @} */

/**
 * @name TCP连接和待处理数据
 * @brief pbuf_queue保存回调交付的数据链，pbuf_offset记录队首已处理字节。
 * @{
 */
static struct tcp_pcb *client;
static struct pbuf *pbuf_queue[PBUF_QUEUE_DEPTH];
static u8 pbuf_rd_idx;
static u8 pbuf_wr_idx;
static u8 pbuf_count;
static u16_t pbuf_offset;
/** @} */

/**
 * @name 图片参数和行组装状态
 * @brief header保存PC协议头，row_offset记录当前生产槽已经写入的字节数。
 * @{
 */
static u8 header[12];
static u16_t header_bytes;
static u32 src_width;
static u32 src_height;
static u32 row_bytes;
static u32 row_offset;
/** @} */

/**
 * @name 环形缓冲计数和帧状态
 * @brief produced_row由本模块递增，consumed_row由主循环从PL状态GPIO更新。
 * @{
 */
static u32 produced_row;
static u32 consumed_row;
static int config_ready;
static int row_enabled;
static int rx_done;
static int rx_error;
/** @} */

/**
 * @brief 读取协议头中的32-bit小端整数。
 * @param data 字段最低地址字节指针。
 * @return 转换后的无符号32-bit整数。
 */
static u32 read_le32(const u8 *data)
{
    return (u32)data[0] | ((u32)data[1] << 8) |
           ((u32)data[2] << 16) | ((u32)data[3] << 24);
}

/**
 * @brief 释放队列中全部pbuf并复位队列读写状态。
 */
static void clear_pbuf_queue(void)
{
    while (pbuf_count != 0U) {
        pbuf_free(pbuf_queue[pbuf_rd_idx]); ///< 仅释放已经由接收回调交付本模块的数据链。
        pbuf_queue[pbuf_rd_idx] = NULL;
        pbuf_rd_idx = (pbuf_rd_idx + 1U) % PBUF_QUEUE_DEPTH;
        pbuf_count--;
    }

    pbuf_rd_idx = 0U;
    pbuf_wr_idx = 0U;
    pbuf_count = 0U;
    pbuf_offset = 0U;
}

/**
 * @brief 清除当前帧状态并释放接收队列持有的全部pbuf。
 */
static void reset_frame(void)
{
    clear_pbuf_queue();
    header_bytes = 0U;
    src_width = 0U;
    src_height = 0U;
    row_bytes = 0U;
    row_offset = 0U;
    produced_row = 0U;
    consumed_row = 0U;
    config_ready = 0;
    row_enabled = 0;
    rx_done = 0;
    rx_error = 0;
}

/**
 * @brief 释放待处理数据并锁定异常帧的DDR槽所有权。
 * @details produced_row和consumed_row保持不变，主循环复位PL后显式取消本帧。
 */
static void latch_rx_error(void)
{
    clear_pbuf_queue();
    rx_error = 1; ///< 异常帧保持锁定，防止新连接覆盖PL仍可能占用的槽。
}

/**
 * @brief 释放已经完全处理的队首pbuf并推进读指针。
 */
static void release_head_pbuf(void)
{
    pbuf_free(pbuf_queue[pbuf_rd_idx]);
    pbuf_queue[pbuf_rd_idx] = NULL;
    pbuf_rd_idx = (pbuf_rd_idx + 1U) % PBUF_QUEUE_DEPTH;
    pbuf_count--; ///< 完整处理后才释放队首，保证未确认数据始终可继续读取。
    pbuf_offset = 0U;
}

/**
 * @brief 处理已经排队且当前环形缓冲能够容纳的TCP字节。
 * @return 0表示处理完成或因环满暂停，-1表示协议或pbuf复制错误。
 */
static int process_rx(void)
{
    struct pbuf *p;
    u16_t remaining;
    u16_t count;
    u32 slot_addr;

    while (pbuf_count != 0U) {
        p = pbuf_queue[pbuf_rd_idx];

        while (pbuf_offset < p->tot_len) {
            remaining = p->tot_len - pbuf_offset;

            if (header_bytes < sizeof(header)) {
                count = sizeof(header) - header_bytes;
                if (count > remaining)
                    count = remaining;
                if (pbuf_copy_partial(p, header + header_bytes,
                                      count, pbuf_offset) != count)
                    return -1;

                header_bytes += count;
                pbuf_offset += count;
                tcp_recved(client, count);
                if (header_bytes != sizeof(header))
                    continue;

                src_width = read_le32(header + 4U);
                src_height = read_le32(header + 8U);
                if ((memcmp(header, "RGB8", 4U) != 0) ||
                    (src_width < IMAGE_MIN_WIDTH) ||
                    (src_width > IMAGE_MAX_WIDTH) ||
                    (src_height < IMAGE_MIN_HEIGHT) ||
                    (src_height > IMAGE_MAX_HEIGHT))
                    return -1;

                row_bytes = src_width * 3U;
                Xil_Out32(IMAGE_DDR_BASE, src_width);
                Xil_Out32(IMAGE_DDR_BASE + 4U, src_height);
                Xil_Out32(IMAGE_DDR_BASE + 8U, 0U);
                Xil_Out32(IMAGE_DDR_BASE + 12U, 0U);
                Xil_DCacheFlushRange(IMAGE_DDR_BASE, IMAGE_HDR_SIZE);
                dmb();
                config_ready = 1; ///< 参数头对PL可见后才允许主循环启动本帧。
                return 0; ///< 保留队列中的像素数据，等待PL完成帧启动握手。
            }

            if (!row_enabled)
                return 0; ///< 主循环确认PL启动前，只保留像素数据而不生产DDR行。
            if (rx_done)
                return -1;
            if ((produced_row - consumed_row) >= ROW_RING_DEPTH)
                return 0; ///< 环满时保留未处理pbuf，等待PL释放行槽。

            count = row_bytes - row_offset;
            if (count > remaining)
                count = remaining;
            slot_addr = D_CACHE_BASE +
                        (produced_row % ROW_RING_DEPTH) * ROW_SLOT_STRIDE;
            if (pbuf_copy_partial(p,
                                  (void *)(UINTPTR)(slot_addr + row_offset),
                                  count, pbuf_offset) != count)
                return -1;

            pbuf_offset += count;
            row_offset += count;
            tcp_recved(client, count);
            if (row_offset != row_bytes)
                continue;

            Xil_DCacheFlushRange(slot_addr, row_bytes);
            dmb();
            produced_row++; ///< 行数据对PL可见后再发布新的生产计数。
            row_offset = 0U;
            if (produced_row == src_height) {
                if (pbuf_offset != p->tot_len)
                    return -1;
                XTime_GetTime(&rx_end);
                rx_done = 1; ///< 最后一行已经发布，等待分类结果后再复位帧状态。
                break;
            }
        }

        release_head_pbuf();
    }
    return 0;
}

/**
 * @brief 复位帧状态并中止当前TCP连接。
 */
static void abort_client(void)
{
    struct tcp_pcb *pcb = client;

    client = NULL;
    if (config_ready)
        latch_rx_error();
    else
        reset_frame();
    if (pcb != NULL)
        tcp_abort(pcb);
}

/**
 * @brief 处理lwIP报告的异步连接错误。
 * @param arg 未使用的回调参数。
 * @param err lwIP错误码。
 */
static void recv_error(void *arg, err_t err)
{
    (void)arg;
    (void)err;
    client = NULL;
    if (config_ready)
        latch_rx_error();
    else
        reset_frame();
}

/**
 * @brief 接收TCP数据并推进DDR行生产者。
 * @param arg 未使用的回调参数。
 * @param pcb 当前TCP连接。
 * @param p 新到达的pbuf；NULL表示远端关闭连接。
 * @param err lwIP接收状态。
 * @return ERR_OK表示数据已由本模块持有，ERR_ABRT表示连接已中止。
 */
static err_t recv_callback(void *arg, struct tcp_pcb *pcb,
                           struct pbuf *p, err_t err)
{
    (void)arg;
    if (p == NULL) {
        tcp_recv(pcb, NULL);
        tcp_err(pcb, NULL);
        client = NULL;
        if (config_ready)
            latch_rx_error();
        else
            reset_frame(); ///< 帧间正常断开没有PL槽所有权，可直接开放新连接。
        if (tcp_close(pcb) != ERR_OK) {
            tcp_abort(pcb);
            return ERR_ABRT;
        }
        return ERR_OK;
    }
    if ((err != ERR_OK) || rx_done || rx_error) {
        pbuf_free(p);
        abort_client();
        return ERR_ABRT;
    }
    if (pbuf_count == PBUF_QUEUE_DEPTH) {
        pbuf_queue_full_cnt++; ///< 记录因应用队列满而返回ERR_MEM的次数。
        return ERR_MEM; ///< 队列满时不释放pbuf，由lwIP持有并在窗口可用后重投。
    }

    if ((header_bytes == 0U) && (pbuf_count == 0U))
        XTime_GetTime(&rx_start);
    pbuf_queue[pbuf_wr_idx] = p; ///< 返回ERR_OK后由本模块持有该pbuf链。
    pbuf_wr_idx = (pbuf_wr_idx + 1U) % PBUF_QUEUE_DEPTH;
    pbuf_count++;
    if (pbuf_count > pbuf_queue_max_cnt)
        pbuf_queue_max_cnt = pbuf_count; ///< 保存系统启动以来的队列最高占用量。
    if (process_rx() != 0) {
        abort_client();
        return ERR_ABRT;
    }
    return ERR_OK;
}

/**
 * @brief 接受一个新的图片发送连接。
 * @param arg 未使用的回调参数。
 * @param pcb 新建立的TCP连接。
 * @param err lwIP连接状态。
 * @return ERR_OK表示连接已接管，ERR_ABRT表示连接被拒绝。
 */
static err_t accept_callback(void *arg, struct tcp_pcb *pcb, err_t err)
{
    (void)arg;
    if ((err != ERR_OK) || (client != NULL) || rx_error) {
        tcp_abort(pcb);
        return ERR_ABRT;
    }

    reset_frame();
    client = pcb;
    tcp_recv(pcb, recv_callback);
    tcp_err(pcb, recv_error);
    return ERR_OK;
}

/**
 * @brief 创建并监听图片接收TCP端口。
 * @return 0表示初始化成功，-1表示PCB创建或监听失败。
 */
int ethernet_init(void)
{
    struct tcp_pcb *pcb = tcp_new();
    struct tcp_pcb *listener;

    if (pcb == NULL)
        return -1;
    if (tcp_bind(pcb, IP_ADDR_ANY, TCP_PORT) != ERR_OK) {
        tcp_abort(pcb);
        return -1;
    }
    listener = tcp_listen(pcb);
    if (listener == NULL) {
        tcp_abort(pcb);
        return -1;
    }
    tcp_accept(listener, accept_callback);
    reset_frame();
    return 0;
}

/**
 * @brief 返回参数头是否已经写入DDR并完成缓存刷新。
 * @return 非0表示主循环可以启动PL处理当前帧。
 */
int ethernet_frame_config_ready(void)
{
    return config_ready;
}

/**
 * @brief 返回当前图片的全部源图行是否已经发布。
 * @return 非0表示网络帧接收完成。
 */
int ethernet_frame_rx_done(void)
{
    return rx_done;
}

/**
 * @brief 返回当前帧是否因网络、协议或PL计数异常而终止。
 * @return 非0表示主循环须先复位PL，再取消当前帧。
 */
int ethernet_frame_rx_error(void)
{
    return rx_error;
}

/**
 * @brief 返回当前帧已经发布给PL的源图行数。
 * @return 从0开始单调递增的生产计数。
 */
u32 ethernet_produced_row(void)
{
    return produced_row;
}

/**
 * @brief 在调用tcp_fasttmr前统计其是否需要重投refused_data。
 * @details 本函数只采集状态，不调用lwIP内部重投接口，也不改变TCP行为。
 */
void ethernet_note_fast_tmr(void)
{
    if ((client != NULL) && (client->refused_data != NULL))
        refused_retry_cnt++; ///< 每个实际等待快速定时器的周期计数一次。
}

/**
 * @brief 确认PL已启动、更新消费计数并继续处理保留数据。
 * @param pl_consumed_row 从状态GPIO读取的PL消费计数。
 * @details 参数头就绪前调用无效；首次合法调用允许接收层开始生产DDR行。
 */
void ethernet_service_rx(u32 pl_consumed_row)
{
    if (rx_error || !config_ready)
        return;
    if ((pl_consumed_row < consumed_row) ||
        (pl_consumed_row > produced_row)) {
        abort_client();
        return;
    }

    consumed_row = pl_consumed_row;
    row_enabled = 1; ///< 首次合法服务调用表示PL帧启动握手已经完成。
    if ((client != NULL) && (pbuf_count != 0U) && !rx_done &&
        (process_rx() != 0))
        abort_client();
}

/**
 * @brief 在主循环完成PL异常复位后取消当前帧。
 * @details 活动连接随异常帧中止，避免残留TCP字节被解释为下一帧。
 */
void ethernet_cancel_frame(void)
{
    struct tcp_pcb *pcb = client;

    client = NULL;
    if (pcb != NULL)
        tcp_abort(pcb);
    reset_frame(); ///< PL已复位后才能清零计数并重新开放DDR行槽。
}

/**
 * @brief 向PC返回分类编号，并在发送成功后释放当前帧状态。
 * @param result 0至9的分类编号。
 * @return 非0表示结果已提交给TCP发送队列。
 */
int ethernet_reply(u8 result)
{
    if ((client == NULL) || !rx_done || rx_error)
        return 0;
    if (tcp_write(client, &result, 1U, TCP_WRITE_FLAG_COPY) != ERR_OK)
        return 0;
    tcp_output(client);
    reset_frame(); ///< 结果提交后将生产计数清零，开始下一帧前等待PL同步清零。
    return 1;
}
