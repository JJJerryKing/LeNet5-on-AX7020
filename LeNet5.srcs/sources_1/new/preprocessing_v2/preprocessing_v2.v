/**
 * @file preprocessing_v2.v
 * @brief 从DDR环形行缓冲读取RGB888图片，预处理后向LeNet逐行输出。
 * @details 参数头只读取一次；图片按源图行读取，并通过生产、消费计数器
 *          在PS写入和PL处理之间传递行槽所有权。
 * @note PS须保证28 <= width <= 1920、28 <= height <= 1080，
 *       启动前写入并刷新参数头，发布produced_row前刷新对应行槽；
 *       缓存维护和内存屏障须在启动或发布操作前完成。
 * @note aq_axi_master_v2通过本地读命令和64-bit数据流接口连接本控制器。
 */
module preprocessing_v2 #(
    /**
     * @name DDR环形行缓冲参数
     * @brief 参数头和行槽基址均须8字节对齐；槽跨度须容纳最大RGB888行
     *        且为8字节的整数倍，环深须大于0。
     * @{
     */
    parameter [31:0]  DDR_BASE_ADDR   = 32'h1000_0000,
    parameter [31:0]  D_CACHE_BASE    = 32'h1000_1000,
    parameter [31:0]  ROW_SLOT_STRIDE = 32'd5760,
    parameter integer ROW_RING_DEPTH  = 8
    /** @} */
)(
    /**
     * @name 时钟与复位接口
     * @brief 控制逻辑与图像流水线共用clk和低有效同步复位rstn。
     * @{
     */
    input              clk,
    input              rstn,
    /** @} */

    /**
     * @name 整帧请求接口
     * @brief I_data_valid与I_data_ready同时为高时接受一帧配置请求。
     * @{
     */
    input              I_data_valid,
    output             I_data_ready,
    /** @} */

    /**
     * @name 行生产消费接口
     * @brief produced_row由PS发布，consumed_row在PL释放一个行槽后递增。
     * @details 两个计数器均为当前帧内从0开始的单调行计数，不是物理槽号。
     * @{
     */
    input      [31:0]  produced_row,
    output reg [31:0]  consumed_row,
    /** @} */

    /**
     * @name 灰度行输出接口
     * @brief 每次O_data_valid与O_data_ready握手交付一行，一帧共28行。
     * @details 每个像素占13-bit，第0列在最低位，8-bit灰度值零扩展。
     * @{
     */
    output     [363:0] DATA_LINE,
    output             O_data_valid,
    input              O_data_ready,
    /** @} */

    /**
     * @name AXI写地址通道
     * @brief 保留完整AXI Master接口，写地址请求固定为空闲。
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
     * @brief 写数据请求固定为空闲，不向DDR写入任何内容。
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
     * @brief 地址、突发长度及握手由AXI Master子模块管理。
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
     * @brief 每拍64-bit，低地址字节位于低位，背压传递至RREADY。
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
 * @name 行级处理状态
 * @brief 参数头配置一次；每个源图行分别等待、读取和排空。
 * @{
 */
localparam S_IDLE       = 3'd0;
localparam S_HDR_CMD    = 3'd1;
localparam S_HDR_DATA   = 3'd2;
localparam S_WAIT_ROW   = 3'd3;
localparam S_ROW_CMD    = 3'd4;
localparam S_ROW_STREAM = 3'd5;
localparam S_ROW_DRAIN  = 3'd6;
localparam S_FRAME_END  = 3'd7;
reg [2:0] state;
/** @} */

/**
 * @name 参数头尺寸寄存器
 * @brief 两个尺寸在参数头首拍握手时同时锁存，整帧保持不变。
 * @{
 */
reg [31:0] src_width;
reg [31:0] src_height;
/** @} */

/**
 * @name AXI Master本地读接口
 * @brief 命令长度以字节计；rd_last标记整条命令末拍，而非单个突发末拍。
 * @{
 */
wire [31:0] row_addr;
wire [31:0] rd_cmd_addr;
wire [31:0] rd_cmd_bytes;
wire        rd_cmd_valid;
wire        rd_cmd_ready;
wire [63:0] rd_data;
wire [7:0]  rd_keep;
wire        rd_valid;
wire        rd_ready;
wire        rd_last;
wire        rd_done;
/** @} */

/**
 * @name 图像流水线连接
 * @brief 解包器输出RGB888，最近邻模块直接驱动顶层灰度行接口。
 * @{
 */
wire        unpack_ready;
wire        unpack_empty;
wire [23:0] rgb_data;
wire        rgb_valid;
wire        rgb_ready;
wire        gray_cfg_ready;
/** @} */

/**
 * @brief 计算当前消费计数对应的DDR行槽地址。
 * @details 计数器对环深取模后乘固定槽跨度，保证行槽地址不会随图片宽度变化。
 */
assign row_addr = D_CACHE_BASE +
                  (consumed_row % ROW_RING_DEPTH) * ROW_SLOT_STRIDE; ///< 行槽地址在整条读命令期间保持不变。

/**
 * @brief 按当前阶段生成参数头或源图行读命令。
 * @details 参数头固定16字节；每条行命令只读取src_width乘3个有效字节。
 *          参数头末拍与最近邻配置同步握手，行数据接受解包器背压。
 */
assign I_data_ready = rstn && (state == S_IDLE);
assign rd_cmd_valid = rstn && ((state == S_HDR_CMD) || (state == S_ROW_CMD));
assign rd_cmd_addr  = (state == S_HDR_CMD) ? DDR_BASE_ADDR : row_addr;
assign rd_cmd_bytes = (state == S_HDR_CMD) ? 32'd16 : src_width * 32'd3;
assign rd_ready     = rstn &&
                      ((state == S_HDR_DATA) ? (!rd_last || gray_cfg_ready) :
                       (state == S_ROW_STREAM) ? unpack_ready : 1'b0); ///< 头部末拍等待配置就绪，行数据接受解包器背压。

/**
 * @brief 推进行级读取和帧结束状态。
 * @details 无可消费行时停在S_WAIT_ROW；最后一行排空后等待最近邻模块结束本帧。
 */
always @(posedge clk) begin
    if (!rstn) begin
        state <= S_IDLE;
    end else begin
        case (state)
            S_IDLE: begin
                if (I_data_valid && I_data_ready)
                    state <= S_HDR_CMD;
            end
            S_HDR_CMD: begin
                if (rd_cmd_valid && rd_cmd_ready)
                    state <= S_HDR_DATA;
            end
            S_HDR_DATA: begin
                if (rd_valid && rd_ready && rd_last)
                    state <= S_WAIT_ROW; ///< 参数头末拍与最近邻配置在同一时钟沿完成。
            end
            S_WAIT_ROW: begin
                if (consumed_row == src_height)
                    state <= S_FRAME_END; ///< 全部源图行已释放，不再发起新的DDR读取。
                else if (produced_row != consumed_row)
                    state <= S_ROW_CMD;
            end
            S_ROW_CMD: begin
                if (rd_cmd_valid && rd_cmd_ready)
                    state <= S_ROW_STREAM;
            end
            S_ROW_STREAM: begin
                if (rd_done)
                    state <= S_ROW_DRAIN; ///< AXI末拍完成后继续等待解包器释放该行全部字节。
            end
            S_ROW_DRAIN: begin
                if (unpack_empty)
                    state <= S_WAIT_ROW;
            end
            S_FRAME_END: begin
                if (gray_cfg_ready)
                    state <= S_IDLE; ///< 最近邻模块结束本帧后才允许接受下一次配置。
            end
        endcase
    end
end

/**
 * @brief 从参数头首拍提取32-bit小端宽高。
 * @details 16字节头部恰好两拍，首拍rd_last为0，末拍的保留字段不保存。
 */
always @(posedge clk) begin
    if (!rstn) begin
        src_width  <= 32'd0;
        src_height <= 32'd0;
    end else if ((state == S_HDR_DATA) && rd_valid && rd_ready && !rd_last) begin
        src_width  <= rd_data[31:0]; ///< 低地址32-bit字段为图片宽度。
        src_height <= rd_data[63:32]; ///< 高地址32-bit字段为图片高度。
    end
end

/**
 * @brief 维护当前帧已经释放的源图行数。
 * @details 空闲时等待PS将生产计数清零，再清零消费计数；
 *          AXI读完且解包器排空后释放当前消费槽。
 */
always @(posedge clk) begin
    if (!rstn)
        consumed_row <= 32'd0;
    else if ((state == S_IDLE) && (produced_row == 32'd0))
        consumed_row <= 32'd0; ///< PS清零生产计数后建立下一帧的计数关系。
    else if ((state == S_ROW_DRAIN) && unpack_empty)
        consumed_row <= consumed_row + 32'd1; ///< 该行已离开DDR和解包缓存，PS可以复用对应槽。
end

/**
 * @brief 将未使用的AXI写通道固定为空闲。
 */
assign m_axi_ddr_AWID    = 1'b0;
assign m_axi_ddr_AWADDR  = 32'd0;
assign m_axi_ddr_AWLEN   = 8'd0;
assign m_axi_ddr_AWSIZE  = 3'd3;
assign m_axi_ddr_AWBURST = 2'b01;
assign m_axi_ddr_AWLOCK  = 1'b0;
assign m_axi_ddr_AWCACHE = 4'd0;
assign m_axi_ddr_AWPROT  = 3'd0;
assign m_axi_ddr_AWQOS   = 4'd0;
assign m_axi_ddr_AWUSER  = 1'b0;
assign m_axi_ddr_AWVALID = 1'b0;
assign m_axi_ddr_WDATA   = 64'd0;
assign m_axi_ddr_WSTRB   = 8'd0;
assign m_axi_ddr_WLAST   = 1'b0;
assign m_axi_ddr_WUSER   = 1'b0;
assign m_axi_ddr_WVALID  = 1'b0;
assign m_axi_ddr_BREADY  = 1'b1;

/**
 * @brief 连接64-bit只读AXI Master。
 * @details rd_cmd_valid/ready握手提交一条读取命令；O_data_valid/ready
 *          握手返回一个64-bit数据字，O_data_keep标记连续低位有效字节。
 * @note rd_done须在本命令最后一次本地数据握手之后或同时产生，
 *       rd_cmd_ready仅在能够接受新命令时有效，参数头命令返回两拍。
 */
aq_axi_master_v2 u_axi (
    .ACLK          (clk),
    .ARESETN       (rstn),
    .rd_cmd_valid  (rd_cmd_valid),
    .rd_cmd_ready  (rd_cmd_ready),
    .rd_cmd_addr   (rd_cmd_addr),
    .rd_cmd_bytes  (rd_cmd_bytes),
    .DATA_OUT      (rd_data),
    .O_data_keep   (rd_keep),
    .O_data_valid  (rd_valid),
    .O_data_ready  (rd_ready),
    .O_data_last   (rd_last),
    .rd_done       (rd_done),

    .M_AXI_ARID    (m_axi_ddr_ARID),
    .M_AXI_ARADDR  (m_axi_ddr_ARADDR),
    .M_AXI_ARLEN   (m_axi_ddr_ARLEN),
    .M_AXI_ARSIZE  (m_axi_ddr_ARSIZE),
    .M_AXI_ARBURST (m_axi_ddr_ARBURST),
    .M_AXI_ARLOCK  (m_axi_ddr_ARLOCK),
    .M_AXI_ARCACHE (m_axi_ddr_ARCACHE),
    .M_AXI_ARPROT  (m_axi_ddr_ARPROT),
    .M_AXI_ARQOS   (m_axi_ddr_ARQOS),
    .M_AXI_ARUSER  (m_axi_ddr_ARUSER),
    .M_AXI_ARVALID (m_axi_ddr_ARVALID),
    .M_AXI_ARREADY (m_axi_ddr_ARREADY),
    .M_AXI_RID     (m_axi_ddr_RID),
    .M_AXI_RDATA   (m_axi_ddr_RDATA),
    .M_AXI_RRESP   (m_axi_ddr_RRESP),
    .M_AXI_RLAST   (m_axi_ddr_RLAST),
    .M_AXI_RUSER   (m_axi_ddr_RUSER),
    .M_AXI_RVALID  (m_axi_ddr_RVALID),
    .M_AXI_RREADY  (m_axi_ddr_RREADY)
);

/**
 * @brief 仅将图片字节流送入解包器，参数头由控制器单独处理。
 */
axi64_rgb888_unpack_v2 u_unpack (
    .clk          (clk),
    .rstn         (rstn),
    .DATA_IN      (rd_data),
    .I_data_keep  (rd_keep),
    .I_data_valid ((state == S_ROW_STREAM) && rd_valid),
    .I_data_ready (unpack_ready),
    .DATA_RGB     (rgb_data),
    .O_data_valid (rgb_valid),
    .O_data_ready (rgb_ready),
    .empty        (unpack_empty)
);

/**
 * @brief 参数头末拍到达时配置最近邻模块，行数据和握手直接输出。
 * @details 最近邻模块在28行均交付且源图尾部消费完后恢复cfg_ready，
 *          控制器无需重复缓存行数据或统计输出行数。
 */
nearest_gray_v2 u_gray (
    .clk          (clk),
    .rstn         (rstn),
    .src_width    (src_width),
    .src_height   (src_height),
    .cfg_valid    ((state == S_HDR_DATA) && rd_valid && rd_last),
    .cfg_ready    (gray_cfg_ready),
    .DATA_RGB     (rgb_data),
    .I_data_valid (rgb_valid),
    .I_data_ready (rgb_ready),
    .DATA_LINE    (DATA_LINE),
    .O_data_valid (O_data_valid),
    .O_data_ready (O_data_ready)
);

endmodule
