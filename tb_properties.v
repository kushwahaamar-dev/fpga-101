// Randomized property & regression testbench for rocket_controller.
//
// Git bug-history audit:
//   `git log` contains 0 bug-fix commits (4 commits total: initial uploads,
//   README creation, and removal of an unused PDF).
//   This testbench covers all core FSM/countdown/debounce invariants plus
//   regressions for latent RTL bugs identified during audit of HEAD:
//     1. Uninitialized debouncer/output regs causing X-propagation at t=0
//     2. Free-running 1Hz divider causing non-deterministic first-tick jitter
//     3. Missing `default:` recovery from illegal state 2'b11
//     4. Edge-only reset permitting Start while Reset is held
//     5. 1-cycle latency on `led_launch` upon entering S_LAUNCH

module tb_properties;
    localparam integer CLK_DIV         = 16;
    localparam integer DEBOUNCE_CYCLES = 4;
    localparam integer FUZZ_CYCLES     = 20000;

    localparam [1:0] S_INIT   = 2'b00;
    localparam [1:0] S_COUNT  = 2'b01;
    localparam [1:0] S_LAUNCH = 2'b10;

    reg sysclk = 1'b0;
    reg btn1   = 1'b1; // Active-low: 1 = released
    reg btn2   = 1'b1; // Active-low: 1 = released

    wire       led_launch;
    wire [6:0] seg;

    // Edge-case parameter instance (CLK_DIV=1, DEBOUNCE_CYCLES=1)
    wire       led_min;
    wire [6:0] seg_min;

    rocket_controller #(
        .CLK_DIV(CLK_DIV),
        .DEBOUNCE_CYCLES(DEBOUNCE_CYCLES)
    ) dut (
        .sysclk(sysclk),
        .btn1(btn1),
        .btn2(btn2),
        .led_launch(led_launch),
        .seg(seg)
    );

    rocket_controller #(
        .CLK_DIV(1),
        .DEBOUNCE_CYCLES(1)
    ) dut_min (
        .sysclk(sysclk),
        .btn1(btn1),
        .btn2(btn2),
        .led_launch(led_min),
        .seg(seg_min)
    );

    integer pass_count = 0;
    integer fail_count = 0;
    integer total_cycles = 0;

    // Track previous cycle state for temporal invariants
    reg [1:0] prev_state;
    reg [3:0] prev_count;
    reg       prev_b2_reset;
    reg       prev_b1_pressed;
    reg       check_temporal = 1'b0;

    function [6:0] expected_seg(input [3:0] d);
        case (d)
            4'd0: expected_seg = 7'b0111111;
            4'd1: expected_seg = 7'b0000110;
            4'd2: expected_seg = 7'b1011011;
            4'd3: expected_seg = 7'b1001111;
            4'd4: expected_seg = 7'b1100110;
            4'd5: expected_seg = 7'b1101101;
            4'd6: expected_seg = 7'b1111101;
            4'd7: expected_seg = 7'b0000111;
            4'd8: expected_seg = 7'b1111111;
            4'd9: expected_seg = 7'b1101111;
            default: expected_seg = 7'b0000000;
        endcase
    endfunction

    task check_invariants;
        begin
            // 1. No X/Z on outputs or core state
            if (^led_launch === 1'bx || ^seg === 1'bx ||
                ^dut.current_state === 1'bx || ^dut.count_val === 1'bx ||
                ^dut.counter_1hz === 1'bx) begin
                $display("FAIL [cycle %0d]: X/Z detected! state=%b count=%d led=%b seg=%b",
                         total_cycles, dut.current_state, dut.count_val, led_launch, seg);
                fail_count = fail_count + 1;
            end
            if (^led_min === 1'bx || ^seg_min === 1'bx) begin
                $display("FAIL [cycle %0d]: X/Z detected on dut_min! led=%b seg=%b",
                         total_cycles, led_min, seg_min);
                fail_count = fail_count + 1;
            end

            // 2. Legal state encoding
            if (dut.current_state === 2'b11) begin
                $display("FAIL [cycle %0d]: Illegal state 2'b11 reached", total_cycles);
                fail_count = fail_count + 1;
            end

            // 3. Count bounds & state-count coupling
            if (dut.count_val > 4'd9) begin
                $display("FAIL [cycle %0d]: count_val out of bounds: %0d", total_cycles, dut.count_val);
                fail_count = fail_count + 1;
            end
            if (dut.current_state == S_INIT && dut.count_val != 4'd9) begin
                $display("FAIL [cycle %0d]: S_INIT with count_val=%0d != 9", total_cycles, dut.count_val);
                fail_count = fail_count + 1;
            end
            if (dut.current_state == S_LAUNCH && dut.count_val != 4'd0) begin
                $display("FAIL [cycle %0d]: S_LAUNCH with count_val=%0d != 0", total_cycles, dut.count_val);
                fail_count = fail_count + 1;
            end

            // 4. Counter bounds & gating outside S_COUNT
            if (dut.counter_1hz >= CLK_DIV) begin
                $display("FAIL [cycle %0d]: counter_1hz=%0d >= CLK_DIV", total_cycles, dut.counter_1hz);
                fail_count = fail_count + 1;
            end
            if (dut.current_state != S_COUNT && dut.counter_1hz != 0) begin
                $display("FAIL [cycle %0d]: counter_1hz=%0d nonzero outside S_COUNT", total_cycles, dut.counter_1hz);
                fail_count = fail_count + 1;
            end

            // 5. Ignition / launch LED safety
            if (led_launch !== (dut.current_state == S_LAUNCH)) begin
                $display("FAIL [cycle %0d]: led_launch=%b inconsistent with state=%b",
                         total_cycles, led_launch, dut.current_state);
                fail_count = fail_count + 1;
            end
            if (led_launch && (dut.count_val != 4'd0 || dut.current_state != S_LAUNCH)) begin
                $display("FAIL [cycle %0d]: UNSAFE LAUNCH LED ASSERTED! state=%b count=%0d",
                         total_cycles, dut.current_state, dut.count_val);
                fail_count = fail_count + 1;
            end

            // 6. 7-segment output validity
            if (seg !== expected_seg(dut.count_val) || seg === 7'b0000000) begin
                $display("FAIL [cycle %0d]: invalid seg=%b for count_val=%0d",
                         total_cycles, seg, dut.count_val);
                fail_count = fail_count + 1;
            end

            // 7. Temporal invariants
            if (check_temporal) begin
                // Reset dominance
                if (prev_b2_reset) begin
                    if (dut.current_state != S_INIT || dut.count_val != 4'd9 ||
                        dut.counter_1hz != 0 || led_launch != 1'b0) begin
                        $display("FAIL [cycle %0d]: Reset dominance violated!", total_cycles);
                        fail_count = fail_count + 1;
                    end
                end else begin
                    // Countdown monotonicity & non-underflow
                    if (prev_state == S_COUNT && dut.current_state == S_COUNT) begin
                        if (!(dut.count_val == prev_count || dut.count_val + 4'd1 == prev_count)) begin
                            $display("FAIL [cycle %0d]: Non-monotonic count %0d -> %0d",
                                     total_cycles, prev_count, dut.count_val);
                            fail_count = fail_count + 1;
                        end
                    end
                    // Cannot jump directly from S_INIT to S_LAUNCH
                    if (prev_state == S_INIT && dut.current_state == S_LAUNCH) begin
                        $display("FAIL [cycle %0d]: Illegal transition S_INIT -> S_LAUNCH", total_cycles);
                        fail_count = fail_count + 1;
                    end
                    // Can only enter S_LAUNCH from S_COUNT at count_val == 0
                    if (prev_state != S_LAUNCH && dut.current_state == S_LAUNCH) begin
                        if (prev_state != S_COUNT || prev_count != 4'd0) begin
                            $display("FAIL [cycle %0d]: Entered S_LAUNCH from state=%b count=%0d",
                                     total_cycles, prev_state, prev_count);
                            fail_count = fail_count + 1;
                        end
                    end
                end
            end
        end
    endtask

    task step_clk;
        begin
            prev_state      = dut.current_state;
            prev_count      = dut.count_val;
            prev_b2_reset   = dut.b2_reset;
            prev_b1_pressed = dut.b1_pressed;
            #5 sysclk = 1'b1;
            #5 sysclk = 1'b0;
            total_cycles = total_cycles + 1;
            check_invariants;
        end
    endtask

    task press_and_release(input integer which, input integer hold_cycles);
        integer k;
        begin
            if (which == 1) btn1 = 1'b0;
            else            btn2 = 1'b0;
            for (k = 0; k < hold_cycles; k = k + 1) step_clk;
            if (which == 1) btn1 = 1'b1;
            else            btn2 = 1'b1;
            for (k = 0; k < DEBOUNCE_CYCLES + 4; k = k + 1) step_clk;
        end
    endtask

    integer i, start_cycle, launch_cycle;
    reg [31:0] lfsr = 32'hACE1_2025;
    integer launch_events = 0;
    integer abort_events  = 0;

    function [31:0] next_lfsr(input [31:0] s);
        next_lfsr = {s[30:0], s[31] ^ s[21] ^ s[1] ^ s[0]};
    endfunction

    initial begin
        // --- Property 1: Power-on state (no X-propagation) ---
        #1;
        check_invariants;
        if (dut.current_state == S_INIT && dut.count_val == 4'd9 && led_launch === 1'b0 && seg === 7'b1101111)
            pass_count = pass_count + 1;
        else begin
            $display("FAIL: Power-on state mismatch");
            fail_count = fail_count + 1;
        end
        check_temporal = 1'b1;

        // --- Property 2: Bounce rejection (< DEBOUNCE_CYCLES glitches ignored) ---
        for (i = 0; i < 10; i = i + 1) begin
            btn1 = 1'b0;
            repeat (DEBOUNCE_CYCLES - 1) step_clk;
            btn1 = 1'b1;
            repeat (3) step_clk;
        end
        if (dut.current_state == S_INIT && led_launch == 1'b0)
            pass_count = pass_count + 1;
        else begin
            $display("FAIL: Bounce glitch triggered S_COUNT");
            fail_count = fail_count + 1;
        end

        // --- Property 3: Exact deterministic 10 * CLK_DIV countdown & immediate launch ---
        btn1 = 1'b0;
        while (dut.current_state == S_INIT) step_clk;
        start_cycle = total_cycles;
        btn1 = 1'b1;

        while (dut.current_state == S_COUNT) step_clk;
        launch_cycle = total_cycles;
        if (dut.current_state == S_LAUNCH && led_launch === 1'b1 &&
            dut.count_val == 4'd0 && (launch_cycle - start_cycle) == (10 * CLK_DIV))
            pass_count = pass_count + 1;
        else begin
            $display("FAIL: Countdown duration=%0d expected=%0d state=%b led=%b",
                     launch_cycle - start_cycle, 10 * CLK_DIV, dut.current_state, led_launch);
            fail_count = fail_count + 1;
        end

        // --- Property 4: Reset from S_LAUNCH ---
        press_and_release(2, DEBOUNCE_CYCLES + 4);
        if (dut.current_state == S_INIT && dut.count_val == 4'd9 && led_launch === 1'b0)
            pass_count = pass_count + 1;
        else begin
            $display("FAIL: Reset from S_LAUNCH failed");
            fail_count = fail_count + 1;
        end

        // --- Property 5: Mid-countdown abort ---
        press_and_release(1, DEBOUNCE_CYCLES + 4);
        repeat (3 * CLK_DIV) step_clk;
        if (dut.current_state != S_COUNT) begin
            $display("FAIL: Expected S_COUNT during mid-countdown");
            fail_count = fail_count + 1;
        end
        press_and_release(2, DEBOUNCE_CYCLES + 4);
        if (dut.current_state == S_INIT && dut.count_val == 4'd9 &&
            dut.counter_1hz == 0 && led_launch === 1'b0)
            pass_count = pass_count + 1;
        else begin
            $display("FAIL: Mid-countdown abort failed");
            fail_count = fail_count + 1;
        end

        // --- Property 6: Reset dominance while held + no re-trigger on release ---
        btn2 = 1'b0; // Hold Reset
        repeat (DEBOUNCE_CYCLES + 4) step_clk;
        btn1 = 1'b0; // Press and hold Start while Reset is held
        repeat (DEBOUNCE_CYCLES + 8) step_clk;
        if (dut.current_state == S_INIT && led_launch === 1'b0)
            pass_count = pass_count + 1;
        else begin
            $display("FAIL: Start bypassed held Reset!");
            fail_count = fail_count + 1;
        end
        btn2 = 1'b1; // Release Reset while Start is STILL held
        repeat (DEBOUNCE_CYCLES + 8) step_clk;
        if (dut.current_state == S_INIT && led_launch === 1'b0)
            pass_count = pass_count + 1;
        else begin
            $display("FAIL: Releasing Reset while Start held triggered launch!");
            fail_count = fail_count + 1;
        end
        btn1 = 1'b1;
        repeat (DEBOUNCE_CYCLES + 4) step_clk;

        // --- Property 7: Simultaneous Start + Reset press ---
        btn1 = 1'b0;
        btn2 = 1'b0;
        repeat (DEBOUNCE_CYCLES + 6) step_clk;
        if (dut.current_state == S_INIT && led_launch === 1'b0)
            pass_count = pass_count + 1;
        else begin
            $display("FAIL: Simultaneous Start+Reset did not stay in S_INIT");
            fail_count = fail_count + 1;
        end
        btn1 = 1'b1;
        btn2 = 1'b1;
        repeat (DEBOUNCE_CYCLES + 4) step_clk;

        // --- Property 8: Illegal state 2'b11 fault recovery ---
        check_temporal = 1'b0;
        force dut.current_state = 2'b11;
        #1;
        if (led_launch !== 1'b0) begin
            $display("FAIL: led_launch asserted in illegal state 2'b11!");
            fail_count = fail_count + 1;
        end
        release dut.current_state;
        step_clk;
        if (dut.current_state == S_INIT && dut.count_val == 4'd9 && led_launch === 1'b0)
            pass_count = pass_count + 1;
        else begin
            $display("FAIL: Did not recover from illegal state 2'b11");
            fail_count = fail_count + 1;
        end
        check_temporal = 1'b1;

        // --- Property 9: Randomized fuzzing (20,000 cycles) ---
        // Mixes mechanical bounce bursts, deliberate holds, mid-flight aborts, and full launches.
        for (i = 0; i < FUZZ_CYCLES; i = i + 1) begin
            lfsr = next_lfsr(lfsr);
            case (lfsr[3:0])
                4'h0: btn1 = ~btn1; // Bounce/toggle start
                4'h1: btn2 = ~btn2; // Bounce/toggle reset
                4'h2: begin btn1 = 1'b0; end // Press start
                4'h3: begin btn1 = 1'b1; end // Release start
                4'h4: begin btn2 = 1'b1; end // Release reset (bias toward releasing so launches complete)
                4'h5: begin btn2 = 1'b1; end
                4'h6: begin btn2 = 1'b1; end
                4'h7: begin
                    // Occasional reset press
                    if (lfsr[11:8] == 4'h0) btn2 = 1'b0;
                end
                default: ; // Hold current button levels so debouncer can settle
            endcase
            step_clk;
            if (prev_state == S_COUNT && dut.current_state == S_LAUNCH)
                launch_events = launch_events + 1;
            if (prev_state == S_COUNT && dut.current_state == S_INIT)
                abort_events = abort_events + 1;
        end

        if (launch_events > 0 && abort_events > 0)
            pass_count = pass_count + 1;
        else begin
            $display("FAIL: Fuzz coverage insufficient (launches=%0d, aborts=%0d)",
                     launch_events, abort_events);
            fail_count = fail_count + 1;
        end

        $display("SUMMARY: passed=%0d failed=%0d total_cycles=%0d fuzz_launches=%0d fuzz_aborts=%0d",
                 pass_count, fail_count, total_cycles, launch_events, abort_events);
        if (fail_count != 0) $fatal(1, "Property testbench failed!");
        $finish;
    end
endmodule
