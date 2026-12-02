/**
 * @file preprocessing_v2.v
 * @brief 自主消费DDR描述符环并生成28x28灰度行。
 * @details 配置阶段输入宽高；配置确认期间PS先将input_addr改成生产索引，
 *          再撤销valid。此后PL依次读取8字节描述符及非对齐payload，无需PS握手。
 * @note PS必须保证描述符按原始TCP字节顺序提交、长度大于0，并且一帧描述符
 *       的总有效长度严格等于width乘height乘3。
 */
module preprocessing_v2 (
    /**
     * @name 时钟与复位接口
     * @brief 控制逻辑、AXI读取和图像流水线共用clk及低有效同步复位rstn。
     * @{
     */
    input              clk,
    input              rstn,
    /** @} */

    /**
     * @name 配置与描述符输入接口
     * @brief 配置阶段输入宽高；处理阶段input_addr为生产索引，input_len[28]请求停止。
     * @details 配置接受后ready拉低，PS须先发布生产索引，再撤销valid。
     * @{
     */
    input              I_data_valid,
    output             I_data_ready,
    input      [31:0]  input_addr,
    input      [28:0]  input_len,
    /** @} */

    /**
     * @name 描述符完成接口
     * @brief 每当一个描述符的全部有效字节被RGB解包器接收后递增一次。
     * @details 新帧配置握手时清零；dma_idle确认停止后所有AXI命令已排空，
     *          dma_fault锁存异常，axi_err_count统计实际握手的异常响应拍数。
     * @{
     */
    output reg [31:0]  completed_desc,
    output            dma_idle,
    output reg        dma_fault,
    output reg [31:0] axi_err_count,
    /** @} */

    /**
     * @name 灰度行输出接口
     * @brief 每次O_data_valid与O_data_ready握手交付一行，一帧固定输出28行。
     * @details 每个像素占13-bit，第0列位于最低位，8-bit灰度值零扩展。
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
     * @brief 写数据请求固定为空闲，不向DDR发起写事务。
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
     * @brief 地址、突发长度和握手由64-bit只读AXI Master管理。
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
     * @brief 每拍传输64-bit，低地址字节位于低位，背压反向传递至RREADY。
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
 * @name 描述符环参数
 * @brief 与PS及链接脚本一致，256个8字节描述符放在独立非缓存DDR段。
 * @{
 */
localparam [31:0] DESC_BASE = 32'h3FF00000;
/** @} */

/**
 * @name 自主读取状态
 * @brief 描述符与payload串行复用同一个AXI Master。
 * @{
 */
localparam S_IDLE        = 3'd0;
localparam S_CFG_ACK     = 3'd1;
localparam S_WAIT_DESC   = 3'd2;
localparam S_DESC_CMD    = 3'd3;
localparam S_DESC_DATA   = 3'd4;
localparam S_PAY_CMD     = 3'd5;
localparam S_PAY_DATA    = 3'd6;
reg [2:0] state;
/** @} */

/**
 * @name 描述符及命令进度
 * @brief desc低32位为地址、高32位为长度，frame_left检查描述符长度。
 * @{
 */
reg [63:0] desc;
reg [31:0] frame_left;
wire       desc_ok;
/** @} */

/**
 * @name 非对齐适配器命令连接
 * @brief payload_cmd接口经复用后与描述符直读命令共用AXI Master。
 * @{
 */
wire        axi_cmd_valid;
wire        axi_cmd_ready;
wire [31:0] axi_cmd_addr;
wire [31:0] axi_cmd_bytes;
wire        payload_cmd_valid;
wire        payload_cmd_ready;
wire [31:0] payload_cmd_addr;
wire [31:0] payload_cmd_bytes;
wire        payload_ready;
/** @} */

/**
 * @name AXI Master原始数据连接
 * @brief AXI Master输出对齐的64-bit数据，适配器通过axi_ready传递下游背压。
 * @{
 */
wire [63:0] axi_data;
wire        axi_valid;
wire        axi_ready;
/** @} */

/**
 * @name 描述符有效数据连接
 * @brief 适配器输出从描述符首地址开始的连续字节及低位连续有效掩码。
 * @{
 */
wire [63:0] desc_data;
wire [7:0]  desc_keep;
wire        desc_valid;
wire        desc_done;
/** @} */

/**
 * @name 图像流水线连接
 * @brief RGB解包器将连续字节流转换为像素流，最近邻模块输出28像素灰度行。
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
 * @brief 配置握手、描述符合法性及停止确认。
 * @details 停止或故障期间不接受新命令，已接受命令的返回数据直接排空。
 */
assign I_data_ready = rstn && (state == S_IDLE) && gray_cfg_ready &&
                      !input_len[28] && !dma_fault;
assign desc_ok = (desc[63:32] != 32'd0) &&
                 (desc[63:32] <= frame_left) &&
                 (desc[31:0] >= 32'h00100000) &&
                 ({1'b0, desc[31:0]} + {1'b0, desc[63:32]} <=
                  {1'b0, DESC_BASE}); ///< 同时检查长度、DDR范围和地址加法溢出。
assign dma_idle = rstn && (input_len[28] || dma_fault) && axi_cmd_ready; ///< Master就绪表示整条读命令已排空。

/**
 * @brief 自主读取环中已发布的描述符及payload。
 * @details 只在配置时等待valid撤销；描述符之间不等待任何PS握手。
 */
always @(posedge clk) begin
    if (!rstn) begin
        state <= S_IDLE;
    end else begin
        case (state)
            S_IDLE: begin
                if (I_data_valid && I_data_ready)
                    state <= S_CFG_ACK; ///< 配置由最近邻模块在同一握手沿锁存。
            end
            S_CFG_ACK: begin
                if (!I_data_valid)
                    state <= S_WAIT_DESC; ///< valid撤销后才允许解释首个描述符。
            end
            S_WAIT_DESC: begin
                if ((frame_left == 32'd0) && gray_cfg_ready && unpack_empty)
                    state <= S_IDLE;
                else if (!input_len[28] && !dma_fault &&
                         (frame_left != 32'd0) &&
                         (completed_desc != input_addr))
                    state <= S_DESC_CMD;
            end
            S_DESC_CMD: begin
                if (axi_cmd_valid && axi_cmd_ready)
                    state <= S_DESC_DATA;
            end
            S_DESC_DATA: begin
                if (axi_valid && axi_ready)
                    state <= S_PAY_CMD;
            end
            S_PAY_CMD: begin
                if (payload_cmd_valid && payload_cmd_ready)
                    state <= S_PAY_DATA;
            end
            S_PAY_DATA: begin
                if (desc_done)
                    state <= S_WAIT_DESC;
            end
            default: state <= S_IDLE;
        endcase
    end
end

/**
 * @brief 在相同握手条件下维护完成索引和剩余帧字节数。
 * @details 只有payload末拍进入PL后才递增完成索引。
 */
always @(posedge clk) begin
    if (!rstn) begin
        completed_desc <= 32'd0;
        frame_left <= 32'd0;
    end else if ((state == S_IDLE) && I_data_valid && I_data_ready) begin
        completed_desc <= 32'd0;
        frame_left <= input_addr * {3'd0, input_len} * 32'd3;
    end else if (desc_done) begin
        completed_desc <= completed_desc + 32'd1; ///< 末拍已存入PL，原pbuf可以由PS释放。
        frame_left <= frame_left - desc[63:32];
    end
end

/**
 * @brief 锁存单拍返回的8字节描述符。
 */
always @(posedge clk) begin
    if (!rstn)
        desc <= 64'd0;
    else if ((state == S_DESC_DATA) && axi_valid && axi_ready)
        desc <= axi_data;
end

/**
 * @brief 累计AXI异常响应拍数，复位前保持统计。
 */
always @(posedge clk) begin
    if (!rstn)
        axi_err_count <= 32'd0;
    else if (m_axi_ddr_RVALID && m_axi_ddr_RREADY &&
             (m_axi_ddr_RRESP != 2'b00))
        axi_err_count <= axi_err_count + 32'd1;
end

/**
 * @brief 锁存AXI、描述符及生产索引异常，禁止后续命令。
 */
always @(posedge clk) begin
    if (!rstn)
        dma_fault <= 1'b0;
    else if ((m_axi_ddr_RVALID && m_axi_ddr_RREADY &&
              (m_axi_ddr_RRESP != 2'b00)) ||
             ((state == S_PAY_CMD) && !desc_ok) ||
             ((state == S_WAIT_DESC) &&
              (input_addr - completed_desc > 32'd256)))
        dma_fault <= 1'b1;
end

/**
 * @brief 选择描述符直读或适配器payload命令，并分流返回数据。
 */
assign axi_cmd_valid = (state == S_DESC_CMD) ?
                       (!input_len[28] && !dma_fault) : payload_cmd_valid;
assign axi_cmd_addr = (state == S_DESC_CMD) ?
                      DESC_BASE + {21'd0, completed_desc[7:0], 3'd0} :
                      payload_cmd_addr;
assign axi_cmd_bytes = (state == S_DESC_CMD) ? 32'd8 : payload_cmd_bytes;
assign payload_cmd_ready = (state == S_PAY_CMD) && axi_cmd_ready;
assign axi_ready = ((state == S_DESC_DATA) || input_len[28] || dma_fault) ?
                   1'b1 : payload_ready; ///< 故障时排空数据，不能阻塞已发出的AXI事务。

/**
 * @brief 将未使用的AXI写通道固定为空闲。
 * @details 本设计只从DDR读取pbuf内容，不向DDR写入任何数据。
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
 * @brief 将任意地址的pbuf描述符转换为8字节对齐读命令和连续有效字节流。
 * @details 描述符已由控制器读取，适配器只处理payload字节。
 */
axi64_unaligned_adapter u_unaligned (
    .clk            (clk),
    .rstn           (rstn),
    .rd_cmd_valid   ((state == S_PAY_CMD) && desc_ok &&
                     !input_len[28] && !dma_fault),
    .rd_cmd_ready   (),
    .rd_cmd_addr    (desc[31:0]),
    .rd_cmd_bytes   (desc[63:32]),
    .mst_cmd_valid  (payload_cmd_valid),
    .mst_cmd_ready  (payload_cmd_ready),
    .mst_cmd_addr   (payload_cmd_addr),
    .mst_cmd_bytes  (payload_cmd_bytes),
    .DATA_IN        (axi_data),
    .I_data_valid   ((state == S_PAY_DATA) && axi_valid &&
                     !input_len[28] && !dma_fault),
    .I_data_ready   (payload_ready),
    .DATA_OUT       (desc_data),
    .O_data_keep    (desc_keep),
    .O_data_valid   (desc_valid),
    .O_data_ready   (unpack_ready),
    .O_data_last    (),
    .rd_done        (desc_done)
);

/**
 * @brief 将适配器生成的对齐命令转换为AXI突发读取。
 * @details AXI Master保持单命令、单突发在途，返回数据和背压通过适配器连接
 *          至RGB解包器；Master自身的keep、last和done由适配器重新生成。
 */
aq_axi_master_v2 u_axi (
    .ACLK          (clk),
    .ARESETN       (rstn),
    .rd_cmd_valid  (axi_cmd_valid),
    .rd_cmd_ready  (axi_cmd_ready),
    .rd_cmd_addr   (axi_cmd_addr),
    .rd_cmd_bytes  (axi_cmd_bytes),
    .DATA_OUT      (axi_data),
    .O_data_keep   (),
    .O_data_valid  (axi_valid),
    .O_data_ready  (axi_ready),
    .O_data_last   (),
    .rd_done       (),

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
 * @brief 将跨描述符连续的字节流解包为RGB888像素流。
 * @details 解包缓存不在描述符边界清零，因此任意pbuf分段位置都不会破坏
 *          三字节像素边界；最近邻模块的背压经适配器传递到AXI RREADY。
 */
axi64_rgb888_unpack_v2 u_unpack (
    .clk          (clk),
    .rstn         (rstn),
    .DATA_IN      (desc_data),
    .I_data_keep  (desc_keep),
    .I_data_valid (desc_valid),
    .I_data_ready (unpack_ready),
    .DATA_RGB     (rgb_data),
    .O_data_valid (rgb_valid),
    .O_data_ready (rgb_ready),
    .empty        (unpack_empty)
);

/**
 * @brief 在配置握手时锁存图片尺寸，并将RGB像素缩放、灰度化为28像素行。
 * @details input_addr和input_len只在S_IDLE配置握手时解释为宽高；源图最后
 *          一个像素被接收后gray_cfg_ready恢复，驱动控制器结束当前帧。
 */
nearest_gray_v2 u_gray (
    .clk          (clk),
    .rstn         (rstn),
    .src_width    (input_addr),
    .src_height   ({3'd0, input_len}),
    .cfg_valid    ((state == S_IDLE) && I_data_valid && I_data_ready),
    .cfg_ready    (gray_cfg_ready),
    .DATA_RGB     (rgb_data),
    .I_data_valid (rgb_valid),
    .I_data_ready (rgb_ready),
    .DATA_LINE    (DATA_LINE),
    .O_data_valid (O_data_valid),
    .O_data_ready (O_data_ready)
);

endmodule
