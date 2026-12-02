/******************************************************************************
*
* Copyright (C) 2009 - 2014 Xilinx, Inc.  All rights reserved.
*
* Permission is hereby granted, free of charge, to any person obtaining a copy
* of this software and associated documentation files (the "Software"), to deal
* in the Software without restriction, including without limitation the rights
* to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
* copies of the Software, and to permit persons to whom the Software is
* furnished to do so, subject to the following conditions:
*
* The above copyright notice and this permission notice shall be included in
* all copies or substantial portions of the Software.
*
* Use of the Software is limited solely to applications:
* (a) running on a Xilinx device, or
* (b) that interact with a Xilinx device through a bus or interconnect.
*
* THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
* IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
* FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL
* XILINX BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN
* ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION
* WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.
*
* Except as contained in this notice, the name of Xilinx shall not be used in
* advertising or otherwise to promote the sale, use or other dealings in this
* Software without prior written authorization from Xilinx.
*
******************************************************************************/

/**
 * @file main.c
 * @brief PS端TCP零拷贝描述符接收和PL推理调度。
 * @details PS通过双通道AXI GPIO提交帧配置和DDR环生产索引，
 *          PL自主消费描述符并返回累计完成索引；PS仅在完成计数
 *          前进后释放pbuf，分类结果仍使用原有ready/valid和中断确认。
 */

#include "xparameters.h"
#include "xparameters_ps.h"
#include "xgpio.h"
#include "xscugic.h"
#include "xil_io.h"
#include "xil_mmu.h"
#include "sleep.h"
#include "lwip/init.h"
#include "lwip/tcp.h"
#include "netif/xadapter.h"
#include "platform.h"
#include "platform_config.h"
#include "xil_printf.h"
#include "ethernet.h"

/**
 * @name AXI GPIO通道
 * @brief 控制GPIO由PS写入，状态GPIO由PS读取；定义须与Block Design一致。
 * @{
 */
#define CTRL_ADDR_CHANNEL    1U
#define CTRL_LEN_CHANNEL     2U
#define STATUS_FLAG_CHANNEL  1U
#define STATUS_DESC_CHANNEL  2U
/** @} */

/**
 * @name AXI错误统计寄存器
 * @brief 与update_desc_ring.tcl分配的诊断GPIO地址一致，Channel 1为只读计数。
 * @{
 */
#define AXI_ERR_BASE          0x41220000U
/** @} */

/**
 * @name PS到PL复用输入位域
 * @brief 配置时Channel 1保存宽度、Channel 2低29位保存高度；
 *        流处理时Channel 1保存生产索引、Channel 2的bit28请求停止，
 *        高3位依次为输入valid、PL复位释放和分类结果ready。
 * @{
 */
#define INPUT_LEN_MASK       0x1FFFFFFFU
#define INPUT_VALID_MASK     0x20000000U
#define PL_RESET_N_MASK      0x40000000U
#define RESULT_READY_MASK    0x80000000U
#define DMA_STOP_MASK        0x10000000U
/** @} */

/**
 * @name PL到PS状态位域
 * @brief 状态Channel 1的bit[9:0]、10、11分别为分类结果、输入ready和结果valid。
 * @{
 */
#define RESULT_MASK          0x3FFU
#define INPUT_READY_MASK     0x400U
#define RESULT_VALID_MASK    0x800U
#define DMA_IDLE_MASK        0x1000U
#define DMA_FAULT_MASK       0x2000U
/** @} */

/**
 * @brief PS应用状态。
 * @details 配置握手后只批量发布生产索引，故障恢复先停止并排空AXI命令。
 */
enum app_state {
    WAIT_HEADER,
    SEND_CONFIG,
    CONFIG_ACK,
    STREAM_FRAME,
    WAIT_RESULT,
    RESULT_ACK,
    RECOVER_FRAME
};

/**
 * @name lwIP裸机定时器接口
 * @brief 定时标志由Xilinx平台中断维护，主循环调用lwIP定时处理函数。
 * @{
 */
void tcp_fasttmr(void);
void tcp_slowtmr(void);
extern volatile int TcpFastTmrFlag;
extern volatile int TcpSlowTmrFlag;
/** @} */

/**
 * @name 网络和PL设备状态
 * @brief echo_netif供Xilinx网卡适配层访问，结果完成标志由PL中断更新。
 * @{
 */
static struct netif server_netif;
struct netif *echo_netif = &server_netif;
static XGpio gpio_ctrl;
static XGpio gpio_status;
static volatile int result_done;
static XTime pl_start;
static volatile XTime pl_end;
/** @} */

/**
 * @brief 记录分类结果有效中断到达时间。
 * @param arg 未使用的中断参数。
 */
static void result_isr(void *arg)
{
    XTime now;

    (void)arg;
    XTime_GetTime(&now);
    pl_end = now;
    result_done = 1; ///< 结果数据由主循环读取并完成ready/valid确认。
}

/**
 * @brief 提交帧配置并保持valid，等待PL确认后再切换输入含义。
 * @param width 源图宽度。
 * @param height 源图高度。
 */
