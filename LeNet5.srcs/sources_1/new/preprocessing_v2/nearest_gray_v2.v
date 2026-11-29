/**
 * @file nearest_gray_v2.v
 * @brief 将RGB888像素流按最近邻缩小为28x28灰度图，逐行输出。
 * @details 使用商余数递推生成源采样坐标，不保存坐标表。
 *          每行缓存28个13-bit像素，行输出阻塞时停止接收源像素。
 * @note 上层须保证28 <= src_width <= 1920、28 <= src_height <= 1080。
 *       每帧输入须按行提供src_width * src_height个像素，无行间填充。
 */
module nearest_gray_v2 (
    /**
     * @name 时钟与复位接口
     * @brief clk上升沿更新状态，rstn为低有效同步复位。
     * @{
     */
    input              clk,
    input              rstn,
    /** @} */

    /**
     * @name 帧配置接口
     * @brief cfg_valid与cfg_ready同时为高时锁存尺寸并开始处理。
     * @details 尺寸为32-bit无符号整数，仅在配置握手时需要有效。
     *          全部源像素消费完成后恢复cfg_ready。
     * @{
     */
    input      [31:0]  src_width,
    input      [31:0]  src_height,
    input              cfg_valid,
    output             cfg_ready,
    /** @} */

    /**
     * @name RGB888输入接口
     * @brief 每次I_data_valid与I_data_ready握手接收一个源像素。
     * @details DATA_RGB的[7:0]为R、[15:8]为G、[23:16]为B。
     * @{
     */
    input      [23:0]  DATA_RGB,
    input              I_data_valid,
    output             I_data_ready,
    /** @} */

    /**
     * @name 灰度行输出接口
     * @brief 每次O_data_valid与O_data_ready握手交付一行，共28行。
     * @details 第col列位于DATA_LINE[col*13 +: 13]，灰度值零扩展到13-bit。
     *          O_data_valid为高且下游阻塞时，输出数据保持不变。
     * @{
     */
    output reg [363:0] DATA_LINE,
    output reg         O_data_valid,
    input              O_data_ready
    /** @} */
);

/**
 * @name 帧处理状态
 * @brief busy覆盖整张源图的消费过程。
 * @{
 */
reg        busy;
/** @} */

/**
 * @name 帧配置参数
 * @brief 尺寸、步长和余数仅在配置握手时锁存，整帧保持不变。
 * @{
 */
reg [10:0] width;
reg [10:0] height;
reg [6:0]  x_step;
reg [6:0]  y_step;
reg [4:0]  x_rem;
reg [4:0]  y_rem;
/** @} */

/**
 * @name 源图坐标
 * @brief 仅在像素输入握手时推进，包括被丢弃的源像素。
 * @{
 */
reg [10:0] src_x;
reg [10:0] src_y;
/** @} */

/**
 * @name 横向采样状态
 * @brief 选中非末列像素后推进，在配置或行握手时归零。
 * @details err累计余数，达到28时目标坐标额外加1，累加结果最多为54。
 * @{
 */
reg [4:0]  out_col;
reg [10:0] x_target;
reg [5:0]  x_err;
/** @} */

/**
 * @name 输出行计数
 * @brief 配置时归零，每次行输出握手后推进。
 * @{
 */
reg [5:0]  out_row; ///< 0～27为输出行号，28表示全部行已交付。
/** @} */

/**
 * @name 纵向采样状态
 * @brief 配置时归零，前27次行握手后推进下一源采样行。
 * @{
 */
reg [10:0] y_target;
reg [5:0]  y_err;
/** @} */

/**
 * @brief 计算带四舍五入的灰度加权和。
 * @details 系数为77、150、29，和为256；最大加权和65408，16-bit足够。
 */
wire [15:0] gray_sum;
assign gray_sum = 16'd77  * DATA_RGB[7:0] +
                  16'd150 * DATA_RGB[15:8] +
                  16'd29  * DATA_RGB[23:16] + 16'd128; ///< 高8位为最终灰度值。

/**
 * @brief 根据帧状态和待输出行生成配置与像素接收条件。
 * @details 行有效期间禁止接收像素，避免覆盖当前行缓存。
 */
assign cfg_ready    = rstn && !busy;
assign I_data_ready = rstn && busy && !O_data_valid; ///< 将行输出阻塞传播至上游解包器。

/**
 * @brief 合并像素握手、输出行范围和目标坐标判断，生成采样使能。
 * @details 该条件同时用于灰度行写入、横向递推和行有效标志更新。
 */
