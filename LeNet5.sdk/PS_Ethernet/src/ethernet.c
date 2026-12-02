/**
 * @file ethernet.c
 * @brief 通过lwIP接收RGB888图片并向PL提供pbuf零拷贝描述符。
 * @details GEM DMA已经把TCP数据写入DDR，本模块只复制12字节应用协议头；
 *          图片payload按pbuf链节点转换为{addr,len}并保持所有权，入队后立即
 *          扩大TCP接收窗口，PL完成读取后释放pbuf，不执行图片复制或应用层缓存刷新。
 * @note 底层GEM接收驱动必须在把pbuf交给lwIP前使DMA写入范围的CPU缓存失效。
 */

#include <string.h>
#include "lwip/tcp.h"
#include "lwip/tcp_impl.h"
#include "ethernet.h"

/**
 * @name 图片和网络参数
 * @brief 输入尺寸沿用预处理模块限制，应用协议头固定为12字节。
 * @{
 */
#define IMAGE_MIN_WIDTH   28U
#define IMAGE_MIN_HEIGHT  28U
#define IMAGE_MAX_WIDTH   1920U
#define IMAGE_MAX_HEIGHT  1080U
#define FRAME_HEADER_SIZE 12U
#define TCP_PORT          6001U
/** @} */

/**
 * @name 当前帧接收时间
 * @brief 供主循环统计首个TCP字节到最后一个图片字节进入FIFO的时间。
 * @{
 */
XTime rx_start;
XTime rx_end;
/** @} */

/**
 * @brief PL可读取的8字节小端描述符。
 */
struct rx_desc {
    u32 addr;
    u32 len;
};

/**
 * @brief PS独占的pbuf链所有权和入队时间。
 * @details 只在同一回调的末描述符槽位保存链头，不把CPU指针交给PL。
 */
struct rx_owner {
    struct pbuf *p;
    XTime queued_at;
};

/**
 * @name DDR描述符环与PS回收状态
 * @brief prod和cons为累计写入、回收索引，数组访问时才截取低位。
 * @{
 */
static struct tcp_pcb *client;
static volatile struct rx_desc desc_ring[RX_DESC_DEPTH]
    __attribute__((section(".rx_desc"), aligned(8)));
static struct rx_owner owners[RX_DESC_DEPTH];
static u32 prod;
static u32 cons;
static struct pbuf *refused_p;
static struct rx_stats stats;
/** @} */

/**
 * @name 当前帧协议和接收状态
 * @brief payload_left记录尚未进入描述符FIFO的图片有效字节数。
 * @{
 */
static u8 frame_header[FRAME_HEADER_SIZE];
static u16_t header_bytes;
static u32 frame_width;
static u32 frame_height;
static u32 payload_left;
static int config_ready;
static int rx_done;
static int rx_error;
/** @} */

/**
 * @brief 读取应用协议头中的32-bit小端整数。
 * @param data 字段最低地址字节指针。
 * @return 转换后的无符号32-bit整数。
 */
static u32 read_le32(const u8 *data)
{
    return (u32)data[0] | ((u32)data[1] << 8) |
           ((u32)data[2] << 16) | ((u32)data[3] << 24);
}

/**
 * @brief 统计一个pbuf链需要占用的描述符数量。
 * @param p pbuf链头。
 * @param skip 链首需要跳过的协议头字节数。
 * @param limit 本次最多纳入描述符的有效字节数。
 * @return 非空有效范围对应的pbuf链节点数量。
 * @details 本函数只读pbuf，用于在接收回调修改状态前完成FIFO容量检查。
 */
static u16_t count_required_desc(struct pbuf *p, u16_t skip, u32 limit)
{
    struct pbuf *q;
    u16_t offset;
    u16_t count;
    u16_t required = 0U;

    for (q = p; (q != NULL) && (limit != 0U); q = q->next) {
        offset = (skip < q->len) ? skip : q->len;
        skip -= offset;
        count = q->len - offset;
        if (count > limit)
            count = (u16_t)limit;
        if (count == 0U)
            continue;

        required++;
        limit -= count;
    }
    return required;
}