static void publish_config(u32 width, u32 height)
{
    XGpio_DiscreteWrite(&gpio_ctrl, CTRL_LEN_CHANNEL,
                        PL_RESET_N_MASK | (height & INPUT_LEN_MASK));
    XGpio_DiscreteWrite(&gpio_ctrl, CTRL_ADDR_CHANNEL, width);
    dmb();
    XGpio_DiscreteWrite(&gpio_ctrl, CTRL_LEN_CHANNEL,
                        PL_RESET_N_MASK | INPUT_VALID_MASK |
                        (height & INPUT_LEN_MASK));
}

/**
 * @brief 一次发布本轮网络处理产生的全部DDR描述符。
 */
static void publish_prod(void)
{
    dsb(); ///< 非缓存DDR写入完成后才更新MMIO生产索引。
    XGpio_DiscreteWrite(&gpio_ctrl, CTRL_ADDR_CHANNEL,
                        ethernet_desc_prod());
}

/**
 * @brief 帧结束后一次性输出统计，保留原PC端计时解析前缀。
 */
static void print_stats(u32 axi_err_count)
{
    const struct rx_stats *stats = ethernet_rx_stats();

    xil_printf("rx=%u us, pl=%u us, qmax=%u, qfull=%u, errmem=%u, "
               "retry=%u, desc=%u, hold_max=%u us, axierr=%u\r\n",
        (u32)((rx_end - rx_start) * 1000000ULL / COUNTS_PER_SECOND),
        (u32)((pl_end - pl_start) * 1000000ULL / COUNTS_PER_SECOND),
        stats->queue_max, stats->queue_full, stats->err_mem,
        stats->refused_retry, ethernet_desc_prod(),
        (u32)(stats->pbuf_hold_max * 1000000ULL / COUNTS_PER_SECOND),
        axi_err_count);
}

/**
 * @brief 复位PL计算逻辑并清除复用输入和分类结果确认信号。
 */
static void reset_pl(void)
{
    XGpio_DiscreteWrite(&gpio_ctrl, CTRL_LEN_CHANNEL, 0U);
    usleep(10U);
    XGpio_DiscreteWrite(&gpio_ctrl, CTRL_ADDR_CHANNEL, 0U);
    XGpio_DiscreteWrite(&gpio_ctrl, CTRL_LEN_CHANNEL,
                        PL_RESET_N_MASK); ///< 释放复位后保持valid和result_ready为低。
}

/**
 * @brief 在PL停止访问DDR后取消异常帧。
 */
static void cancel_frame(void)
{
    reset_pl();
    ethernet_cancel_frame(); ///< PL复位完成后才允许释放描述符FIFO持有的pbuf。
    result_done = 0;
}

/**
 * @brief 初始化AXI GPIO方向、PL复位和分类完成中断。
 * @return 0表示初始化成功，-1表示GPIO初始化失败。
 */
static int init_pl(void)
{
    if ((XGpio_Initialize(&gpio_ctrl,
                          XPAR_AXI_GPIO_CTRL_DEVICE_ID) != XST_SUCCESS) ||
        (XGpio_Initialize(&gpio_status,
                          XPAR_AXI_GPIO_STATUS_DEVICE_ID) != XST_SUCCESS))
        return -1;

    XGpio_SetDataDirection(&gpio_ctrl, CTRL_ADDR_CHANNEL, 0U);
    XGpio_SetDataDirection(&gpio_ctrl, CTRL_LEN_CHANNEL, 0U);
    XGpio_SetDataDirection(&gpio_status, STATUS_FLAG_CHANNEL, 0x3FFFU);
    XGpio_SetDataDirection(&gpio_status, STATUS_DESC_CHANNEL, 0xFFFFFFFFU);
    reset_pl();

    XScuGic_RegisterHandler(XPAR_SCUGIC_0_CPU_BASEADDR, XPS_FPGA0_INT_ID,
                           result_isr, NULL);
    XScuGic_SetPriTrigTypeByDistAddr(XPAR_SCUGIC_0_DIST_BASEADDR,
                                    XPS_FPGA0_INT_ID, 0xA0U, 0x03U);
    XScuGic_WriteReg(XPAR_SCUGIC_0_DIST_BASEADDR,
                    XSCUGIC_PENDING_CLR_OFFSET +
                    (XPS_FPGA0_INT_ID / 32U) * 4U,
                    1U << (XPS_FPGA0_INT_ID % 32U));
    XScuGic_EnableIntr(XPAR_SCUGIC_0_DIST_BASEADDR, XPS_FPGA0_INT_ID);
    return 0;
}

/**
 * @brief 初始化网络和PL，并持续调度pbuf描述符及分类结果握手。
 * @return 初始化失败时返回-1；正常运行不返回。
 */
