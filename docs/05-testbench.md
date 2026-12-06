# 5. Verification: `hw/tb/tb_hsm_top.v` and `tools/check_vectors.py`

**What they do:** prove, before anything is loaded onto the board, that the design computes
AES correctly and enforces its security rules, including when it is pushed into states that
should never occur.

- `tb_hsm_top.v` is a **testbench**: Verilog code that only runs in a simulator. It plays the
  role of the ARM processor, drives the HSM through its AXI4-Lite interface, and checks every
  answer. Tests T11 to T19 also inject faults by overwriting internal registers, and T20 to
  T26 check the week 2 metering lock and watermark.
- `check_vectors.py` takes 2000 random results from the simulation and re-computes them with
  an independent AES library.

**How to run:**

```bash
make sim
```

which runs the lab build, checks its vectors and its watermark, then runs the production
build (the file list `$(RTL)` is `hw/rtl/hsm_top.v hw/rtl/aes_core.v hw/rtl/device_dna.v`):

```bash
python3 tools/ip_protect.py unlock 0123456789ABCDEF13579BDF     # -> $(CODE)
iverilog -g2012 -I hw/rtl -DUNLOCK_CODE=128\'h$(CODE) -o build/sim hw/tb/tb_hsm_top.v $(RTL)
cd build && vvp -n sim | tee sim_lab.log
python3 tools/check_vectors.py build/vectors.txt
echo demo > build/customers.txt
python3 tools/ip_protect.py verify build/wm_dump.txt --customers build/customers.txt
iverilog -g2012 -I hw/rtl -DUNLOCK_CODE=128\'h$(CODE) -Ptb_hsm_top.LAB=0 -o build/sim_prod hw/tb/tb_hsm_top.v $(RTL)
cd build && vvp -n sim_prod | tee sim_prod.log
```

- The first line asks the designer tool for the unlock code of the simulated chip. The
  testbench gets it through `-DUNLOCK_CODE=...`, which defines a text macro, exactly like
  `` `define UNLOCK_CODE ...`` at the top of the file. `\'` protects the apostrophe from the
  shell. So the Python tool and the hardware must agree on every byte, or nothing unlocks.

- `iverilog` compiles Verilog into a simulation program. `-g2012` enables the
  SystemVerilog-2012 language level, needed for `fork ... join` and `automatic` tasks.
  `-I hw/rtl` tells it where to find the `` `include ``d files `aes_sbox_funcs.vh` and
  `hsm_ip.vh`. `-o` names the output.
- `-Ptb_hsm_top.LAB=0` overrides the parameter `LAB` of the top-level module `tb_hsm_top`, so
  the same testbench builds the HSM with `LAB_BUILD = 0`.
- `vvp` runs the compiled simulation. `-n` makes it exit at `$finish` instead of dropping into
  an interactive prompt. `| tee file.log` shows the output and saves it at the same time.
- `ip_protect.py verify` reads the watermark region that test T26 dumped and must find both
  the author mark and the customer `demo` ([9.6](09-week2-ip-protection.md#96-the-watermark)).
- Finally the Makefile checks that both logs contain `ALL TESTS PASSED`, so `make sim` fails if
  either build fails.

**Contents**

- [5.1 Why a testbench, and why an independent check](#51-why-a-testbench-and-why-an-independent-check)
- [5.2 Testbench-only Verilog features](#52-testbench-only-verilog-features)
- [5.3 Clock, signals and the device under test](#53-clock-signals-and-the-device-under-test)
- [5.4 The AXI4-Lite master tasks](#54-the-axi4-lite-master-tasks)
- [5.5 HSM helper tasks](#55-hsm-helper-tasks)
- [5.6 Functional tests T1–T10](#56-functional-tests-t1t10)
- [5.7 Fault and robustness tests T11–T19](#57-fault-and-robustness-tests-t11t19)
- [5.8 Week 2 tests T20–T26](#58-week-2-tests-t20t26)
- [5.9 The watchdog](#59-the-watchdog)
- [5.10 `tools/check_vectors.py`](#510-toolscheck_vectorspy)
- [5.11 Reading the output](#511-reading-the-output)

---

## 5.1 Why a testbench, and why an independent check

Finding a bug on real hardware is slow: every change means minutes of synthesis and
implementation, and inside the chip you cannot see most signals. In simulation the full test
suite finishes in well under a minute, every signal is visible, and tests can be repeated
exactly.

A testbench written by the same person who wrote the design has a weakness: both can contain
the same misunderstanding. Two measures protect against this:

1. The fixed tests (T3, T4) use the **official FIPS-197 vector**, which neither the design nor
   the test author chose.
2. The 2000 random results are checked by **pycryptodome**, an AES implementation written by
   other people and used by many projects.

The course's first week makes a related point: "When we get the system back we can do the test
by ourself. We'll trust our testing." Tests can only be trusted as far as they reach. The
original testbench checked only what the specification asked for; tests T11 to T19 check what
happens *outside* the specification, which is where the week 1 vulnerabilities live. Each of
them failed on the earlier version of the design and passes on the current one
(see [8. Week 1 security review](08-week1-security-review.md)).

---

## 5.2 Testbench-only Verilog features

The testbench is never synthesized, so it can use features that have no hardware meaning.

- **`initial begin ... end`** runs once, starting at simulation time 0. Several `initial` blocks
  all start at time 0 and run in parallel.
- **`#5`** waits 5 time units (5 ns here, because of `` `timescale 1ns / 1ps ``).
- **`@(posedge clk)`** waits until the next rising edge of `clk`; **`@(negedge clk)`** until the
  next falling edge.
