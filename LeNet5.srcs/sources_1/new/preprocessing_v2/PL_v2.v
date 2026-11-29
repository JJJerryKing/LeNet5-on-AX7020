/**
 * @file PL_v2.v
 * @brief 集成纯Verilog图像预处理与LeNet分类网络。
 * @details 参数头和DDR环形行缓冲中的RGB888数据经64-bit AXI读取，
 *          转换为28x28灰度行后送入LeNet。顶层仅连接子模块，
 *          外部输入握手表示整帧请求，输出握手表示分类结果确认。
 * @note 预处理输出固定为28列、13-bit、单通道，对应参数须保持
 *       LINE_LEN=28、QUANT_SIZE=13、CHANNEL_I_1=1；分类网络沿用10类配置。
 */
module PL_v2 #(
    /**
     * @name DDR环形行缓冲参数
     * @brief 参数头和行槽基址均须8字节对齐；槽跨度和环深须与PS保持一致。
     * @{
     */
    parameter [31:0]  DDR_BASE_ADDR   = 32'h1000_0000,
    parameter [31:0]  D_CACHE_BASE    = 32'h1000_1000,
    parameter [31:0]  ROW_SLOT_STRIDE = 32'd5760,
    parameter integer ROW_RING_DEPTH  = 8,
    /** @} */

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
     * @name 整帧请求接口
     * @brief I_data_valid与I_data_ready同时为高时接受一帧请求。
     * @details I_data_ready表示预处理模块可接受下一帧，不表示分类结果已确认。
     * @{
     */
    input              I_data_valid,
    output             I_data_ready,
    /** @} */

    /**
     * @name 行生产消费接口
     * @brief produced_row由PS发布，consumed_row返回PL已释放的源图行数。
     * @details 两个计数器均为当前帧内从0开始的单调行计数，不是物理槽号。
     * @{
     */
    input      [31:0]  produced_row,
    output     [31:0]  consumed_row,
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
    output     [0:0]   m_axi_ddr_AWUSER,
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
    output     [0:0]   m_axi_ddr_WUSER,
    output             m_axi_ddr_WVALID,
    input              m_axi_ddr_WREADY,
    input      [0:0]   m_axi_ddr_BID,
    input      [1:0]   m_axi_ddr_BRESP,
    input      [0:0]   m_axi_ddr_BUSER,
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
    output     [0:0]   m_axi_ddr_ARUSER,
    output             m_axi_ddr_ARVALID,
    input              m_axi_ddr_ARREADY,
    /** @} */

    /**
     * @name AXI读数据通道
     * @brief 将外部64-bit返回数据及响应传入预处理模块，背压反向透传。
     * @{
     */
    input      [0:0]   m_axi_ddr_RID,
    input      [63:0]  m_axi_ddr_RDATA,
    input      [1:0]   m_axi_ddr_RRESP,
    input              m_axi_ddr_RLAST,
    input      [0:0]   m_axi_ddr_RUSER,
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
/** @} */

/**
 * @brief 将DDR环形行缓冲中的图片预处理为28行灰度数据。
 * @details AXI各通道按名称直接透传；图像行输出接收LeNet背压，
 *          PS发布produced_row，预处理控制器接收整帧请求并更新consumed_row。
 */
preprocessing_v2 #(
    .DDR_BASE_ADDR  (DDR_BASE_ADDR),
    .D_CACHE_BASE   (D_CACHE_BASE),
    .ROW_SLOT_STRIDE(ROW_SLOT_STRIDE),
    .ROW_RING_DEPTH (ROW_RING_DEPTH)
) u_preprocessing_v2 (
    .clk              (clk),
    .rstn             (rstn),
    .I_data_valid     (I_data_valid),
    .I_data_ready     (I_data_ready),
    .produced_row     (produced_row),
    .consumed_row     (consumed_row), ///< PL释放行槽后将最新消费计数返回PS。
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
    .m_axi_ddr_AWUSER (m_axi_ddr_AWUSER),
    .m_axi_ddr_AWVALID(m_axi_ddr_AWVALID),
    .m_axi_ddr_AWREADY(m_axi_ddr_AWREADY),

    .m_axi_ddr_WDATA  (m_axi_ddr_WDATA),
    .m_axi_ddr_WSTRB  (m_axi_ddr_WSTRB),
    .m_axi_ddr_WLAST  (m_axi_ddr_WLAST),
    .m_axi_ddr_WUSER  (m_axi_ddr_WUSER),
    .m_axi_ddr_WVALID (m_axi_ddr_WVALID),
    .m_axi_ddr_WREADY (m_axi_ddr_WREADY),
    .m_axi_ddr_BID    (m_axi_ddr_BID),
    .m_axi_ddr_BRESP  (m_axi_ddr_BRESP),
    .m_axi_ddr_BUSER  (m_axi_ddr_BUSER),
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
    .m_axi_ddr_ARUSER (m_axi_ddr_ARUSER),
    .m_axi_ddr_ARVALID(m_axi_ddr_ARVALID),
    .m_axi_ddr_ARREADY(m_axi_ddr_ARREADY),

    .m_axi_ddr_RID    (m_axi_ddr_RID),
    .m_axi_ddr_RDATA  (m_axi_ddr_RDATA),
    .m_axi_ddr_RRESP  (m_axi_ddr_RRESP),
    .m_axi_ddr_RLAST  (m_axi_ddr_RLAST),
    .m_axi_ddr_RUSER  (m_axi_ddr_RUSER),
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
    .O_data_valid(O_data_valid),
    .O_data_ready(O_data_ready),
    .dbg_bus     (lenet_dbg_bus)
);

/**
 * @brief 分类编号零扩展至原GPIO宽度，调试总线保留原位段。
 */
assign result_q = {6'd0, class_idx}; ///< 分类编号为二进制索引，不是one-hot编码。
assign dbg_bus  = {lenet_dbg_bus, 30'd0}; ///< 低30位保留，高405位直接连接LeNet。

endmodule
