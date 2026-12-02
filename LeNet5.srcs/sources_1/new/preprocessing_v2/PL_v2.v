/**
 * @file PL_v2.v
 * @brief 集成pbuf描述符预处理与LeNet分类网络。
 * @details PS通过复用输入接口提交帧尺寸或DDR描述符环生产索引，预处理模块
 *          直接从pbuf所在DDR地址读取RGB888数据，转换为28x28灰度行后
 *          送入LeNet。顶层仅连接子模块，不保存描述符或图像状态。
 * @note 预处理输出固定为28列、13-bit、单通道，对应参数须保持
 *       LINE_LEN=28、QUANT_SIZE=13、CHANNEL_I_1=1；分类网络沿用10类配置。
 */
module PL_v2 #(
    /**
     * @name 网络数值位宽参数
     * @brief 保持原LeNet量化数据与权重位宽。
     * @{
     */
    parameter QUANT_SIZE  = 13,
    parameter WEIGHT_SIZE = 13,
    /** @} */

    /**
     * @name 网络空间参数
     * @brief 图像行宽、补零宽度和卷积核尺寸。
     * @{
     */
    parameter LINE_LEN  = 28,
    parameter PADDING   = 2,
    parameter CONV_CORE = 5,
    /** @} */

    /**
     * @name 网络通道参数
     * @brief 沿用原LeNet各层通道数量和10类输出配置。
     * @{
     */
    parameter CHANNEL_I_1 = 1,
    parameter CHANNEL_O_1 = 6,
    parameter CHANNEL_O_2 = 16,
    parameter CHANNEL_O_3 = 120,
    parameter CHANNEL_O_4 = 84,
    parameter CHANNEL_O_5 = 10
    /** @} */
)(
    /**
     * @name 时钟与复位接口
     * @brief 两个子模块共用时钟和低有效同步复位。
     * @{
     */
    input              clk,
    input              rstn,
    /** @} */

    /**
     * @name 配置与描述符输入接口
     * @brief 配置阶段输入宽高，处理阶段input_addr表示生产索引、input_len[28]请求停止。
     * @details I_data_valid与I_data_ready同时为高时接受当前输入；
     *          completed_desc返回payload完成索引；dma_idle用于安全停止确认，
     *          dma_fault及axi_err_count分别返回异常状态和AXI错误拍数。
     * @{
     */
    input              I_data_valid,
    output             I_data_ready,
    input      [31:0]  input_addr,
    input      [28:0]  input_len,
    output     [31:0]  completed_desc,
    output             dma_idle,
    output             dma_fault,
    output     [31:0]  axi_err_count,
    /** @} */

    /**
     * @name 分类结果接口
     * @brief O_data_valid与O_data_ready握手时确认一个分类结果。
     * @details result_q为0～9的二进制编号，零扩展至10-bit，保持原GPIO接口宽度。
     * @{
     */
    output     [9:0]   result_q,
    output             O_data_valid,
    input              O_data_ready,
    /** @} */

    /**
     * @name LeNet调试接口
     * @brief 保留原各层握手观测和435-bit调试总线。
     * @details dbg_bus[434:30]连接LeNet调试信息，[29:0]固定为0。
     * @{
     */
    output     [9:0]   valid_debug,
    output     [9:0]   ready_debug,
    output     [434:0] dbg_bus,
    /** @} */

    /**
     * @name AXI写地址通道
     * @brief 透传预处理模块接口，写请求由该模块固定为空闲。
     * @{
     */
    output     [0:0]   m_axi_ddr_AWID,
    output     [31:0]  m_axi_ddr_AWADDR,
    output     [7:0]   m_axi_ddr_AWLEN,
    output     [2:0]   m_axi_ddr_AWSIZE,
    output     [1:0]   m_axi_ddr_AWBURST,
    output             m_axi_ddr_AWLOCK,
    output     [3:0]   m_axi_ddr_AWCACHE,
    output     [2:0]   m_axi_ddr_AWPROT,
    output     [3:0]   m_axi_ddr_AWQOS,
    output             m_axi_ddr_AWVALID,
    input              m_axi_ddr_AWREADY,
    /** @} */

    /**
     * @name AXI写数据与响应通道
     * @brief 数据宽度64-bit，字节使能8-bit，不发起DDR写事务。
     * @{
     */
    output     [63:0]  m_axi_ddr_WDATA,
    output     [7:0]   m_axi_ddr_WSTRB,
    output             m_axi_ddr_WLAST,
    output             m_axi_ddr_WVALID,
    input              m_axi_ddr_WREADY,
    input      [0:0]   m_axi_ddr_BID,
    input      [1:0]   m_axi_ddr_BRESP,
    input              m_axi_ddr_BVALID,
    output             m_axi_ddr_BREADY,
    /** @} */

    /**
     * @name AXI读地址通道
     * @brief 将预处理模块的32-bit字节地址及突发属性连接至外部互连。
     * @{
     */
    output     [0:0]   m_axi_ddr_ARID,
    output     [31:0]  m_axi_ddr_ARADDR,
    output     [7:0]   m_axi_ddr_ARLEN,
    output     [2:0]   m_axi_ddr_ARSIZE,
    output     [1:0]   m_axi_ddr_ARBURST,
    output             m_axi_ddr_ARLOCK,
    output     [3:0]   m_axi_ddr_ARCACHE,
    output     [2:0]   m_axi_ddr_ARPROT,
    output     [3:0]   m_axi_ddr_ARQOS,
    output             m_axi_ddr_ARVALID,
    input              m_axi_ddr_ARREADY,
    /** @} */

    /**
     * @name AXI读数据通道
     * @brief 将外部64-bit返回数据及响应传入预处理模块，背压反向透传。
     * @details 顶层省略未使用的AXI USER信号，使SmartConnect按0位推导。
     * @{
     */
    input      [0:0]   m_axi_ddr_RID,
    input      [63:0]  m_axi_ddr_RDATA,
    input      [1:0]   m_axi_ddr_RRESP,
    input              m_axi_ddr_RLAST,
    input              m_axi_ddr_RVALID,
    output             m_axi_ddr_RREADY
    /** @} */
);

