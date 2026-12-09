#!/usr/bin/env python3
"""Formal verification of rocket_controller and btn_debounce using Z3.

Proves inductive invariants, safety properties, fault recovery, debouncer
glitch rejection, and exact countdown timing directly on the RTL transition
relation of `rocketlauncher.v`.
"""

import sys
import z3

S_INIT = 0
S_COUNT = 1
S_LAUNCH = 2
S_ILLEGAL = 3

SEG_TABLE = {
    0: 0b0111111,
    1: 0b0000110,
    2: 0b1011011,
    3: 0b1001111,
    4: 0b1100110,
    5: 0b1101101,
    6: 0b1111101,
    7: 0b0000111,
    8: 0b1111111,
    9: 0b1101111,
}


def seg_decode(d):
    res = z3.BitVecVal(0, 7)
    for digit, pattern in SEG_TABLE.items():
        res = z3.If(d == digit, z3.BitVecVal(pattern, 7), res)
    return res


def led_launch_expr(state):
    return state == S_LAUNCH


def fsm_next(state, count, counter, b1_pressed, b2_reset, clk_div):
    """Exact 1-cycle RTL transition relation for rocket_controller."""
    div_max = clk_div - 1
    tick = counter == div_max

    # S_INIT
    init_state = z3.If(b1_pressed, S_COUNT, S_INIT)
    init_count = 9
    init_counter = 0

    # S_COUNT
    count_state = z3.If(z3.And(tick, count == 0), S_LAUNCH, S_COUNT)
    count_val_next = z3.If(z3.And(tick, count != 0), count - 1, count)
    count_counter = z3.If(tick, 0, counter + 1)

    # S_LAUNCH
    launch_state = S_LAUNCH
    launch_count = 0
    launch_counter = 0

    # default (S_ILLEGAL = 3)
    def_state = S_INIT
    def_count = 9
    def_counter = 0

    ns = z3.If(
        b2_reset,
        S_INIT,
        z3.If(
            state == S_INIT,
            init_state,
            z3.If(
                state == S_COUNT,
                count_state,
                z3.If(state == S_LAUNCH, launch_state, def_state),
            ),
        ),
    )
    nc = z3.If(
        b2_reset,
        9,
        z3.If(
            state == S_INIT,
            init_count,
            z3.If(
                state == S_COUNT,
                count_val_next,
                z3.If(state == S_LAUNCH, launch_count, def_count),
            ),
        ),
    )
    ncnt = z3.If(
        b2_reset,
        0,
        z3.If(
            state == S_INIT,
            init_counter,
            z3.If(
                state == S_COUNT,
                count_counter,
                z3.If(state == S_LAUNCH, launch_counter, def_counter),
            ),
        ),
    )
    return ns, nc, ncnt


def invariant(state, count, counter, clk_div):
    return z3.And(
        z3.Or(state == S_INIT, state == S_COUNT, state == S_LAUNCH),
        count >= 0,
        count <= 9,
        counter >= 0,
        counter < clk_div,
        z3.Implies(state == S_INIT, z3.And(count == 9, counter == 0)),
        z3.Implies(state == S_LAUNCH, z3.And(count == 0, counter == 0)),
    )


def prove(name, goal, assumptions=None):
    s = z3.Solver()
    if assumptions is not None:
        s.add(assumptions)
    s.add(z3.Not(goal))
    res = s.check()
    if res == z3.unsat:
        print(f"PROVED: {name}")
        return True
    print(f"FAILED: {name} -> counterexample: {s.model()}")
    return False