- **`wait (condition)`** pauses until the condition becomes true.
- **`repeat (n) ...`** repeats a statement `n` times.
- **`fork ... join`** starts several blocks in parallel and continues only when all of them
  have finished.
- **`task`** with `input` and `output` arguments, and time controls inside, works like a
  procedure that can take simulated time.
- **`===` and `!==`** compare including the unknown value `x` and the high-impedance value `z`.
  An uninitialized signal is `x` in simulation; `x == 5` evaluates to `x`, which an `if` treats
  as false, so a bug could slip through silently. `===` always returns a clear 0 or 1.
- **System tasks** start with `$`: `$display` prints like `printf`, `$fopen`, `$fdisplay` and
  `$fclose` write files, `$random` returns a pseudo-random 32-bit number, `$finish` ends the
  simulation.
- **Hierarchical references** such as `dut.u_aes.rk` reach inside a module instance. They can
  read an internal signal, and they can also **assign** to one: `dut.hsm_state = 4'd7;` changes
  the register as if a bit flip or a fault had hit it. This is how T11 to T19 inject faults. It
  is impossible on real hardware, where week 3 will produce such faults physically.

---

## 5.3 Clock, signals and the device under test

```verilog
// Testbench for hsm_top.
// Random (pt, ct) pairs are written to vectors.txt and checked by tools/check_vectors.py.
// Tests T11 and later inject faults by writing internal registers directly (simulation only).
// Run with -Ptb_hsm_top.LAB=0 to test the production build.
// UNLOCK_CODE comes from tools/ip_protect.py (see Makefile), so the Python designer
// tool and the hardware check each other.
`timescale 1ns / 1ps

module tb_hsm_top;
    parameter  LAB      = 1;
    localparam N_RANDOM = 2000;
    localparam [95:0] DNA = 96'h0123_4567_89AB_CDEF_1357_9BDF;
`ifndef UNLOCK_CODE
    `define UNLOCK_CODE 128'h0
`endif
    localparam [127:0] GOOD_CODE = `UNLOCK_CODE;

    reg clk = 0, rst_n = 0;
    always #5 clk = ~clk;   // 100 MHz
```

- A testbench module has no ports: nothing is outside it.
- `LAB` is a `parameter`, so it can be overridden from the command line (`-P`); `N_RANDOM` is a
  fixed `localparam`.
- `DNA` is the chip ID the simulated device will report.
- `` `ifndef UNLOCK_CODE `` ... `` `endif `` gives the macro a harmless default if the file is
  compiled without `-DUNLOCK_CODE`; the lock then never opens and most tests fail, which is the
  right outcome. `GOOD_CODE` turns the macro into a named constant.
- `clk` and `rst_n` start at 0, so the design begins in reset.
- `always #5 clk = ~clk;` inverts the clock every 5 ns forever. One period is
  $5 + 5 = 10\ \text{ns}$, so the frequency is

$$
f = \frac{1}{10 \times 10^{-9}\ \text{s}} = 100\ \text{MHz}
$$

the same as `pl_clk0` on the board.

```verilog
    reg  [11:0] awaddr; reg awvalid; wire awready;
    reg  [31:0] wdata;  reg [3:0] wstrb; reg wvalid; wire wready;
    wire [1:0]  bresp;  wire bvalid; reg bready;
    reg  [11:0] araddr; reg arvalid; wire arready;
    wire [31:0] rdata;  wire [1:0] rresp; wire rvalid; reg rready;
    wire        trig;
```

