/*
 * Copyright (C)2014-2015 AQUAXIS TECHNOLOGY.
 *  Don't remove this header. 
 * When you use this source, there is a need to inherit this header.
 *
 * License
 *  For no commercial -
 *   License:     The Open Software License 3.0
 *   License URI: http://www.opensource.org/licenses/OSL-3.0
 *
 *  For commmercial -
 *   License:     AQUAXIS License 1.0
 *   License URI: http://www.aquaxis.com/licenses
 *
 * For further information please contact.
 *	URI:    http://www.aquaxis.com/
 *	E-Mail: info(at)aquaxis.com
 */

/**
 * @file aq_axi_master_v2.v
 * @brief 64-bit只读AXI Master，将字节长度读命令转换为突发数据流。
 * @details 单次仅保留一个在途突发，每个突发最多256拍且不跨4 KiB边界。
 *          数据直接传递给下游，背压通过RREADY传播至AXI从设备。
 * @note 由ALINX参考aq_axi_master.v改造，保留原版权与许可头。
 *       命令地址须8字节对齐，长度须大于0，且覆盖的完整数据拍均可读取。
 *       本版本仅处理正常AXI返回，不增加响应错误和超时处理。
 */
module aq_axi_master_v2 (
    /**
     * @name 时钟与复位接口
     * @brief 所有状态在ACLK上升沿更新，ARESETN为低有效同步复位。
     * @{
     */
    input             ACLK,
    input             ARESETN,
    /** @} */

    /**
     * @name 本地读命令接口
     * @brief rd_cmd_valid与rd_cmd_ready握手后锁存地址和有效字节数。
     * @details 命令提交前须保持地址、长度和valid，直至握手完成。
     * @{
     */
    input             rd_cmd_valid,
    output            rd_cmd_ready,
    input      [31:0] rd_cmd_addr,
    input      [31:0] rd_cmd_bytes,
    /** @} */

    /**
     * @name 本地读数据接口
     * @brief 每次O_data_valid与O_data_ready握手交付一个64-bit数据字。
     * @details 低地址字节位于低位，keep标记连续低位有效字节；
     *          O_data_last表示整条命令末拍，rd_done在该拍握手后输出一周期。
     * @{
     */
    output     [63:0] DATA_OUT,
    output     [7:0]  O_data_keep,
    output            O_data_valid,
    input             O_data_ready,
    output            O_data_last,
    output reg        rd_done,
    /** @} */

    /**
     * @name AXI读地址通道
     * @brief 使用64-bit INCR突发，地址等待握手期间保持稳定。
     * @{
     */
    output     [0:0]  M_AXI_ARID,
    output     [31:0] M_AXI_ARADDR,
    output     [7:0]  M_AXI_ARLEN,
    output     [2:0]  M_AXI_ARSIZE,
    output     [1:0]  M_AXI_ARBURST,
    output            M_AXI_ARLOCK,
    output     [3:0]  M_AXI_ARCACHE,
    output     [2:0]  M_AXI_ARPROT,
    output     [3:0]  M_AXI_ARQOS,
    output     [0:0]  M_AXI_ARUSER,
    output            M_AXI_ARVALID,
    input             M_AXI_ARREADY,
    /** @} */

    /**
     * @name AXI读数据通道
     * @brief RLAST标记单个突发末拍，RREADY由本地接收能力决定。
     * @details 单一ID读取；保留RID、RRESP和RUSER端口，不参与本版本控制。
     * @{
     */
    input      [0:0]  M_AXI_RID,
    input      [63:0] M_AXI_RDATA,
    input      [1:0]  M_AXI_RRESP,
    input             M_AXI_RLAST,
    input      [0:0]  M_AXI_RUSER,
    input             M_AXI_RVALID,
    output            M_AXI_RREADY
    /** @} */
);

/**
 * @name 读事务状态
 * @brief 命令接收、突发地址提交和突发数据传输共使用3个状态。
 * @{
 */
localparam S_IDLE = 2'd0;
localparam S_ADDR = 2'd1;
localparam S_DATA = 2'd2;
reg [1:0] state;
/** @} */

/**
 * @name 命令进度寄存器
 * @brief 地址与剩余有效字节数在命令握手时锁存，在数据握手时同时更新。
 * @{
 */
reg [31:0] rd_addr;
reg [31:0] bytes_left;
/** @} */

/**
 * @brief 计算当前突发的AXI长度编码。
 * @param addr 当前突发起始字节地址，须8字节对齐。
 * @param bytes 整条命令尚未交付的有效字节数，须大于0。
 * @return 突发拍数减1，范围为0～255。
 * @details 取剩余拍数、256拍上限和4 KiB边界容量中的最小值。
 */
