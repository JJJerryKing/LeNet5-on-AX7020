/**
 * @file preprocessing_v2.v
 * @brief 从固定DDR地址读取RGB888图片，预处理后向LeNet逐行输出。
 * @details 参数头读取、图片读取和流水线排空共使用5个状态。
 *          参数头首拍锁存尺寸，末拍握手时同时配置最近邻模块。
 * @note PS须保证28 < width <= 1920、28 < height <= 1080，
 *       启动前刷新DDR缓存，处理期间保持参数和图片不变。
 * @note aq_axi_master_v2通过本地读命令和64-bit数据流接口连接本控制器。
 */
module preprocessing_v2 #(
    /**
     * @brief DDR固定基址，须8字节对齐；前16字节为参数头，随后为RGB888。
     */
    parameter [31:0] DDR_BASE_ADDR = 32'h1000_0000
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
     * @brief I_data_valid与I_data_ready同时为高时接受固定DDR地址中的一帧。
     * @{
     */
    input              I_data_valid,
    output             I_data_ready,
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
 * @name 整帧处理状态
 * @brief 参数头接收兼顾最近邻配置，图片处理兼顾流水线排空。
 * @{
 */
localparam S_IDLE     = 3'd0;
localparam S_HDR_CMD  = 3'd1;
localparam S_HDR_DATA = 3'd2;
localparam S_IMG_CMD  = 3'd3;
localparam S_RUN      = 3'd4;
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
 * @name 图片读完成记录
 * @brief 保存读完成脉冲，等待解包和最近邻模块排空。
 * @{
 */
reg rd_done_seen;
/** @} */

/**
 * @name AXI Master本地读接口
 * @brief 命令长度以字节计；rd_last标记整条命令末拍，而非单个突发末拍。
 * @{
 */
wire [31:0] img_bytes;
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
 * @brief 按当前阶段生成读命令及返回数据接收条件。
 * @details 参数头固定16字节，合法最大图片为6220800字节，长度用32-bit保存。
 *          参数头末拍与最近邻配置同步握手，省去独立配置状态和头部计数器。
 */
assign I_data_ready = rstn && (state == S_IDLE);
assign img_bytes    = src_width * src_height * 32'd3;
assign rd_cmd_valid = rstn && ((state == S_HDR_CMD) || (state == S_IMG_CMD));
assign rd_cmd_addr  = (state == S_HDR_CMD) ? DDR_BASE_ADDR : DDR_BASE_ADDR + 32'd16;
assign rd_cmd_bytes = (state == S_HDR_CMD) ? 32'd16 : img_bytes;
assign rd_ready     = rstn &&
                      ((state == S_HDR_DATA) ? (!rd_last || gray_cfg_ready) :
                       (state == S_RUN) ? unpack_ready : 1'b0); ///< 头部末拍等待配置就绪，图片数据接受解包器背压。

/**
 * @brief 推进整帧读取与处理阶段。
 * @details S_RUN在AXI读完后继续等待已缓存数据处理完成，不设独立排空状态。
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
                    state <= S_IMG_CMD; ///< 参数头末拍与最近邻配置在同一时钟沿完成。
            end
            S_IMG_CMD: begin
                if (rd_cmd_valid && rd_cmd_ready)
                    state <= S_RUN;
            end
            S_RUN: begin
                if (rd_done_seen && unpack_empty && gray_cfg_ready)
                    state <= S_IDLE; ///< 读命令结束且全部源像素处理完成后接受下一帧。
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
 * @brief 记录图片读完成脉冲，图片命令提交阶段清除旧记录。
 * @details AXI读完不代表缓存排空，记录保持到下一次图片读取。
 */
always @(posedge clk) begin
    if (!rstn)
        rd_done_seen <= 1'b0;
    else if (state == S_IMG_CMD)
        rd_done_seen <= 1'b0; ///< 排除参数头读取及上一帧留下的完成状态。
    else if ((state == S_RUN) && rd_done)
        rd_done_seen <= 1'b1;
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
    .I_data_valid ((state == S_RUN) && rd_valid),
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