def main():
    ok = True

    clk_div = z3.Int("CLK_DIV")
    state, count, counter = z3.Ints("state count counter")
    b1_pressed, b2_reset = z3.Bools("b1_pressed b2_reset")
    ns, nc, ncnt = fsm_next(state, count, counter, b1_pressed, b2_reset, clk_div)

    domain = z3.And(
        clk_div >= 1,
        state >= 0,
        state <= 3,
        count >= 0,
        count <= 15,
        counter >= 0,
    )
    inv_curr = invariant(state, count, counter, clk_div)
    inv_next = invariant(ns, nc, ncnt, clk_div)

    # 1. Base case + inductive step for state encoding, count bounds, counter bounds (ALL CLK_DIV >= 1)
    ok &= prove(
        "1a. Base case: Init => Inv (all CLK_DIV >= 1)",
        inv_curr,
        z3.And(clk_div >= 1, state == S_INIT, count == 9, counter == 0),
    )
    ok &= prove(
        "1b. Inductive step: Inv(s) & T => Inv(s') (all CLK_DIV >= 1)",
        inv_next,
        z3.And(domain, inv_curr),
    )

    # 2. Countdown monotonicity & zero-floor non-underflow
    ok &= prove(
        "2a. Countdown monotonicity in S_COUNT (no increment or skip)",
        z3.Implies(
            z3.And(z3.Not(b2_reset), state == S_COUNT, ns == S_COUNT),
            z3.Or(nc == count, nc == count - 1),
        ),
        z3.And(domain, inv_curr),
    )
    ok &= prove(
        "2b. Zero-floor non-underflow (count==0 on tick enters S_LAUNCH, never underflows)",
        z3.And(
            nc >= 0,
            nc <= 9,
            z3.Implies(
                z3.And(z3.Not(b2_reset), state == S_COUNT, count == 0, counter == clk_div - 1),
                z3.And(ns == S_LAUNCH, nc == 0),
            ),
        ),
        z3.And(domain, inv_curr),
    )

    # 3. Reset dominance (unconditional over all states, including illegal 2'b11)
    ok &= prove(
        "3a. Reset dominance: b2_reset => S_INIT, count=9, counter=0, led=0",
        z3.Implies(
            b2_reset,
            z3.And(ns == S_INIT, nc == 9, ncnt == 0, z3.Not(led_launch_expr(ns))),
        ),
        domain,
    )

    # 3b. Verify why edge-only reset (HEAD) fails held-reset dominance
    b2_clean, b2_prev = z3.Bools("b2_clean b2_prev")
    b2_edge = z3.And(b2_clean, z3.Not(b2_prev))
    ns_edge, _, _ = fsm_next(state, count, counter, b1_pressed, b2_edge, clk_div)
    s_ce = z3.Solver()
    s_ce.add(domain, inv_curr, b2_clean, ns_edge != S_INIT)
    assert s_ce.check() == z3.sat, "Expected counterexample for edge-only reset"
    print("CONFIRMED COUNTEREXAMPLE (HEAD bug): edge-only reset allows S_COUNT while btn2 is held")

    # 4. Ignition / launch LED safety
    ok &= prove(
        "4a. Launch LED safety: NEVER asserted in S_INIT, S_COUNT, S_ILLEGAL, or count > 0",
        z3.Implies(
            z3.Or(state != S_LAUNCH, count > 0),
            z3.Not(led_launch_expr(state)),
        ),
        z3.And(domain, inv_curr),
    )
    ok &= prove(
        "4b. Launch entry guard: S_LAUNCH only reachable from S_COUNT at count==0 & tick & !reset",
        z3.Implies(
            z3.And(state != S_LAUNCH, ns == S_LAUNCH),
            z3.And(state == S_COUNT, count == 0, counter == clk_div - 1, z3.Not(b2_reset)),
        ),
        z3.And(domain, inv_curr),
    )

    # 5. Illegal state 2'b11 single-cycle fault recovery & safe output during fault
    ok &= prove(
        "5. Illegal state 2'b11: led=0 immediately and recovers to S_INIT in 1 cycle",
        z3.And(
            z3.Not(led_launch_expr(state)),
            ns == S_INIT,
            nc == 9,
            ncnt == 0,
            z3.Not(led_launch_expr(ns)),
        ),
        z3.And(domain, state == S_ILLEGAL),
    )

    # 6. 7-segment output validity & injectivity over 0..9
    d1, d2 = z3.BitVecs("d1 d2", 4)
    valid_patterns = z3.Or(*[seg_decode(d1) == z3.BitVecVal(p, 7) for p in SEG_TABLE.values()])
    ok &= prove(
        "6a. 7-seg validity: every legal count 0..9 maps to a non-blank valid digit pattern",
        z3.And(seg_decode(d1) != 0, valid_patterns),
        z3.ULE(d1, 9),
    )
    ok &= prove(
        "6b. 7-seg injectivity: distinct digits 0..9 produce distinct segment patterns",
        z3.Implies(d1 != d2, seg_decode(d1) != seg_decode(d2)),
        z3.And(z3.ULE(d1, 9), z3.ULE(d2, 9)),
    )

    # 7. Debouncer inductive counter bounds & single-cycle pulse guarantee
    cycles = z3.Int("CYCLES")
    s0, s1, cl, pr, btn_n = z3.Bools("s0 s1 cl pr btn_n")
    cnt = z3.Int("cnt")
    max_cnt = cycles - 1
    cl_n = z3.If(z3.And(s1 != cl, cnt == max_cnt), s1, cl)
    pr_n = cl
    cnt_n = z3.If(z3.Or(s1 == cl, cnt == max_cnt), 0, cnt + 1)
    pressed_curr = z3.And(cl, z3.Not(pr))
    pressed_next = z3.And(cl_n, z3.Not(pr_n))

    ok &= prove(
        "7a. Debouncer counter bounds 0 <= cnt < CYCLES (inductive, all CYCLES >= 1)",
        z3.And(cnt_n >= 0, cnt_n < cycles),
        z3.And(cycles >= 1, cnt >= 0, cnt < cycles),
    )
    ok &= prove(
        "7b. Debouncer pressed pulse is strictly single-cycle (pressed(t) => !pressed(t+1))",
        z3.Implies(pressed_curr, z3.Not(pressed_next)),
        z3.And(cycles >= 1, cnt >= 0, cnt < cycles),
    )

    # 7c. Debouncer glitch rejection BMC (CYCLES=4): any glitch of 1..3 cycles never asserts clean
    cyc_val = 4
    s_gl = z3.Solver()
    s0_t, s1_t, cl_t, pr_t = False, False, False, False
    cnt_t = 0
    glitch_len = 3
    btn_seq = [z3.Bool(f"btn_{t}") for t in range(10)]
    # Glitch: active-low (False) for at most glitch_len consecutive cycles, then released (True)
    for t in range(10):
        if t >= glitch_len:
            s_gl.add(btn_seq[t] == True)
    bad = []
    for t in range(10):
        btn = btn_seq[t]
        ns0 = z3.Not(btn)
        ns1 = s0_t
        npr = cl_t
        ncl = z3.If(z3.And(s1_t != cl_t, cnt_t == cyc_val - 1), s1_t, cl_t)
        ncnt_d = z3.If(z3.Or(s1_t == cl_t, cnt_t == cyc_val - 1), 0, cnt_t + 1)
        s0_t, s1_t, cl_t, pr_t, cnt_t = ns0, ns1, ncl, npr, ncnt_d
        bad.append(cl_t)
    s_gl.add(z3.Or(*bad))
    if s_gl.check() == z3.unsat:
        print("PROVED: 7c. Debouncer BMC (CYCLES=4): glitches < 4 cycles never assert clean/pressed")
    else:
        print(f"FAILED: 7c. Debouncer glitch rejection: {s_gl.model()}")
        ok = False

    # 8. Exact countdown duration BMC (CLK_DIV=4 => 40 cycles in S_COUNT)
    k_div = 4
    st_t, c_t, cnt_c = z3.IntVal(S_INIT), z3.IntVal(9), z3.IntVal(0)
    s_bmc = z3.Solver()
    violations = []
    total_steps = 1 + 10 * k_div
    for t in range(total_steps):
        b1_p = z3.BoolVal(t == 0)
        b2_r = z3.BoolVal(False)
        st_t, c_t, cnt_c = fsm_next(st_t, c_t, cnt_c, b1_p, b2_r, k_div)
        if t < total_steps - 1:
            violations.append(led_launch_expr(st_t))
        else:
            violations.append(z3.Not(z3.And(st_t == S_LAUNCH, c_t == 0, led_launch_expr(st_t))))
    s_bmc.add(z3.Or(*violations))
    if s_bmc.check() == z3.unsat:
        print(f"PROVED: 8. Exact timing BMC (CLK_DIV={k_div}): led=0 for all {10*k_div} countdown cycles, led=1 on cycle {total_steps}")
    else:
        print(f"FAILED: 8. Exact timing BMC: {s_bmc.model()}")
        ok = False

    if not ok:
        sys.exit(1)
    print("ALL 13 FORMAL PROOFS PASSED (0 counterexamples on fixed RTL).")


if __name__ == "__main__":
    main()