function [7:0] burst_len;
    input [31:0] addr;
    input [31:0] bytes;
    reg [31:0] beats; ///< 剩余有效字节需要的完整64-bit拍数。
    reg [9:0] boundary; ///< 距下一4 KiB边界的拍数，最大512。
    begin
        beats = (bytes >> 3) + {31'd0, (|bytes[2:0])}; ///< 向上取整且不使用可能溢出的bytes+7。
        boundary = (32'd4096 - {20'd0, addr[11:0]}) >> 3;
        if (beats > 32'd256)
            beats = 32'd256;
        if (beats > boundary)
            beats = boundary;
        burst_len = beats - 32'd1; ///< AXI的ARLEN编码为突发拍数减1。
    end
endfunction

/**
 * @brief 根据当前状态生成命令接收条件及AXI读地址。
 * @details S_ADDR期间地址和剩余长度不更新，因此ARVALID等待期间
 *          ARADDR、ARLEN及其余地址属性均保持稳定。
 */
assign rd_cmd_ready  = ARESETN && (state == S_IDLE);
assign M_AXI_ARVALID = ARESETN && (state == S_ADDR);
assign M_AXI_ARADDR  = rd_addr;
assign M_AXI_ARLEN   = burst_len(rd_addr, bytes_left);
assign M_AXI_ARID    = 1'b0;
assign M_AXI_ARSIZE  = 3'd3; ///< 每拍读取8字节。
assign M_AXI_ARBURST = 2'b01; ///< INCR地址递增突发。
assign M_AXI_ARLOCK  = 1'b0;
assign M_AXI_ARCACHE = 4'b0011;
assign M_AXI_ARPROT  = 3'd0;
assign M_AXI_ARQOS   = 4'd0;
assign M_AXI_ARUSER  = 1'b0;

/**
 * @brief 直接输出AXI返回数据，将下游背压传递至RREADY。
 * @details keep和last仅在O_data_valid为高时有效；最后一拍不足8字节时，
 *          仍读取完整64-bit数据字，仅将有效低位字节交付给下游。
 */
assign DATA_OUT     = M_AXI_RDATA;
assign O_data_valid = ARESETN && (state == S_DATA) && M_AXI_RVALID;
assign M_AXI_RREADY = ARESETN && (state == S_DATA) && O_data_ready; ///< 不等待RVALID才拉高ready。
assign O_data_keep  = (bytes_left >= 32'd8) ? 8'hFF :
                     ((9'd1 << bytes_left[2:0]) - 9'd1);
assign O_data_last  = (bytes_left <= 32'd8); ///< 整条命令末拍，与突发RLAST含义不同。

/**
 * @brief 管理命令接收、地址提交和数据传输阶段。
 * @details 当前突发全部接收后才提交下一个突发，依赖正常AXI返回的RLAST。
 *          状态仅在相应握手成立时推进。
 */
always @(posedge ACLK) begin
    if (!ARESETN) begin
        state <= S_IDLE;
    end else begin
        case (state)
            S_IDLE: begin
                if (rd_cmd_valid && rd_cmd_ready)
                    state <= S_ADDR;
            end
            S_ADDR: begin
                if (M_AXI_ARVALID && M_AXI_ARREADY)
                    state <= S_DATA;
            end
            S_DATA: begin
                if (O_data_valid && O_data_ready) begin
                    if (bytes_left <= 32'd8)
                        state <= S_IDLE; ///< 最后一个有效数据字已经交付。
                    else if (M_AXI_RLAST)
                        state <= S_ADDR; ///< 当前突发结束，使用更新后的地址提交下一突发。
                end
            end
        endcase
    end
end

/**
 * @brief 同步更新下一数据字地址与剩余有效字节数。
 * @details 两个寄存器更新条件一致；每次数据握手地址增加8，
 *          剩余字节数减少最多8，末拍后归零。
 */
always @(posedge ACLK) begin
    if (!ARESETN) begin
        rd_addr    <= 32'd0;
        bytes_left <= 32'd0;
    end else if (rd_cmd_valid && rd_cmd_ready) begin
        rd_addr    <= rd_cmd_addr;
        bytes_left <= rd_cmd_bytes;
    end else if (O_data_valid && O_data_ready) begin
        rd_addr <= rd_addr + 32'd8;
        if (bytes_left > 32'd8)
            bytes_left <= bytes_left - 32'd8;
        else
            bytes_left <= 32'd0; ///< 最后一拍只扣除实际剩余的有效字节。
    end
end

/**
 * @brief 在整条命令最后一拍被接收后产生一周期完成脉冲。
 * @details 下游阻塞时不会提前完成；与返回S_IDLE在同一时钟沿更新。
 */
always @(posedge ACLK) begin
    if (!ARESETN)
        rd_done <= 1'b0;
    else
        rd_done <= O_data_valid && O_data_ready && (bytes_left <= 32'd8);
end

endmodule

