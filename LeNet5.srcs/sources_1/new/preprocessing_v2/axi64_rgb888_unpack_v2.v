/**
 * @file axi64_rgb888_unpack_v2.v
 * @brief 将64-bit小端字节流解包为RGB888像素流。
 * @details 输入字节追加到缓存尾部，每次输出握手移除缓存头部的3字节。
 *          支持RGB像素跨输入拍拼接，以及输入和输出同时握手。
 * @note 上游须提供从最低位连续有效且非零的I_data_keep；
 *       每帧有效字节总数须为3的整数倍，帧边界由上层控制器管理。
 */
module axi64_rgb888_unpack_v2 (
    /**
     * @name 时钟与复位接口
     * @brief 所有状态在clk上升沿更新，rstn为低有效同步复位。
     * @{
     */
    input             clk,
    input             rstn,
    /** @} */

    /**
     * @name 64-bit输入数据接口
     * @brief I_data_valid与I_data_ready同时为高时接收一拍。
     * @details DATA_IN低位对应低地址字节；I_data_keep允许值为
     *          01、03、07、0F、1F、3F、7F、FF，通常仅末拍不足8字节。
     * @{
     */
    input      [63:0] DATA_IN,
    input      [7:0]  I_data_keep,
    input             I_data_valid,
    output            I_data_ready,
    /** @} */

    /**
     * @name RGB888输出数据接口
     * @brief O_data_valid与O_data_ready同时为高时输出一个像素。
     * @details DATA_RGB的[7:0]为R、[15:8]为G、[23:16]为B；
     *          输出有效且下游未准备好时，当前像素与valid保持稳定。
     * @{
     */
    output     [23:0] DATA_RGB,
    output            O_data_valid,
    input             O_data_ready,
    /** @} */

    /**
     * @name 缓存状态接口
     * @brief empty为高表示没有尚未输出的有效字节。
     * @note empty不表示上游读命令已完成，整帧结束条件由上层组合判断。
     * @{
     */
    output            empty
    /** @} */
);

/**
 * @name 字节缓存寄存器
 * @brief 低位保存最早到达的字节，输入追加到有效数据尾部。
 * @{
 */
reg [127:0] byte_buf; ///< 保存尚未输出的字节，最低24位为下一个RGB像素。
/** @} */

/**
 * @name 缓存占用计数
 * @brief 记录尚未输出的有效字节数，用于握手生成和缓存尾部定位。
 * @details 输入仅在计数不大于7时被接受，追加8字节后最多保存15字节。
 * @{
 */
reg [3:0]   byte_cnt; ///< 缓存有效字节数，范围为0～15。
/** @} */

/**
 * @name 输入字节数解码信号
 * @brief 由I_data_keep组合解码得到当前输入拍的有效字节数。
 * @{
 */
reg [3:0] in_bytes; ///< 仅在输入握手时参与缓存计数更新。
/** @} */

/**
 * @brief 根据缓存占用量生成数据、握手与排空状态。
 * @details 输入握手只追加字节；只有输出握手才移除当前像素，
 *          因此输出阻塞期间允许继续接收数据而不会覆盖当前像素。
 */
assign DATA_RGB     = byte_buf[23:0];           ///< 取最早到达的R、G、B三个字节。
assign I_data_ready = rstn && (byte_cnt <= 4'd7); ///< 为一次完整8字节输入保留空间。
assign O_data_valid = rstn && (byte_cnt >= 4'd3); ///< 至少缓存3字节才有完整像素。
assign empty        = (byte_cnt == 4'd0);        ///< 排空状态包含不足一个像素的残留字节判断。

/**
 * @brief 将连续低位有效掩码转换为输入有效字节数。
 * @note 非法掩码解码为0；本模块不提供掩码错误上报功能。
 */
always @(*) begin
    case (I_data_keep)
        8'h01: in_bytes = 4'd1;
        8'h03: in_bytes = 4'd2;
        8'h07: in_bytes = 4'd3;
        8'h0F: in_bytes = 4'd4;
        8'h1F: in_bytes = 4'd5;
        8'h3F: in_bytes = 4'd6;
        8'h7F: in_bytes = 4'd7;
        8'hFF: in_bytes = 4'd8;
        default: in_bytes = 4'd0;
    endcase
end

/**
 * @brief 在指定字节偏移处追加一个64-bit输入数据字。
 * @param buf_in 追加前的缓存内容。
 * @param word_in 本次输入的数据字。
 * @param offset 缓存尾部的字节偏移，即追加前的有效字节数。
 * @return 追加数据后的128-bit缓存内容。
 * @note 末拍高位无效字节也写入缓存，但不计入byte_cnt，因而不会被输出。
 */
function [127:0] append_word;
    input [127:0] buf_in;
    input [63:0]  word_in;
    input [3:0]   offset;
    begin
        append_word = buf_in;
        append_word[offset*8 +: 64] = word_in; ///< 将字节偏移换算为位偏移，覆盖写入连续8字节。
    end
endfunction

/**
 * @brief 根据输入、输出握手更新字节缓存内容。
 * @details 分别处理只接收、只输出和同时收发；无握手时保持寄存器。
 *          同时收发时先移除一个像素，再在剩余字节后追加输入数据。
 */
always @(posedge clk) begin
    if (!rstn) begin
        byte_buf <= 128'd0;
    end else begin
        case ({I_data_valid && I_data_ready,
               O_data_valid && O_data_ready})
            2'b10: begin
                byte_buf <= append_word(byte_buf, DATA_IN, byte_cnt); ///< 只接收，原有有效字节保持不动。
            end
            2'b01: begin
                byte_buf <= byte_buf >> 24; ///< 只输出，移除已经握手的RGB像素。
            end
            2'b11: begin
                byte_buf <= append_word(byte_buf >> 24,
                                        DATA_IN, byte_cnt - 4'd3); ///< 在移除当前像素后的缓存尾部追加数据。
            end
            default: begin
                // 无握手，缓存内容保持不变。
            end
        endcase
    end
end

/**
 * @brief 根据输入、输出握手更新缓存有效字节数。
 * @details 与字节缓存使用相同的握手组合；同时收发时合并计算增减量，
 *          两个时序块均使用更新前的byte_cnt，保持数据位置和计数一致。
 */
always @(posedge clk) begin
    if (!rstn) begin
        byte_cnt <= 4'd0;
    end else begin
        case ({I_data_valid && I_data_ready,
               O_data_valid && O_data_ready})
            2'b10: byte_cnt <= byte_cnt + in_bytes; ///< 只计入输入拍的有效字节。
            2'b01: byte_cnt <= byte_cnt - 4'd3; ///< 移除一个RGB888像素。
            2'b11: byte_cnt <= byte_cnt - 4'd3 + in_bytes; ///< 同时收发，统一计算净变化。
            default: begin
                // 无握手，有效字节数保持不变。
            end
        endcase
    end
end

endmodule