/**
 * @name 预处理行数据连接
 * @brief 每次内部握手传递一行28个13-bit灰度像素。
 * @{
 */
wire [363:0] image_data;
wire         image_data_valid;
wire         image_data_ready;
/** @} */

/**
 * @name 网络结果与调试连接
 * @brief 默认10类输出使用4-bit分类编号，调试数据保持原405-bit格式。
 * @{
 */
wire [3:0]   class_idx;
wire [404:0] lenet_dbg_bus;
wire         class_valid;
/** @} */

/**
 * @brief 按PS提交的pbuf描述符读取图片并预处理为28行灰度数据。
 * @details 配置、描述符和完成计数直接连接顶层端口，AXI各通道按名称透传；
 *          图像行输出接收LeNet输入ready形成的反向背压。
 */
preprocessing_v2 u_preprocessing_v2 (
    .clk              (clk),
    .rstn             (rstn),
    .I_data_valid     (I_data_valid),
    .I_data_ready     (I_data_ready),
    .input_addr       (input_addr),
    .input_len        (input_len),
    .completed_desc   (completed_desc), ///< PS仅在该计数递增后释放对应pbuf。
    .dma_idle         (dma_idle),
    .dma_fault        (dma_fault),
    .axi_err_count    (axi_err_count),
    .DATA_LINE        (image_data),
    .O_data_valid     (image_data_valid),
    .O_data_ready     (image_data_ready), ///< LeNet的输入ready反向控制预处理行输出。

    .m_axi_ddr_AWID   (m_axi_ddr_AWID),
    .m_axi_ddr_AWADDR (m_axi_ddr_AWADDR),
    .m_axi_ddr_AWLEN  (m_axi_ddr_AWLEN),
    .m_axi_ddr_AWSIZE (m_axi_ddr_AWSIZE),
    .m_axi_ddr_AWBURST(m_axi_ddr_AWBURST),
    .m_axi_ddr_AWLOCK (m_axi_ddr_AWLOCK),
    .m_axi_ddr_AWCACHE(m_axi_ddr_AWCACHE),
    .m_axi_ddr_AWPROT (m_axi_ddr_AWPROT),
    .m_axi_ddr_AWQOS  (m_axi_ddr_AWQOS),
    .m_axi_ddr_AWUSER (),
    .m_axi_ddr_AWVALID(m_axi_ddr_AWVALID),
    .m_axi_ddr_AWREADY(m_axi_ddr_AWREADY),

    .m_axi_ddr_WDATA  (m_axi_ddr_WDATA),
    .m_axi_ddr_WSTRB  (m_axi_ddr_WSTRB),
    .m_axi_ddr_WLAST  (m_axi_ddr_WLAST),
    .m_axi_ddr_WUSER  (),
    .m_axi_ddr_WVALID (m_axi_ddr_WVALID),
    .m_axi_ddr_WREADY (m_axi_ddr_WREADY),
    .m_axi_ddr_BID    (m_axi_ddr_BID),
    .m_axi_ddr_BRESP  (m_axi_ddr_BRESP),
    .m_axi_ddr_BUSER  (1'b0),
    .m_axi_ddr_BVALID (m_axi_ddr_BVALID),
    .m_axi_ddr_BREADY (m_axi_ddr_BREADY),

    .m_axi_ddr_ARID   (m_axi_ddr_ARID),
    .m_axi_ddr_ARADDR (m_axi_ddr_ARADDR),
    .m_axi_ddr_ARLEN  (m_axi_ddr_ARLEN),
    .m_axi_ddr_ARSIZE (m_axi_ddr_ARSIZE),
    .m_axi_ddr_ARBURST(m_axi_ddr_ARBURST),
    .m_axi_ddr_ARLOCK (m_axi_ddr_ARLOCK),
    .m_axi_ddr_ARCACHE(m_axi_ddr_ARCACHE),
    .m_axi_ddr_ARPROT (m_axi_ddr_ARPROT),
    .m_axi_ddr_ARQOS  (m_axi_ddr_ARQOS),
    .m_axi_ddr_ARUSER (),
    .m_axi_ddr_ARVALID(m_axi_ddr_ARVALID),
    .m_axi_ddr_ARREADY(m_axi_ddr_ARREADY),

    .m_axi_ddr_RID    (m_axi_ddr_RID),
    .m_axi_ddr_RDATA  (m_axi_ddr_RDATA),
    .m_axi_ddr_RRESP  (m_axi_ddr_RRESP),
    .m_axi_ddr_RLAST  (m_axi_ddr_RLAST),
    .m_axi_ddr_RUSER  (1'b0),
    .m_axi_ddr_RVALID (m_axi_ddr_RVALID),
    .m_axi_ddr_RREADY (m_axi_ddr_RREADY)
);

/**
 * @brief 复用原LeNet网络，直接接收预处理行数据并输出分类结果。
 * @details 顶层O_data_valid与O_data_ready只用于分类结果确认，不与内部行valid合并。
 */
LeNet_top #(
    .QUANT_SIZE (QUANT_SIZE),
    .WEIGHT_SIZE(WEIGHT_SIZE),
    .LINE_LEN   (LINE_LEN),
    .PADDING    (PADDING),
    .CONV_CORE  (CONV_CORE),
    .CHANNEL_I_1(CHANNEL_I_1),
    .CHANNEL_O_1(CHANNEL_O_1),
    .CHANNEL_O_2(CHANNEL_O_2),
    .CHANNEL_O_3(CHANNEL_O_3),
    .CHANNEL_O_4(CHANNEL_O_4),
    .CHANNEL_O_5(CHANNEL_O_5)
) lenet (
    .clk         (clk),
    .rstn        (rstn),
    .DATA_LINE   (image_data),
    .I_data_valid(image_data_valid),
    .I_data_ready(image_data_ready),
    .result_q    (class_idx),
    .valid_debug (valid_debug),
    .ready_debug (ready_debug),
    .O_data_valid(class_valid),
    .O_data_ready(O_data_ready),
    .dbg_bus     (lenet_dbg_bus)
);

/**
 * @brief 分类编号零扩展至原GPIO宽度，调试总线保留原位段。
 */
assign result_q = {6'd0, class_idx}; ///< 分类编号为二进制索引，不是one-hot编码。
assign O_data_valid = class_valid && !dma_fault; ///< 发生DMA故障的帧不能返回有效分类。
assign dbg_bus  = {lenet_dbg_bus, 30'd0}; ///< 低30位保留，高405位直接连接LeNet。

endmodule