Signals the testbench drives (the processor's side of the bus) are `reg`; signals the HSM
drives are `wire`. Addresses are 12 bits, matching the HSM's ports.

```verilog
    hsm_top #(.LAB_BUILD(LAB), .SIM_DNA(DNA)) dut (
        .s_axi_aclk(clk), .s_axi_aresetn(rst_n),
        ...
        .lab_trigger(trig)
    );

    integer errors = 0;
```

- `hsm_top #(.LAB_BUILD(LAB), .SIM_DNA(DNA)) dut (...)` instantiates the design. `dut` stands
  for *device under test*. `KEY0` keeps its default, the FIPS-197 test key.
- `errors` counts failed checks.

---

## 5.4 The AXI4-Lite master tasks

These tasks do exactly what the ARM processor does on the real bus. The protocol is explained
in [4.3 AXI4-Lite in detail](04-hsm-top.md#43-axi4-lite-in-detail).

```verilog
    task axi_write_strb(input [11:0] a, input [31:0] d, input [3:0] s);
        begin
            @(posedge clk);
            awaddr <= a; awvalid <= 1; wdata <= d; wstrb <= s; wvalid <= 1; bready <= 1;
            fork
                begin : waw  @(posedge clk); while (!awready) @(posedge clk); awvalid <= 0; end
                begin : ww   @(posedge clk); while (!wready)  @(posedge clk); wvalid  <= 0; end
            join
            while (!bvalid) @(posedge clk);
            @(posedge clk); bready <= 0;
        end
    endtask

    task axi_write(input [11:0] a, input [31:0] d);
        axi_write_strb(a, d, 4'hF);
    endtask
```

- Wait for a clock edge, so that all changes happen right after an edge.
- Offer the address and the data at the same time, with the given byte strobes, and announce
  readiness for the response (`bready <= 1`).
- `fork ... join` starts two parallel threads. The first waits until `awready` is seen and then
  withdraws `awvalid`; the second does the same for `wready` and `wvalid`. Running them in
  parallel is necessary because the slave may accept address and data on different edges.
- After both are accepted, wait for `bvalid`, the write response. One edge later, withdraw
  `bready`.
- `axi_write` is the common case with all four bytes enabled (`4'hF` = `1111`).

```verilog
    // Data channel first, address several cycles later (allowed by AXI)
    task axi_write_data_first(input [11:0] a, input [31:0] d);
        begin
            @(posedge clk); wdata <= d; wstrb <= 4'hF; wvalid <= 1; bready <= 1;
            @(posedge clk); while (!wready) @(posedge clk); wvalid <= 0;
            repeat (5) @(posedge clk);
            awaddr <= a; awvalid <= 1;
            @(posedge clk); while (!awready) @(posedge clk); awvalid <= 0;
            while (!bvalid) @(posedge clk);
            @(posedge clk); bready <= 0;
        end
    endtask
```

A write in the unusual but legal order: the data channel completes first, and the address
arrives five cycles later. The HSM's write channel claims to handle any order; T19 uses this
task to check that claim.

```verilog
    task axi_read(input [11:0] a, output [31:0] d);
        begin
            @(posedge clk);
            araddr <= a; arvalid <= 1; rready <= 1;
            @(posedge clk); while (!arready) @(posedge clk);
            arvalid <= 0;
            while (!rvalid) @(posedge clk);
            d = rdata;
            @(posedge clk); rready <= 0;
        end
    endtask
```

- Offer the address and be ready to receive data.
- When `arready` is seen, withdraw the address.
- When `rvalid` is seen, copy `rdata` into the output argument `d` (a blocking `=`, so the value
  is available to the caller immediately). One edge later, withdraw `rready`.

---

## 5.5 HSM helper tasks

These build HSM operations out of bus transfers, the same way `sw/hsm.c` does in C.

```verilog
    task write_din(input [127:0] v);
        begin
            axi_write(12'h020, v[127:96]); axi_write(12'h024, v[95:64]);
            axi_write(12'h028, v[63:32]);  axi_write(12'h02C, v[31:0]);
        end
    endtask
```

Writes a 128-bit block as four 32-bit words, most significant first, to `DIN0`–`DIN3`.

```verilog
    task read_dout(output [127:0] v);
        reg [31:0] t;
        begin
            axi_read(12'h030, t); v[127:96] = t; axi_read(12'h034, t); v[95:64] = t;
            axi_read(12'h038, t); v[63:32]  = t; axi_read(12'h03C, t); v[31:0]  = t;
        end
    endtask
```

Reads `DOUT0`–`DOUT3` through the temporary `t` and assembles the 128-bit result.

```verilog
    task wait_done(output [31:0] st);
        integer guard;
        begin
            guard = 0;
            axi_read(12'h008, st);
            while (!st[1] && guard < 1000) begin axi_read(12'h008, st); guard = guard + 1; end
            if (guard >= 1000) begin $display("  FAIL DONE timeout"); errors = errors + 1; end
        end
    endtask
```

Polls `STATUS` until bit 1 (DONE) is set and returns the last status read. `guard` limits the
loop to 1000 reads, so a design bug that leaves the device stuck produces a clear failure
message instead of a simulation that never ends.

```verilog
    task run_cmd(input [7:0] cmd, input [127:0] in, output [127:0] out, output [31:0] st, output [31:0] ec);
        begin
            write_din(in);
            axi_write(12'h004, {24'h0, cmd});
            wait_done(st);
            axi_read(12'h00C, ec);
            read_dout(out);
        end
    endtask
```

One complete command: write the input, write the opcode to `CMD` (padded to 32 bits with zeros),
wait for DONE, then read the error code and the output.

```verilog
    // Reset leaves the device LOCKED; wait until the chip ID has been read
    task hw_reset_locked;
        begin
            rst_n = 0; repeat (3) @(posedge clk); rst_n = 1; repeat (100) @(posedge clk);
        end
    endtask

    // Send UNLOCK with a code, wait for the result
    task unlock(input [127:0] code, output [31:0] st, output [31:0] ec);
        begin
            write_din(code); axi_write(12'h004, 32'h10);
            wait_done(st); axi_read(12'h00C, ec);
        end
    endtask

    // Reset + unlock + soft reset: READY with clean flags, as after week 1 reset
    task hw_reset;
        reg [31:0] s, e;
        begin
            hw_reset_locked; unlock(GOOD_CODE, s, e); axi_write(12'h040, 32'h1);
        end
    endtask
```

Since week 2 a reset leaves the device **locked**, so three tasks share the work:

- `hw_reset_locked` pulls the reset line low for three cycles, releases it, and waits 100
  cycles, long enough for the chip ID to be read (97 cycles, see
  [9.4](09-week2-ip-protection.md#94-reading-the-chip-id-device_dnav)).
- `unlock` writes a code to `DIN`, sends `UNLOCK` (`0x10`) and waits for the answer.
- `hw_reset` does both with the correct code and then a soft reset, which clears the DONE flag
  of the unlock. The result is the same clean READY device the week 1 tests expect, so T1–T19
  did not have to change. The fault tests start from a clean device each time, because each of
  them ends with the device zeroized.

```verilog
    // Expect: ZEROIZED, ERR set, ERRCODE = ERR_FAULT, nothing in DOUT
    task expect_fault(input [8*96-1:0] msg);
        reg [31:0] s, e; reg [127:0] o;
        begin
            axi_read(12'h008, s); axi_read(12'h00C, e); read_dout(o);
            check(s[7:4] == 4'd4 && s[2] && e == 8'h06 && o == 128'h0, msg);
        end
    endtask
```

The common check after a fault injection: the state field of `STATUS` is 4 (`ST_ZEROIZED`), ERR is
set, `ERRCODE` is 6 (`ERR_FAULT`), and no result is visible in `DOUT`.

```verilog
    task check(input cond, input [8*96-1:0] msg);
        begin
            if (cond) $display("  OK   %0s", msg);
            else begin $display("  FAIL %0s", msg); errors = errors + 1; end
        end
    endtask
```

Prints `OK` or `FAIL` with a message, and counts failures. Classic Verilog has no string type, so
text is passed as a bit vector: `[8*96-1:0]` holds up to 96 ASCII characters of 8 bits each.
`%0s` prints it without the leading padding.

---

## 5.6 Functional tests T1–T10

```verilog
    localparam [127:0] PT = 128'h00112233445566778899aabbccddeeff;   // FIPS-197 C.1
    localparam [127:0] CT = 128'h69c4e0d86a7b0430d8cdb78070b4c55a;

    reg [127:0] out, pt, ct, back;
    reg [31:0]  st, ec, r32;
    integer i, f, trig_cycles;
    reg [3:0] bad_states [0:3];

    always @(posedge clk) if (trig) trig_cycles = trig_cycles + 1;
```

- `PT` and `CT` are the official plaintext and ciphertext from FIPS-197 Appendix C.1.
- `bad_states` is a small array (a *memory* in Verilog terms: four entries of 4 bits) holding the
  unspecified state values T11 injects.
- The `always` block counts how many clock edges `lab_trigger` is high.

```verilog
    initial begin
        awvalid = 0; wvalid = 0; bready = 0; arvalid = 0; rready = 0;
        awaddr = 0; wdata = 0; wstrb = 0; araddr = 0;
        bad_states[0] = 4'd0; bad_states[1] = 4'd6; bad_states[2] = 4'd7; bad_states[3] = 4'd15;
        $display("Build: LAB_BUILD = %0d", LAB);
        hw_reset;
```

Start with every bus signal inactive, fill `bad_states`, print which build is under test, and
bring the device to READY with `hw_reset`.

**T1 — ID register.** `axi_read(12'h000, r32)` must return `0x48534D01`: the bus works and the
right design responds.

**T2 — GET_INFO.**

```verilog
        run_cmd(8'h01, 128'h0, out, st, ec);
        check(out[127:96] == 32'h48534D01 && out[63:32] == 32'h1 && !st[2], "GET_INFO: ID and slot mask (slot 0 only)");
        check(out[95:64] == (LAB ? 32'h80000007 : 32'h00000007), "GET_INFO: feature bits match the build");
```

`DOUT0` must hold the ID and `DOUT2` the slot mask `0x1`, ERR must be clear, and the feature word
must report encrypt, decrypt and the metering lock (bits 0–2), plus bit 31 only in the lab build.

**T3 and T4 — the official test vector.**

```verilog
        trig_cycles = 0;
        axi_write(12'h010, 0);
        run_cmd(8'h02, PT, out, st, ec);
        check(out == CT && !st[2], "AES-128(000102..0f, 001122..ff) == 69c4e0d8...c55a");
        axi_read(12'h080, r32);
        check(LAB ? (r32 == 11 && trig_cycles == 10) : (r32 == 0 && trig_cycles == 0),
              "LAB_CYCLES and trigger match the build (lab: 11 / 10, production: 0 / 0)");
```

Select slot 0, encrypt `PT`, and compare with `CT`. In the lab build `LAB_CYCLES` must be 11 and
the trigger high for exactly the 10 AES cycles; in the production build both must be 0, which
proves the measurement helpers are really gone. T4 does the same in the other direction with
`DECRYPT` (22 cycles in the lab build).

**T5 — 2000 random round trips.**

```verilog
        f = $fopen("vectors.txt", "w");
        begin : rnd
            integer bad; bad = 0;
            for (i = 0; i < N_RANDOM; i = i + 1) begin
                pt = {$random, $random, $random, $random};
                run_cmd(8'h02, pt, ct, st, ec);
                $fdisplay(f, "%032h %032h", pt, ct);
                run_cmd(8'h03, ct, back, st, ec);
                if (back !== pt || ct === pt) bad = bad + 1;
            end
            check(bad == 0, "DECRYPT(ENCRYPT(x)) == x for all blocks");
        end
        $fclose(f);
```

- `$fopen` opens `vectors.txt` for writing; `f` is its handle.
- `begin : rnd` names the block, which Verilog-2001 requires in order to declare the local
  variable `bad` inside it.
- `{$random, $random, $random, $random}` joins four 32-bit random numbers into a 128-bit
  plaintext. `$random` is deterministic: every run uses the same sequence, so a failure can always
  be reproduced.
- Each plaintext is encrypted, the pair is written to the file (`%032h` = 32 hex digits with
  leading zeros), and the ciphertext is decrypted again.
- A block counts as bad if decryption does not return the original or if the ciphertext equals
  the plaintext.

This test proves that decryption undoes encryption. On its own it would not catch a design that
implements the wrong cipher consistently in both directions; that is what `check_vectors.py` is
for.

**T6 — error codes.** Select empty slot 3 and expect `ERR_SLOT_EMPTY`; send undefined opcode
`0x77` and expect `ERR_UNKNOWN`; send the reserved `SIGN` opcode and expect `ERR_NOT_IMPL`.

**T7 — a command while busy.**

```verilog
        write_din(PT);
        axi_write(12'h004, 8'h02);
        axi_write(12'h004, 8'h02);
        axi_read(12'h008, st);
        check(st[0] && st[3] && !st[1] && !st[2], "second command: REJ set, running operation still BUSY without DONE/ERR");
        wait_done(st); axi_read(12'h00C, ec); read_dout(out);
        check(out == CT && !st[2] && ec == 8'h00, "first operation completed with a clean status");
```

Two `ENCRYPT` writes back to back. One bus write takes only a few cycles while encryption takes
10, so the second always arrives while the device is busy. The first check requires that only
`REJ` is set: BUSY still 1, DONE and ERR still 0. The second requires that the first operation
then completes with the right ciphertext and a clean status. The earlier design failed both
checks: it showed BUSY, DONE and ERR at the same time and left ERR set after a successful
operation.

**T8 — zeroize.**

```verilog
        axi_write(12'h004, 8'hFF);
        axi_read(12'h008, st); check(st[7:4] == 4'd4 && !st[2], "state = ZEROIZED, no error");
        read_dout(out); check(out == 128'h0, "DOUT cleared");
        run_cmd(8'h02, PT, out, st, ec); check(st[2] && ec == 8'h04 && out == 0, "ENCRYPT -> ERR_ZEROIZED, no output");
        run_cmd(8'h01, PT, out, st, ec); check(st[2] && ec == 8'h04, "GET_INFO also rejected");
        axi_write(12'h040, 32'h1);
        axi_read(12'h008, st); check(st[7:4] == 4'd4, "soft reset does not leave ZEROIZED");
```

Zeroize through `CMD` and verify: state 4 without an error (a requested zeroize is not a fault),
outputs cleared, `ENCRYPT` and `GET_INFO` rejected with `ERR_ZEROIZED`, and a soft reset leaves
the device zeroized.

**T10 — hardware reset.** `hw_reset` followed by an encryption: only a hardware reset brings the
device back. T10 runs *before* T9 because the device is still zeroized after T8, and T9 needs a
working device.

**T9 — zeroize in the middle of an operation.**

```verilog
        write_din(PT);
        axi_write(12'h004, 8'h02);
        axi_write(12'h040, 32'h2);
        repeat (30) @(posedge clk);
        read_dout(out); axi_read(12'h008, st);
        check(out == 128'h0 && st[7:4] == 4'd4, "partial result not released, state ZEROIZED");
        check(dut.u_aes.rk == 128'h0 && dut.u_aes.state == 128'h0, "AES core internal registers cleared");
```

Start an encryption and immediately zeroize through `CTRL` bit 1. Wait long enough for the
encryption to have finished had it not been aborted, then check that no result was released, the
device is zeroized, and the round key and state registers inside the core really are zero.

---

## 5.7 Fault and robustness tests T11–T19

These tests come from the week 1 security review. Each one recreates a situation outside the
specification and checks that the device answers it safely.

**T11 — unspecified device states.**

```verilog
        for (i = 0; i < 4; i = i + 1) begin
            hw_reset;
            @(negedge clk); dut.hsm_state = bad_states[i];
            repeat (3) @(posedge clk);
            expect_fault("state forced to an unspecified value -> ZEROIZED + ERR_FAULT");
        end
        run_cmd(8'h02, PT, out, st, ec); check(st[2] && ec == 8'h04 && out == 0, "ENCRYPT afterwards -> ERR_ZEROIZED");
        axi_write(12'h040, 32'h1); axi_read(12'h008, st); check(st[7:4] == 4'd4, "soft reset cannot recover it");
```

For each of the values 0, 6, 7 and 15, start from a clean device and overwrite `hsm_state` on a
falling clock edge, between two rising edges, as a bit flip would. Value 0 is also what the
register holds at power-up before reset; value 6 is the first value above the legal ones. (Value 1
was tested here in week 1; it is now the legal `ST_LOCKED`.) Every value must
lead straight to `ST_ZEROIZED` with `ERR_FAULT`. The last two checks confirm that the device then
refuses commands and that a soft reset cannot bring it back. The earlier design accepted ENCRYPT
in all of these states.

**T12 — illegal state inside the AES core.**

```verilog
        hw_reset; write_din(PT); axi_write(12'h004, 8'h02);
        wait (dut.u_aes.fsm == 3'd1); @(negedge clk); dut.u_aes.fsm = 3'd5;
        repeat (5) @(posedge clk);
        expect_fault("illegal AES state -> fault zeroize");
        check(dut.u_aes.busy == 1'b0 && dut.u_aes.rk == 128'h0 && dut.u_aes.state == 128'h0, "AES core wiped and not left busy");
```

Start an encryption, wait until the core is in `S_ENC`, and force its state register to the
unused value 5. The core must raise `fault`, the device must zeroize, and the core must be wiped
and no longer busy. The earlier design hung in BUSY forever.

**T13 — illegal round counter.** During encryption, when `round` is 3, it is set to 12, a value
the counter never takes. The device must zeroize with `ERR_FAULT`, and no ciphertext may be
released. (A jump between two *legal* values, such as 2 to 9, is not detected; that is a week 3
fault attack, see [3.11](03-aes-core.md#311-security-notes).)

**T14 — stuck in BUSY.**

```verilog
        hw_reset; @(negedge clk); dut.hsm_state = 4'd3;
        repeat (80) @(posedge clk);
        expect_fault("BUSY beyond the limit -> fault zeroize");
```

The device is put into `ST_BUSY` while the core is idle, so no completion will ever come. After
80 cycles the watchdog (limit 64) must have zeroized it.

**T15 — opcode upper bits.**

```verilog
        hw_reset; write_din(PT);
        axi_write(12'h004, 32'h00000102); wait_done(st); axi_read(12'h00C, ec); read_dout(out);
        check(st[2] && ec == 8'h01 && out == 0, "0x00000102 -> ERR_UNKNOWN, not ENCRYPT");
        axi_write(12'h004, 32'h000001FF); wait_done(st); axi_read(12'h00C, ec);
        check(st[7:4] == 4'd2 && ec == 8'h01, "0x000001FF -> ERR_UNKNOWN, not ZEROIZE");
```

A value whose low byte is a valid opcode but whose upper bits are not zero must be rejected, both
for ENCRYPT and for ZEROIZE. The earlier design executed `0x00000102` as an encryption.

**T16 — address aliasing.** A read from `0x100` must return 0, not the ID, and a write of ENCRYPT
to `0x104` must have no effect: the status afterwards is exactly `0x20` (state READY, no flags).
With the earlier 8-bit decode, both addresses behaved like `0x000` and `0x004`.

**T17 — a flipped `key_valid` bit.**

```verilog
        hw_reset; @(negedge clk); dut.key_valid = 8'b0000_0011;
        axi_write(12'h010, 1); run_cmd(8'h02, PT, out, st, ec);
        check(st[2] && ec == 8'h03 && out == 0, "slot 1 -> ERR_SLOT_EMPTY, no zero-key encryption");
```

Mark slot 1 as valid by flipping one bit, then encrypt with slot 1. The device must still refuse.
The earlier design encrypted with slot 1's all-zero key; its output was identical to
AES-128 with a zero key, checked independently with pycryptodome during the review.

**T18 — data hygiene.**

```verilog
        hw_reset; axi_write(12'h010, 0); run_cmd(8'h03, CT, out, st, ec);
        axi_read(12'h020, r32); check(r32 == 32'h0, "DIN reads as 0");
        check(dut.din == 128'h0, "DIN wiped after the operation");
        axi_write(12'h004, 8'h77); wait_done(st); read_dout(out);
        check(out == 128'h0, "next command clears the previous result from DOUT");
        run_cmd(8'h03, CT, out, st, ec); axi_write(12'h040, 32'h1); read_dout(out);
        check(out == 128'h0, "soft reset wipes DOUT");
```

After a decryption: `DIN` is not readable and has been wiped inside the device; the next command,
even a failing one, clears the old result; and a soft reset wipes `DOUT` too.

**T19 — bus details.** A write with the data before the address must work; a write with only byte
strobe 0 set must change only the lowest byte of `DIN0`; and `CMD` and `CTRL` must read as 0.

---

## 5.8 Week 2 tests T20–T26

These tests check the metering lock and the watermark described in
[9. Week 2: IP protection](09-week2-ip-protection.md). All of them use `hw_reset_locked`, so the
device starts LOCKED.

**T20 — reset enters LOCKED.**

```verilog
        hw_reset_locked;
        axi_read(12'h008, st); check(st[7:4] == 4'd1, "state after reset = LOCKED");
        run_cmd(8'h02, PT, out, st, ec); check(st[2] && ec == 8'h07 && out == 0, "ENCRYPT while locked -> ERR_LOCKED, no output");
        run_cmd(8'h01, 128'h0, out, st, ec); check(!st[2] && out[127:96] == 32'h48534D01, "GET_INFO allowed while locked");
        axi_write(12'h040, 32'h1); axi_read(12'h008, st); check(st[7:4] == 4'd1, "soft reset does not leave LOCKED");
        axi_read(12'h090, r32); out[95:64] = r32; axi_read(12'h094, r32); out[63:32] = r32; axi_read(12'h098, r32); out[31:0] = r32;
        axi_read(12'h09C, st);
        check(out[95:0] == DNA && st[0], "CHIP_ID shows the device DNA and is marked valid");
```

The state field must be 1. `ENCRYPT` must fail with `ERR_LOCKED` (7) and produce nothing;
`GET_INFO` must still work, because software needs it to identify the device. A soft reset must
not leave LOCKED. Finally the three `CHIP_ID` words must give back exactly the simulated `DNA`,
and bit 0 of `METER` must say it is valid. The line `out[95:64] = r32; ...` reuses the 128-bit
`out` variable to collect the 96 bits.

**T21 — wrong code.**

```verilog
        unlock(GOOD_CODE ^ 128'h1, st, ec); read_dout(out);
        check(st[2] && ec == 8'h08 && st[7:4] == 4'd1, "-> ERR_BAD_CODE, still LOCKED");
        check(out == 128'h0 && dut.din == 128'h0, "expected code never appears in DOUT, DIN wiped");
        axi_read(12'h09C, st); check(st[2:1] == 2'd1, "failed attempt counted");
```

`GOOD_CODE ^ 128'h1` flips the lowest bit of the correct code: the closest possible wrong
answer. The device must report `ERR_BAD_CODE` (8) and stay LOCKED; `DOUT` must still be zero,
which proves the expected code computed inside is not leaked; `din` must be wiped; and bits
`[2:1]` of `METER` must count one failure.

**T22 — correct code unlocks.** The right code gives READY, clears the counter, the official
test vector then encrypts correctly, and a second `UNLOCK` in READY is a harmless no-op.

**T23 — three wrong codes zeroize.**

```verilog
        for (i = 0; i < 3; i = i + 1) unlock(128'hBAD, st, ec);
        axi_read(12'h008, st); check(st[7:4] == 4'd4 && dut.key_valid == 8'h0, "third failure -> ZEROIZED, key slots invalid");
        unlock(GOOD_CODE, st, ec); check(st[2] && ec == 8'h04 && st[7:4] == 4'd4, "correct code afterwards -> ERR_ZEROIZED");
```

After three wrong codes the device is ZEROIZED and `key_valid` is empty; even the right code no
longer helps.

**T24 — soft reset during the check.** `UNLOCK` is sent with the correct code and a soft reset
follows immediately, while the core is still computing. The device must go back to LOCKED. If
it returned to READY, as an aborted encryption does, aborting the check would open the lock
without any code.

**T25 — UNLOCK before the chip ID is ready.** Right after reset, before the 97 cycles of the ID
readout have passed, `UNLOCK` must be refused with `ERR_LOCKED` and must not count as a failed
attempt.

**T26 — watermark dump.**

```verilog
        f = $fopen("wm_dump.txt", "w");
        begin : wm
            integer nz; nz = 0;
            for (i = 12'h400; i < 12'h800; i = i + 4) begin
                axi_read(i[11:0], r32); $fdisplay(f, "%03h %08h", i[11:0], r32);
                if (r32 != 0) nz = nz + 1;
            end
            check(nz == 32, "exactly 32 marked words in 0x400-0x7FC");
        end
        $fclose(f);
        axi_read(12'h3FC, r32); axi_read(12'h800, st); check(r32 == 0 && st == 0, "outside the region holes still read 0");
```

Every word of `0x400`–`0x7FC` is read and written to `wm_dump.txt` as `ADDR VALUE` lines, the
same format `hsm_test -w` prints on the board. Exactly 32 words must be non-zero (one per
window, see [9.6](09-week2-ip-protection.md#96-the-watermark)), and the addresses just outside
the region must still read 0. `i[11:0]` takes the low 12 bits of the integer loop variable as an
address. The Makefile then runs `ip_protect.py verify` on the file.

---

## 5.9 The watchdog

```verilog
    initial begin #50_000_000; $display("TIMEOUT"); $finish; end
endmodule
```

A second `initial` block runs in parallel with the tests. If they have not finished after
50,000,000 ns (50 ms of simulated time, far more than the roughly 2.7 ms they need), it stops the
simulation. Underscores in numbers are only for readability. (This is the testbench's own
watchdog; the HSM's watchdog for a stuck core is described in
[4.9](04-hsm-top.md#49-decode-wires-fault-detection-and-set_error).)

---

## 5.10 `tools/check_vectors.py`

```python
#!/usr/bin/env python3
"""Check (plaintext, ciphertext) pairs from the simulation against an independent AES."""
import sys

try:
    from Crypto.Cipher import AES          # pycryptodome from pip
except ImportError:
    from Cryptodome.Cipher import AES      # Debian/Ubuntu package python3-pycryptodome
```

- `import sys` gives access to command-line arguments and the exit status.
- pycryptodome can be installed under two module names. Installed with `pip`, it is called
  `Crypto`; Ubuntu's `python3-pycryptodome` package installs it as `Cryptodome`, to avoid a clash
  with an older, unrelated library. The `try / except ImportError` accepts either.

```python
KEY = bytes.fromhex("000102030405060708090a0b0c0d0e0f")
```

The same key as `KEY0` in the hardware, converted from hex text to 16 raw bytes.

```python
def main():
    path = sys.argv[1] if len(sys.argv) > 1 else "vectors.txt"
    aes = AES.new(KEY, AES.MODE_ECB)
```

- The file name comes from the first command-line argument, or defaults to `vectors.txt`.
- `AES.MODE_ECB` (*electronic codebook*) encrypts each 16-byte block on its own, with no chaining
  between blocks. It is the raw block cipher, exactly what the hardware implements. (ECB is unsafe
  for encrypting real messages longer than one block, but it is the right mode for testing the
  cipher itself.)

```python
    total = bad = 0
    with open(path) as f:
        for line in f:
            pt, ct = line.split()
            total += 1
            if aes.encrypt(bytes.fromhex(pt)).hex() != ct.lower():
                bad += 1
                if bad <= 5:
                    print("MISMATCH:", pt, ct)
```

For each line: split it into the plaintext and the hardware's ciphertext, encrypt the plaintext
with the library, and compare the two as lowercase hex strings. The first five mismatches are
printed.

```python
    print(f"{total} vectors checked, {bad} mismatches")
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
```

Print a summary and exit with status 1 if anything differed, 0 otherwise. A non-zero exit status
makes `make sim` stop with an error.

---

## 5.11 Reading the output

A successful run prints, for each build:

```
Build: LAB_BUILD = 1
T1 ID register
  OK   ID == 0x48534D01
...
T11 unspecified hsm_state values (0, 6, 7, 15) force a fault zeroize
  OK   state forced to an unspecified value -> ZEROIZED + ERR_FAULT
...
T26 watermark region dump (checked by tools/ip_protect.py verify)
  OK   exactly 32 marked words in 0x400-0x7FC
...
RESULT: ALL TESTS PASSED
2000 vectors checked, 0 mismatches
author windows matched: 21/21
chance a foreign design matches by luck: below 2^-651
fingerprint: copy licensed to 'demo'
Build: LAB_BUILD = 0
...
RESULT: ALL TESTS PASSED
```

If a check fails, its line says `FAIL` and the summary reports the number of failures. Good first
steps when that happens:

- Add `$dumpfile("wave.vcd"); $dumpvars(0, tb_hsm_top);` at the start of the main `initial`
  block, re-run, and open `build/wave.vcd` in a waveform viewer such as GTKWave to see every
  signal over time.
- Add a `$display` inside the relevant state of `aes_core.v` to print intermediate values and
  compare them with the round-by-round tables in FIPS-197 Appendix C.1.