/**
 * @brief 释放描述符环中持有的全部pbuf链并清除累计索引。
 * @note 只有确认PL已复位或不存在在途读取时才能调用。
 */
static void clear_desc_ring(void)
{
    while (cons != prod) {
        if (owners[cons & (RX_DESC_DEPTH - 1U)].p != NULL)
            pbuf_free(owners[cons & (RX_DESC_DEPTH - 1U)].p);
        owners[cons & (RX_DESC_DEPTH - 1U)].p = NULL;
        cons++;
    }

    prod = 0U;
    cons = 0U;
    refused_p = NULL;
}

/**
 * @brief 清除当前帧状态。
 * @note 调用方必须保证PL不再访问FIFO中任何pbuf地址。
 */
static void reset_frame(void)
{
    clear_desc_ring();
    header_bytes = 0U;
    frame_width = 0U;
    frame_height = 0U;
    payload_left = 0U;
    config_ready = 0;
    rx_done = 0;
    rx_error = 0;
    memset(&stats, 0, sizeof(stats));
}

/**
 * @brief 校验并解析完整的应用协议头。
 * @return 0表示协议头合法，-1表示标识或尺寸不合法。
 */
static int parse_frame_header(void)
{
    if (memcmp(frame_header, "RGB8", 4U) != 0)
        return -1;

    frame_width = read_le32(frame_header + 4U);
    frame_height = read_le32(frame_header + 8U);
    if ((frame_width < IMAGE_MIN_WIDTH) ||
        (frame_width > IMAGE_MAX_WIDTH) ||
        (frame_height < IMAGE_MIN_HEIGHT) ||
        (frame_height > IMAGE_MAX_HEIGHT))
        return -1;

    payload_left = frame_width * frame_height * 3U;
    config_ready = 1; ///< 宽高和剩余长度建立完成后才允许主循环配置PL。
    return 0;
}

/**
 * @brief 将pbuf链中协议头之后的图片数据追加到描述符FIFO。
 * @param p 当前接收回调交付的pbuf链头。
 * @param skip 链首已经由PS处理的协议头字节数。
 * @return 0表示成功，-1表示本次数据超过当前帧声明的图片长度。
 * @details 调用前已经完成容量检查，因此本函数不会因FIFO空间不足而部分入队；
 *          成功入队后归还TCP接收窗口，pbuf所有权保留至PL读取完成。
 */
static int enqueue_pbuf(struct pbuf *p, u16_t skip)
{
    struct pbuf *q;
    u16_t offset;
    u16_t count;
    u32 data_bytes = p->tot_len - skip;

    if (data_bytes > payload_left)
        return -1;
    if (data_bytes == 0U) {
        tcp_recved(client, p->tot_len);
        pbuf_free(p); ///< 仅包含协议头的pbuf不需要等待PL。
        return 0;
    }

    for (q = p; (q != NULL) && (data_bytes != 0U); q = q->next) {
        offset = (skip < q->len) ? skip : q->len;
        skip -= offset;
        count = q->len - offset;
        if (count > data_bytes)
            count = (u16_t)data_bytes;
        if (count == 0U)
            continue;

        desc_ring[prod & (RX_DESC_DEPTH - 1U)].addr =
            (u32)(UINTPTR)((u8 *)q->payload + offset);
        desc_ring[prod & (RX_DESC_DEPTH - 1U)].len = count;
        owners[prod & (RX_DESC_DEPTH - 1U)].p = NULL;
        prod++;
        data_bytes -= count;
        payload_left -= count;
    }

    owners[(prod - 1U) & (RX_DESC_DEPTH - 1U)].p = p;
    XTime_GetTime(&owners[(prod - 1U) & (RX_DESC_DEPTH - 1U)].queued_at);
    if (prod - cons > stats.queue_max)
        stats.queue_max = prod - cons;
    tcp_recved(client, p->tot_len); ///< 数据已由FIFO接管，归还TCP窗口而不释放pbuf。
    if (payload_left == 0U) {
        XTime_GetTime(&rx_end);
        rx_done = 1; ///< 最后一个图片字节已进入FIFO，不代表PL已经处理完成。
    }
    return 0;
}

