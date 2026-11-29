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
* XILINX  BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY,
* WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF
* OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
* SOFTWARE.
*
* Except as contained in this notice, the name of the Xilinx shall not be used
* in advertising or otherwise to promote the sale, use or other dealings in
* this Software without prior written authorization from Xilinx.
*
******************************************************************************/

/**
 * @file main.c
 * @brief PS端网络接收、DDR行环形缓冲和PL推理调度。
 * @details 参数头就绪后启动PL；帧流式阶段通过GPIO交换生产和消费计数，
 *          分类完成后确认结果并复位帧边界状态。
 */

#include "xparameters.h"
#include "xparameters_ps.h"
#include "xgpio.h"
#include "xscugic.h"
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
 * @brief 控制GPIO由PS写入，状态GPIO由PS读取；通道定义须与Block Design一致。
 * @{
 */
#define CTRL_ROW_CHANNEL     1U
#define CTRL_FLAG_CHANNEL    2U
#define STATUS_FLAG_CHANNEL  1U
#define STATUS_ROW_CHANNEL   2U
/** @} */

/**
 * @name PL控制和状态位
 * @brief 控制通道bit0/1/2对应帧启动、复位释放和结果确认；
 *        状态通道bit[9:0]/10/11对应分类结果、输入就绪和结果有效。
 * @{
 */
#define FRAME_START_MASK   0x001U
#define PL_RESET_N_MASK    0x002U
#define RESULT_READY_MASK  0x004U
#define RESULT_MASK        0x3FFU
#define INPUT_READY_MASK   0x400U
#define RESULT_VALID_MASK  0x800U
/** @} */

/**
 * @brief PS应用状态。
 * @details 帧接收和PL计算在STREAM_FRAME、WAIT_RESULT阶段并行推进。
 */
enum app_state {
    WAIT_HEADER,
    START_FRAME,
    START_ACK,
    STREAM_FRAME,
    WAIT_RESULT,
    RESULT_ACK,
    RECOVER_FRAME
};

/**
 * @name lwIP裸机定时器接口
 * @brief 定时标志由Xilinx平台定时中断维护，主循环负责调用lwIP处理函数。
 * @{
 */
void tcp_fasttmr(void);
void tcp_slowtmr(void);
extern volatile int TcpFastTmrFlag;
extern volatile int TcpSlowTmrFlag;
/** @} */

/**
 * @name 网络和PL设备状态
 * @brief echo_netif供Xilinx网卡适配层看门狗访问，结果完成标志由中断更新。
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
 * @brief 记录PL分类结果有效中断的到达时间。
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
 * @brief 复位PL计算逻辑并清零PS发布的生产计数和控制位。
 */
static void reset_pl(void)
{
    XGpio_DiscreteWrite(&gpio_ctrl, CTRL_FLAG_CHANNEL, 0U);
    usleep(10U);
    XGpio_DiscreteWrite(&gpio_ctrl, CTRL_ROW_CHANNEL, 0U);
    XGpio_DiscreteWrite(&gpio_ctrl, CTRL_FLAG_CHANNEL,
                        PL_RESET_N_MASK); ///< 复位释放后保持启动和结果确认信号为低。
}

/**
 * @brief 在PL确认无未完成读取后复位计算逻辑并取消异常帧。
 */
static void cancel_frame(void)
{
    reset_pl();
    ethernet_cancel_frame(); ///< PL复位生效后再释放异常帧持有的DDR槽。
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

    XGpio_SetDataDirection(&gpio_ctrl, CTRL_ROW_CHANNEL, 0U);
    XGpio_SetDataDirection(&gpio_ctrl, CTRL_FLAG_CHANNEL, 0U);
    XGpio_SetDataDirection(&gpio_status, STATUS_FLAG_CHANNEL, 0xFFFU);
    XGpio_SetDataDirection(&gpio_status, STATUS_ROW_CHANNEL, 0xFFFFFFFFU);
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
 * @brief 初始化网络和PL，并持续调度行级流水及分类结果握手。
 * @return 初始化失败时返回-1；正常运行不返回。
 */
int main(void)
{
    struct ip_addr ipaddr;
    struct ip_addr netmask;
    struct ip_addr gateway;
    unsigned char mac_addr[] = {0x00, 0x0A, 0x35, 0x00, 0x01, 0x02};
    enum app_state state = WAIT_HEADER;
    u32 flags;
    u32 consumed_row;
    u8 result = 0U;

    /**
     * @brief 初始化lwIP网卡、TCP监听服务和PL控制接口。
     */
    init_platform();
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
     * @brief 主循环持续服务lwIP，并按帧状态推进PS/PL流水。
     */
    while (1) {
        if (TcpFastTmrFlag) {
            TcpFastTmrFlag = 0;
            ethernet_note_fast_tmr(); ///< 统计本次定时调用是否承担refused_data重投。
            tcp_fasttmr();
        }
        if (TcpSlowTmrFlag) {
            TcpSlowTmrFlag = 0;
            tcp_slowtmr();
        }
        xemacif_input(echo_netif);

        flags = XGpio_DiscreteRead(&gpio_status, STATUS_FLAG_CHANNEL);
        consumed_row = XGpio_DiscreteRead(&gpio_status,
                                          STATUS_ROW_CHANNEL);

        if (ethernet_frame_rx_error())
            state = RECOVER_FRAME;

        switch (state) {
        case WAIT_HEADER:
            if (ethernet_frame_config_ready())
                state = START_FRAME;
            break;

        case START_FRAME:
            if (((flags & (INPUT_READY_MASK | RESULT_VALID_MASK)) ==
                 INPUT_READY_MASK) && (consumed_row == 0U)) {
                result_done = 0;
                XTime_GetTime(&pl_start);
                XGpio_DiscreteWrite(&gpio_ctrl, CTRL_FLAG_CHANNEL,
                                    PL_RESET_N_MASK | FRAME_START_MASK);
                state = START_ACK; ///< 保持start，直到PL撤销I_data_ready完成接收。
            }
            break;

        case START_ACK:
            if ((flags & INPUT_READY_MASK) == 0U) {
                XGpio_DiscreteWrite(&gpio_ctrl, CTRL_FLAG_CHANNEL,
                                    PL_RESET_N_MASK);
                ethernet_service_rx(consumed_row); ///< 启动握手完成后才允许生产第一行。
                XGpio_DiscreteWrite(&gpio_ctrl, CTRL_ROW_CHANNEL,
                                    ethernet_produced_row());
                state = STREAM_FRAME;
            }
            break;

        case STREAM_FRAME:
            if (((flags & INPUT_READY_MASK) != 0U) &&
                !ethernet_frame_rx_done()) {
                cancel_frame(); ///< 帧未接收完而PL已空闲，按异常复位处理。
                state = WAIT_HEADER;
                break;
            }
            ethernet_service_rx(consumed_row);
            XGpio_DiscreteWrite(&gpio_ctrl, CTRL_ROW_CHANNEL,
                                ethernet_produced_row()); ///< 缓存刷新完成后发布最新生产计数。
            if (ethernet_frame_rx_done())
                state = WAIT_RESULT;
            break;

        case WAIT_RESULT:
            if (((flags & INPUT_READY_MASK) != 0U) &&
                (consumed_row != ethernet_produced_row())) {
                cancel_frame(); ///< PL提前空闲且仍有未消费行，丢弃当前异常帧。
                state = WAIT_HEADER;
                break;
            }
            ethernet_service_rx(consumed_row);
            XGpio_DiscreteWrite(&gpio_ctrl, CTRL_ROW_CHANNEL,
                                ethernet_produced_row());
            if (result_done && ((flags & RESULT_VALID_MASK) != 0U)) {
                result = (u8)(flags & RESULT_MASK);
                XGpio_DiscreteWrite(&gpio_ctrl, CTRL_FLAG_CHANNEL,
                                    PL_RESET_N_MASK | RESULT_READY_MASK);
                state = RESULT_ACK;
            }
            break;

        case RESULT_ACK:
            if ((flags & RESULT_VALID_MASK) == 0U) {
                XGpio_DiscreteWrite(&gpio_ctrl, CTRL_FLAG_CHANNEL,
                                    PL_RESET_N_MASK);
                if (((flags & INPUT_READY_MASK) != 0U) &&
                    ethernet_reply(result)) {
                    reset_pl(); ///< 帧边界复位PL并清零GPIO生产计数。
                    xil_printf("rx=%u us, pl=%u us, qfull=%u, qmax=%u, refused=%u\r\n",
                        (u32)((rx_end - rx_start) * 1000000ULL /
                              COUNTS_PER_SECOND),
                        (u32)((pl_end - pl_start) * 1000000ULL /
                              COUNTS_PER_SECOND),
                        pbuf_queue_full_cnt, pbuf_queue_max_cnt,
                        refused_retry_cnt);
                    state = WAIT_HEADER;
                }
            }
            break;

        case RECOVER_FRAME:
            XGpio_DiscreteWrite(&gpio_ctrl, CTRL_ROW_CHANNEL,
                                ethernet_produced_row());
            if (((flags & INPUT_READY_MASK) != 0U) ||
                ((ethernet_produced_row() != 0U) &&
                 (consumed_row == ethernet_produced_row()))) {
                cancel_frame(); ///< 已发布行排空后再复位，避免遗留AXI读响应。
                state = WAIT_HEADER;
            }
            break;
        }
    }
}
