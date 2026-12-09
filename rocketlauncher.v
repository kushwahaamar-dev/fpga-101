module btn_debounce #(
    parameter integer CYCLES = 250_000
)(
    input  wire clk,
    input  wire btn_n,
    output reg  clean = 1'b0,
    output wire pressed
);
    localparam integer W = (CYCLES > 1) ? $clog2(CYCLES) : 1;
    localparam [W-1:0] MAX_CNT = (CYCLES > 0) ? (CYCLES - 1) : 0;

    reg sync_0 = 1'b0, sync_1 = 1'b0, prev = 1'b0;
    reg [W-1:0] cnt = {W{1'b0}};

    always @(posedge clk) begin
        sync_0 <= ~btn_n;
        sync_1 <= sync_0;
        prev   <= clean;
        if (sync_1 == clean) begin
            cnt <= {W{1'b0}};
        end else if (cnt == MAX_CNT) begin
            clean <= sync_1;
            cnt   <= {W{1'b0}};
        end else begin
            cnt <= cnt + 1'b1;
        end
    end

    assign pressed = clean & ~prev;
endmodule

module rocket_controller #(
    parameter integer CLK_DIV         = 12_000_000, // 12 MHz -> 1 Hz
    parameter integer DEBOUNCE_CYCLES = 250_000     // ~20.8 ms @ 12 MHz
)(
    input  wire       sysclk,     // 12 MHz System Clock
    input  wire       btn1,       // Start Button (Active Low)
    input  wire       btn2,       // Reset Button (Active Low)
    output wire       led_launch, // Launch LED
    output wire [6:0] seg         // 7-Segment Display (a-g, common cathode)
);
    localparam integer DIV_W = (CLK_DIV > 1) ? $clog2(CLK_DIV) : 1;
    localparam [DIV_W-1:0] DIV_MAX = (CLK_DIV > 0) ? (CLK_DIV - 1) : 0;

    localparam [1:0] S_INIT = 2'b00, S_COUNT = 2'b01, S_LAUNCH = 2'b10;

    wire b1_pressed, b2_reset;
    btn_debounce #(.CYCLES(DEBOUNCE_CYCLES)) db_start (.clk(sysclk), .btn_n(btn1), .clean(), .pressed(b1_pressed));
    btn_debounce #(.CYCLES(DEBOUNCE_CYCLES)) db_reset (.clk(sysclk), .btn_n(btn2), .clean(b2_reset), .pressed());

    reg [1:0]       current_state = S_INIT;
    reg [3:0]       count_val     = 4'd9;
    reg [DIV_W-1:0] counter_1hz   = {DIV_W{1'b0}};

    always @(posedge sysclk) begin
        if (b2_reset) begin
            current_state <= S_INIT;
            count_val     <= 4'd9;
            counter_1hz   <= {DIV_W{1'b0}};
        end else case (current_state)
            S_INIT: begin
                count_val   <= 4'd9;
                counter_1hz <= {DIV_W{1'b0}};
                if (b1_pressed) current_state <= S_COUNT;
            end
            S_COUNT: begin
                if (counter_1hz == DIV_MAX) begin
                    counter_1hz <= {DIV_W{1'b0}};
                    if (count_val == 4'd0) current_state <= S_LAUNCH;
                    else                   count_val     <= count_val - 4'd1;
                end else begin
                    counter_1hz <= counter_1hz + 1'b1;
                end
            end
            S_LAUNCH: begin
                count_val   <= 4'd0;
                counter_1hz <= {DIV_W{1'b0}};
            end
            default: begin
                current_state <= S_INIT;
                count_val     <= 4'd9;
                counter_1hz   <= {DIV_W{1'b0}};
            end
        endcase
    end

    assign led_launch = (current_state == S_LAUNCH);

    function [6:0] seg_decode(input [3:0] d);
        case (d)
            4'd0: seg_decode = 7'b0111111; 4'd1: seg_decode = 7'b0000110;
            4'd2: seg_decode = 7'b1011011; 4'd3: seg_decode = 7'b1001111;
            4'd4: seg_decode = 7'b1100110; 4'd5: seg_decode = 7'b1101101;
            4'd6: seg_decode = 7'b1111101; 4'd7: seg_decode = 7'b0000111;
            4'd8: seg_decode = 7'b1111111; 4'd9: seg_decode = 7'b1101111;
            default: seg_decode = 7'b0000000;
        endcase
    endfunction

    assign seg = seg_decode(count_val);
endmodule