int main(void)
{
    struct ip_addr ipaddr;
    struct ip_addr netmask;
    struct ip_addr gateway;
    unsigned char mac_addr[] = {0x00, 0x0A, 0x35, 0x00, 0x01, 0x02};
    enum app_state state = WAIT_HEADER;
    u32 status;
    u32 completed_desc;
    u32 axi_err_count;
    u8 result = 0U;

    /**
     * @brief 初始化lwIP网卡、TCP监听服务和PL控制接口。
     */
    init_platform();
    Xil_SetTlbAttributes(RX_DESC_BASE, NORM_NONCACHE); ///< 独占1MiB段，不改变pbuf所在普通DDR属性。
    lwip_init();
    IP4_ADDR(&ipaddr, 10, 4, 162, 19);
    IP4_ADDR(&netmask, 255, 255, 255, 0);
    IP4_ADDR(&gateway, 10, 4, 162, 254);
    if (xemac_add(echo_netif, &ipaddr, &netmask, &gateway, mac_addr,
                  PLATFORM_EMAC_BASEADDR) == NULL)
        return -1;
    netif_set_default(echo_netif);
    netif_set_up(echo_netif);
    if ((init_pl() != 0) || (ethernet_init() != 0))
        return -1;
    platform_enable_interrupts();
    xil_printf("LeNet TCP server: 10.4.162.19:6001\r\n");

    /**
     * @brief 主循环持续服务lwIP，并按帧状态推进配置、描述符和结果握手。
     */
    while (1) {
        if (TcpFastTmrFlag) {
            TcpFastTmrFlag = 0;
            tcp_fasttmr();
        }
        if (TcpSlowTmrFlag) {
            TcpSlowTmrFlag = 0;
            tcp_slowtmr();
        }
        xemacif_input(echo_netif);

        status = XGpio_DiscreteRead(&gpio_status, STATUS_FLAG_CHANNEL);
        completed_desc = XGpio_DiscreteRead(&gpio_status,
                                            STATUS_DESC_CHANNEL);
        axi_err_count = Xil_In32(AXI_ERR_BASE);

        if ((ethernet_frame_rx_error() ||
             ((status & DMA_FAULT_MASK) != 0U)) &&
            (state != RECOVER_FRAME)) {
            XGpio_DiscreteWrite(&gpio_ctrl, CTRL_LEN_CHANNEL,
                                PL_RESET_N_MASK | DMA_STOP_MASK);
            state = RECOVER_FRAME;
        }

        switch (state) {
        case WAIT_HEADER:
            if (ethernet_frame_config_ready())
                state = SEND_CONFIG;
            break;

        case SEND_CONFIG:
            if (((status & INPUT_READY_MASK) != 0U) &&
                (completed_desc == 0U)) {
                result_done = 0;
                XTime_GetTime(&pl_start);
                publish_config(ethernet_frame_width(),
                               ethernet_frame_height());
                state = CONFIG_ACK;
            }
            break;

        case CONFIG_ACK:
            if ((status & INPUT_READY_MASK) == 0U) {
                publish_prod();
                dsb();
                XGpio_DiscreteWrite(&gpio_ctrl, CTRL_LEN_CHANNEL,
                                    PL_RESET_N_MASK); ///< 先发布生产索引，再撤销配置valid。
                state = STREAM_FRAME;
            }
            break;

        case STREAM_FRAME:
            ethernet_service_rx(completed_desc);
            if (ethernet_frame_rx_error()) {
                XGpio_DiscreteWrite(&gpio_ctrl, CTRL_LEN_CHANNEL,
                                    PL_RESET_N_MASK | DMA_STOP_MASK);
                state = RECOVER_FRAME;
                break;
            }
            publish_prod();
            if (ethernet_frame_drained()) {
                state = WAIT_RESULT;
            }
            break;

        case WAIT_RESULT:
            if (result_done && ((status & RESULT_VALID_MASK) != 0U)) {
                result = (u8)(status & RESULT_MASK);
                XGpio_DiscreteWrite(&gpio_ctrl, CTRL_LEN_CHANNEL,
                                    PL_RESET_N_MASK |
                                    RESULT_READY_MASK);
                state = RESULT_ACK;
            }
            break;

        case RESULT_ACK:
            if ((status & RESULT_VALID_MASK) == 0U) {
                XGpio_DiscreteWrite(&gpio_ctrl, CTRL_LEN_CHANNEL,
                                    PL_RESET_N_MASK);
                if (ethernet_reply(result)) {
                    print_stats(axi_err_count);
                    reset_pl();
                    ethernet_finish_frame();
                    state = WAIT_HEADER;
                }
            }
            break;

        case RECOVER_FRAME:
            XGpio_DiscreteWrite(&gpio_ctrl, CTRL_LEN_CHANNEL,
                                PL_RESET_N_MASK | DMA_STOP_MASK);
            if ((status & DMA_IDLE_MASK) != 0U) {
                xil_printf("frame_error: qmax=%u, qfull=%u, errmem=%u, "
                           "retry=%u, desc=%u, axierr=%u\r\n",
                    ethernet_rx_stats()->queue_max,
                    ethernet_rx_stats()->queue_full,
                    ethernet_rx_stats()->err_mem,
                    ethernet_rx_stats()->refused_retry,
                    ethernet_desc_prod(), axi_err_count);
                cancel_frame(); ///< AXI命令排空后才能复位并释放残留pbuf。
                state = WAIT_HEADER;
            }
            break;
        }
    }
}