/**
 * @brief 释放当前回调pbuf并中止TCP连接。
 * @details 已进入FIFO的旧pbuf继续保持，等待主循环复位PL后统一释放。
 */
static void reject_pbuf(struct pbuf *p)
{
    struct tcp_pcb *pcb = client;

    pbuf_free(p);
    client = NULL;
    refused_p = NULL;
    if (config_ready || (prod != cons))
        rx_error = 1; ///< 锁定描述符所有权，禁止新连接覆盖PL可能仍在读取的内存。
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
    refused_p = NULL;
    if (config_ready || (prod != cons))
        rx_error = 1;
    else
        reset_frame();
}

/**
 * @brief 接收TCP数据并将图片payload转换为pbuf描述符。
 * @param arg 未使用的回调参数。
 * @param pcb 当前TCP连接。
 * @param p 新到达的pbuf链；NULL表示远端关闭连接。
 * @param err lwIP接收状态。
 * @return ERR_OK表示数据已接管，ERR_MEM表示FIFO暂满，ERR_ABRT表示连接已中止。
 */
static err_t recv_callback(void *arg, struct tcp_pcb *pcb,
                           struct pbuf *p, err_t err)
{
    u16_t header_left;
    u16_t skip = 0U;
    u16_t required;

    (void)arg;
    if (p == NULL) {
        tcp_recv(pcb, NULL);
        tcp_err(pcb, NULL);
        client = NULL;
        refused_p = NULL;
        if (config_ready || (prod != cons))
            rx_error = 1;
        else
            reset_frame();
        if (tcp_close(pcb) != ERR_OK) {
            tcp_abort(pcb);
            return ERR_ABRT;
        }
        return ERR_OK;
    }

    if ((err != ERR_OK) || rx_done || rx_error) {
        reject_pbuf(p);
        return ERR_ABRT;
    }

    if (p == refused_p)
        stats.refused_retry++; ///< 每次实际重新投递均计数，包含再次返回ERR_MEM。

    header_left = (header_bytes < FRAME_HEADER_SIZE) ?
                  (FRAME_HEADER_SIZE - header_bytes) : 0U;
    required = count_required_desc(
        p, header_left, config_ready ? payload_left : 0xFFFFFFFFU);
    if (required > RX_DESC_DEPTH) {
        reject_pbuf(p); ///< 单次链本身超过环容量，拒绝永久无法成功的重试。
        return ERR_ABRT;
    }
    if (required > RX_DESC_DEPTH - (prod - cons)) {
        if (p != refused_p)
            stats.queue_full++;
        stats.err_mem++;
        refused_p = p;
        return ERR_MEM; ///< 不修改帧状态或pbuf，保证重试可以完整重新执行。
    }
    refused_p = NULL;

    if (header_bytes == 0U)
        XTime_GetTime(&rx_start);

    if (header_left != 0U) {
        skip = (header_left < p->tot_len) ? header_left : p->tot_len;
        if (pbuf_copy_partial(p, frame_header + header_bytes,
                              skip, 0U) != skip) {
            reject_pbuf(p);
            return ERR_ABRT;
        }
        header_bytes += skip;
        if ((header_bytes == FRAME_HEADER_SIZE) &&
            (parse_frame_header() != 0)) {
            reject_pbuf(p);
            return ERR_ABRT;
        }
    }

    if (!config_ready) {
        tcp_recved(client, p->tot_len);
        pbuf_free(p); ///< 协议头尚未收齐，本pbuf没有PL需要读取的数据。
        return ERR_OK;
    }