wire sample_en;
assign sample_en = I_data_valid && I_data_ready &&
                   (out_row < 6'd28) &&
                   (src_y == y_target) && (src_x == x_target);

/**
 * @brief 配置握手时锁存图片尺寸及最近邻递推参数。
 * @details 常数除法和取余仅用于配置参数，整帧内不改变这些寄存器。
 */
always @(posedge clk) begin
    if (!rstn) begin
        width  <= 11'd0;
        height <= 11'd0;
        x_step <= 7'd0;
        y_step <= 7'd0;
        x_rem  <= 5'd0;
        y_rem  <= 5'd0;
    end else if (cfg_valid && cfg_ready) begin
        width  <= src_width[10:0]; ///< 上层已校验尺寸，11-bit可完整保存合法值。
        height <= src_height[10:0];
        x_step <= src_width / 32'd28;
        y_step <= src_height / 32'd28;
        x_rem  <= src_width % 32'd28;
        y_rem  <= src_height % 32'd28;
    end
end

/**
 * @brief 配置握手时开始一帧，最后一个源像素握手后结束本帧。
 * @details 第28行交付后仍保持busy，直到剩余源像素全部消费完成。
 */
always @(posedge clk) begin
    if (!rstn)
        busy <= 1'b0;
    else if (cfg_valid && cfg_ready)
        busy <= 1'b1;
    else if (I_data_valid && I_data_ready &&
             (src_x == width - 11'd1) && (src_y == height - 11'd1))
        busy <= 1'b0; ///< 消费完源图尾部后才允许配置下一帧。
end

/**
 * @brief 在每次像素输入握手时推进源列号，行末归零。
 */
always @(posedge clk) begin
    if (!rstn) begin
        src_x <= 11'd0;
    end else if (cfg_valid && cfg_ready) begin
        src_x <= 11'd0;
    end else if (I_data_valid && I_data_ready) begin
        if (src_x == width - 11'd1) begin
            src_x <= 11'd0;
        end else begin
            src_x <= src_x + 11'd1;
        end
    end
end

/**
 * @brief 在源图行末像素握手后推进源行号，源图末行保持不变。
 */
always @(posedge clk) begin
    if (!rstn)
        src_y <= 11'd0;
    else if (cfg_valid && cfg_ready)
        src_y <= 11'd0;
    else if (I_data_valid && I_data_ready &&
             (src_x == width - 11'd1) && (src_y != height - 11'd1))
        src_y <= src_y + 11'd1;
end

/**
 * @brief 管理输出列号、横向目标坐标及累计余数。
 * @details 配置或行握手时清零，选中非末列像素时按商余数递推。
 */
always @(posedge clk) begin
    if (!rstn) begin
        out_col  <= 5'd0;
        x_target <= 11'd0;
        x_err    <= 6'd0;
    end else if ((cfg_valid && cfg_ready) ||
                 (O_data_valid && O_data_ready)) begin
        out_col  <= 5'd0;
        x_target <= 11'd0;
        x_err    <= 6'd0;
    end else if (sample_en && (out_col != 5'd27)) begin
        out_col <= out_col + 5'd1;
        if (x_err + x_rem >= 6'd28) begin
            x_target <= x_target + x_step + 11'd1; ///< 余数进位，实现floor(out_col*width/28)映射。
            x_err    <= x_err + x_rem - 6'd28;
        end else begin
            x_target <= x_target + x_step;
            x_err    <= x_err + x_rem;
        end
    end
end

/**
 * @brief 配置时清零输出行号，每交付一行后加1。
 */
always @(posedge clk) begin
    if (!rstn)
        out_row <= 6'd0;
    else if (cfg_valid && cfg_ready)
        out_row <= 6'd0;
    else if (O_data_valid && O_data_ready)
        out_row <= out_row + 6'd1; ///< 第28次行握手后达到28，关闭后续采样。
end

/**
 * @brief 管理纵向目标坐标及累计余数。
 * @details 配置时清零，前27次行握手后递推，最后一行交付后保持不变。
 */
always @(posedge clk) begin
    if (!rstn) begin
        y_target <= 11'd0;
        y_err    <= 6'd0;
    end else if (cfg_valid && cfg_ready) begin
        y_target <= 11'd0;
        y_err    <= 6'd0;
    end else if (O_data_valid && O_data_ready && (out_row < 6'd27)) begin
        if (y_err + y_rem >= 6'd28) begin
            y_target <= y_target + y_step + 11'd1;
            y_err    <= y_err + y_rem - 6'd28;
        end else begin
            y_target <= y_target + y_step;
            y_err    <= y_err + y_rem;
        end
    end
end

/**
 * @brief 选中源像素时，将灰度值写入对应的行缓存切片。
 * @details 未命中或行输出阻塞时保持数据，每个输出行的28个切片均会被写入。
 */
always @(posedge clk) begin
    if (!rstn)
        DATA_LINE <= 364'd0;
    else if (sample_en)
        DATA_LINE[out_col*13 +: 13] <= {5'd0, gray_sum[15:8]}; ///< 灰度零扩展，最低13位对应第0列。
end

/**
 * @brief 选中末列像素后置位行有效标志，行握手后清除。
 * @details 与行数据使用同一采样条件，确保末列写入后整行才有效。
 */
always @(posedge clk) begin
    if (!rstn)
        O_data_valid <= 1'b0;
    else if (cfg_valid && cfg_ready)
        O_data_valid <= 1'b0;
    else if (sample_en && (out_col == 5'd27))
        O_data_valid <= 1'b1; ///< 末列写入后，下一周期整行有效。
    else if (O_data_valid && O_data_ready)
        O_data_valid <= 1'b0;
end

endmodule
