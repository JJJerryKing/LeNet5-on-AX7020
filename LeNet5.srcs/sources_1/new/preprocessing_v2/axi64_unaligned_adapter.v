/**
 * @file axi64_unaligned_adapter.v
 * @brief 将任意字节地址的读命令适配为64-bit对齐读命令。
 * @details 命令侧将地址向下对齐到8字节边界，并把首地址偏移加入读取长度；
 *          数据侧丢弃首拍中目标地址之前的字节，将有效数据右移到低位，
 *          同时生成低位连续的字节有效掩码和命令末拍标志。
 * @note 本模块仅允许一条命令在途，读命令长度必须大于0；下游Master须按
 *       mst_cmd_addr和mst_cmd_bytes返回从低地址到高地址排列的连续数据。
 */
module axi64_unaligned_adapter (
    /**
     * @name 时钟与复位接口
     * @brief 所有寄存器在clk上升沿更新，rstn为低有效同步复位。
     * @{
     */
    input             clk,
    input             rstn,
    /** @} */

    /**
     * @name 非对齐读命令接口
     * @brief rd_cmd_valid与rd_cmd_ready握手后接受一条任意地址的字节读命令。
     * @details 命令地址和长度须保持稳定，直至握手完成；长度必须大于0。
     * @{
     */
    input             rd_cmd_valid,
    output            rd_cmd_ready,
    input      [31:0] rd_cmd_addr,
    input      [31:0] rd_cmd_bytes,
    /** @} */

    /**
     * @name 对齐Master命令接口
     * @brief 输出8字节对齐的地址以及包含首地址偏移的读取长度。
     * @details mst_cmd_valid与mst_cmd_ready握手时，本模块同步锁存原命令进度。
     * @{
     */
    output            mst_cmd_valid,
    input             mst_cmd_ready,
    output     [31:0] mst_cmd_addr,
    output     [31:0] mst_cmd_bytes,
    /** @} */

    /**
     * @name Master返回数据接口
     * @brief DATA_IN低位对应对齐地址的低地址字节，背压直接来自输出接口。
     * @{
     */
    input      [63:0] DATA_IN,
    input             I_data_valid,
    output            I_data_ready,
    /** @} */

    /**
     * @name 非对齐数据输出接口
     * @brief DATA_OUT低位始终为命令指定的首个有效字节。
     * @details O_data_keep从最低位连续置位；O_data_last标记原始命令末拍，
     *          rd_done在末拍完成握手后输出一个时钟周期。
     * @{
     */
    output     [63:0] DATA_OUT,
    output     [7:0]  O_data_keep,
    output            O_data_valid,
    input             O_data_ready,
    output            O_data_last,
    output reg        rd_done
    /** @} */
);

/**
 * @name 命令数据进度寄存器
 * @brief skip_bytes仅在首拍保存需要丢弃的低地址字节数，bytes_left保存
 *        原始命令尚未向下游交付的有效字节数。
 * @{
 */
reg [2:0]  skip_bytes;
reg [31:0] bytes_left;
/** @} */

/**
 * @name 当前输出拍有效字节数
 * @brief 取命令剩余字节数与当前输入拍可用字节数中的较小值。
 * @details 首拍可用字节数为8减去地址偏移，后续拍skip_bytes为0。
 * @{
 */
wire [3:0] beat_bytes;
assign beat_bytes = (bytes_left < (32'd8 - skip_bytes)) ?
                    bytes_left[3:0] : (4'd8 - skip_bytes);
/** @} */

/**
 * @brief 将非对齐命令转换成对齐Master命令。
 * @details valid和ready直接透传，保证Master接受命令时本模块在同一周期
 *          锁存首地址偏移和原始有效长度。
 */
assign rd_cmd_ready  = rstn && mst_cmd_ready;
assign mst_cmd_valid = rstn && rd_cmd_valid;
assign mst_cmd_addr  = {rd_cmd_addr[31:3], 3'b000}; ///< AXI读地址向下对齐到8字节边界。
assign mst_cmd_bytes = rd_cmd_bytes + {29'd0, rd_cmd_addr[2:0]}; ///< 扩展长度覆盖首拍被丢弃字节。

/**
 * @brief 对齐并标记Master返回的数据。
 * @details 首拍按地址偏移右移，后续拍skip_bytes为0而直接透传；输入背压
 *          与输出背压保持一致，不在适配器内部增加数据缓存。
 */
assign DATA_OUT     = DATA_IN >> {skip_bytes, 3'b000}; ///< 将命令首字节移动到DATA_OUT最低位。
assign O_data_keep  = (9'd1 << beat_bytes) - 9'd1; ///< 生成从bit0开始连续置位的有效掩码。
assign O_data_valid = rstn && (bytes_left != 32'd0) && I_data_valid;
assign I_data_ready = rstn && (bytes_left != 32'd0) && O_data_ready; ///< 将输出背压直接传递给Master。
assign O_data_last  = bytes_left <= (32'd8 - skip_bytes); ///< 当前拍能够交付全部剩余有效字节。

/**
 * @brief 维护首拍偏移和命令剩余字节数。
 * @details 两个寄存器在命令握手和数据握手时使用相同更新条件，因此放在
 *          同一个时序块中；首拍完成后清零偏移，后续数据无需再次移位。
 */
always @(posedge clk) begin
    if (!rstn) begin
        skip_bytes <= 3'd0;
        bytes_left <= 32'd0;
    end else if (rd_cmd_valid && rd_cmd_ready) begin
        skip_bytes <= rd_cmd_addr[2:0]; ///< 保存首个有效字节在对齐数据拍内的偏移。
        bytes_left <= rd_cmd_bytes;
    end else if (O_data_valid && O_data_ready) begin
        skip_bytes <= 3'd0; ///< 仅首拍需要丢弃地址偏移之前的字节。
        if (O_data_last)
            bytes_left <= 32'd0;
        else
            bytes_left <= bytes_left - beat_bytes;
    end
end

/**
 * @brief 生成原始非对齐命令完成脉冲。
 * @details 仅在命令末拍被下游实际接收时置位，输出阻塞期间不会提前完成。
 */
always @(posedge clk) begin
    if (!rstn)
        rd_done <= 1'b0;
    else
        rd_done <= O_data_valid && O_data_ready && O_data_last; ///< 完成脉冲保持一个时钟周期。
end

endmodule