    if (enqueue_pbuf(p, skip) != 0) {
        reject_pbuf(p);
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
 * @return 0表示初始化成功，-1表示PCB创建、绑定或监听失败。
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
 * @brief 返回应用协议头是否已经解析完成。
 * @return 非0表示帧宽高有效。
 */
int ethernet_frame_config_ready(void)
{
    return config_ready;
}

/**
 * @brief 返回全部图片字节是否已经进入描述符FIFO。
 * @return 非0表示网络接收完成。
 */
int ethernet_frame_rx_done(void)
{
    return rx_done;
}

/**
 * @brief 返回当前帧是否发生错误。
 * @return 非0表示主循环须复位PL并取消当前帧。
 */
int ethernet_frame_rx_error(void)
{
    return rx_error;
}

/**
 * @brief 返回协议头解析得到的源图宽度。
 * @return 当前帧像素宽度。
 */
u32 ethernet_frame_width(void)
{
    return frame_width;
}

/**
 * @brief 返回协议头解析得到的源图高度。
 * @return 当前帧像素高度。
 */
u32 ethernet_frame_height(void)
{
    return frame_height;
}

/**
 * @brief 返回DDR环生产索引，由主循环执行屏障后批量发布。
 */
u32 ethernet_desc_prod(void)
{
    return prod;
}

/**
 * @brief 返回PS独占的当前帧统计。
 */
const struct rx_stats *ethernet_rx_stats(void)
{
    return &stats;
}

/**
 * @brief 根据PL累计完成索引批量回收描述符，并重试已拒收的pbuf链。
 * @param pl_completed_desc PL返回的当前帧完成描述符数量。
 */
void ethernet_service_rx(u32 pl_completed_desc)
{
    XTime now;

    if (rx_error)
        return;
    if (pl_completed_desc - cons > prod - cons) {
        rx_error = 1; ///< 拒绝回退或越过生产进度的完成索引。
        return;
    }

    if (cons != pl_completed_desc)
        XTime_GetTime(&now);
    while (cons != pl_completed_desc) {
        if (owners[cons & (RX_DESC_DEPTH - 1U)].p != NULL) {
            if (now - owners[cons & (RX_DESC_DEPTH - 1U)].queued_at >
                stats.pbuf_hold_max)
                stats.pbuf_hold_max =
                    now - owners[cons & (RX_DESC_DEPTH - 1U)].queued_at;
            pbuf_free(owners[cons & (RX_DESC_DEPTH - 1U)].p);
            owners[cons & (RX_DESC_DEPTH - 1U)].p = NULL;
        }
        cons++;
    }

    if ((client != NULL) && (client->refused_data != NULL) &&
        (count_required_desc(client->refused_data,
            (header_bytes < FRAME_HEADER_SIZE) ?
            FRAME_HEADER_SIZE - header_bytes : 0U,
            config_ready ? payload_left : 0xFFFFFFFFU) <=
         RX_DESC_DEPTH - (prod - cons)))
        tcp_process_refused_data(client); ///< 空间足够立即重试，避免等待定时器。
}

/**
 * @brief 返回网络接收和描述符回收是否均已完成。
 * @return 非0表示没有任何pbuf仍由当前帧持有。
 */
int ethernet_frame_drained(void)
{
    return rx_done && (cons == prod);
}

/**
 * @brief 在PL停止访问DDR后取消异常帧。
 */
void ethernet_cancel_frame(void)
{
    struct tcp_pcb *pcb = client;

    client = NULL;
    if (pcb != NULL)
        tcp_abort(pcb);
    reset_frame(); ///< 调用方已复位PL，此时可以安全释放所有残留pbuf。
}

/**
 * @brief 向PC返回分类编号，保留当前帧状态供主循环打印统计。
 * @param result 0至9的分类编号。
 * @return 非0表示结果已经提交给TCP发送队列。
 */
int ethernet_reply(u8 result)
{
    if ((client == NULL) || rx_error || !ethernet_frame_drained())
        return 0;
    if (tcp_write(client, &result, 1U, TCP_WRITE_FLAG_COPY) != ERR_OK)
        return 0;

    tcp_output(client);
    return 1;
}

/**
 * @brief 回复、统计输出和PL复位完成后开放下一帧。
 */
void ethernet_finish_frame(void)
{
    reset_frame();
}
