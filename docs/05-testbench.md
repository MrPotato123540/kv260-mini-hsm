# 5. Verification: `hw/tb/tb_hsm_top.v` and `tools/check_vectors.py`

**What they do:** prove, before anything is loaded onto the board, that the design computes
AES correctly and enforces its security rules.

- `tb_hsm_top.v` is a **testbench**: Verilog code that only runs in a simulator. It plays the
  role of the ARM processor, drives the HSM through its AXI4-Lite interface, and checks every
  answer.
- `check_vectors.py` takes 2000 random results from the simulation and re-computes them with
  an independent AES library.

**How to run:**

```bash
make sim
```

which runs these three commands:

```bash
iverilog -g2012 -I hw/rtl -o build/sim hw/tb/tb_hsm_top.v hw/rtl/hsm_top.v hw/rtl/aes_core.v
cd build && vvp -n sim
python3 tools/check_vectors.py build/vectors.txt
```

- `iverilog` compiles Verilog into a simulation program. `-g2012` enables the
  SystemVerilog-2012 language level, needed for `fork ... join` and `automatic` tasks used in
  the testbench. `-I hw/rtl` tells it where to find the `` `include ``d file
  `aes_sbox_funcs.vh`. `-o build/sim` names the output.
- `vvp` runs the compiled simulation. `-n` makes it exit at `$finish` instead of dropping into
  an interactive prompt, which matters when it is run from a script or Makefile.
- The Python script then checks the vectors file the simulation wrote.

**Contents**

- [5.1 Why a testbench, and why an independent check](#51-why-a-testbench-and-why-an-independent-check)
- [5.2 Testbench-only Verilog features](#52-testbench-only-verilog-features)
- [5.3 Clock, signals and the device under test](#53-clock-signals-and-the-device-under-test)
- [5.4 The AXI4-Lite master tasks](#54-the-axi4-lite-master-tasks)
- [5.5 HSM helper tasks](#55-hsm-helper-tasks)
- [5.6 The tests](#56-the-tests)
- [5.7 The watchdog](#57-the-watchdog)
- [5.8 `tools/check_vectors.py`](#58-toolscheck_vectorspy)
- [5.9 Reading the output](#59-reading-the-output)

---

## 5.1 Why a testbench, and why an independent check

Finding a bug on real hardware is slow: every change means minutes of synthesis and
implementation, and inside the chip you cannot see most signals. In simulation the full
test suite finishes in well under a minute, every signal is visible, and tests can be repeated exactly.

A testbench written by the same person who wrote the design has a weakness: both can contain
the same misunderstanding. If the designer believes ShiftRows rotates right, the test will
expect right rotation too, and both will agree. Two measures protect against this:

1. The fixed test (T3, T4) uses the **official FIPS-197 vector**, which neither the design nor
   the test author chose.
2. The 2000 random results are checked by **pycryptodome**, an AES implementation written by
   other people and used by many projects.

---

## 5.2 Testbench-only Verilog features

The testbench is never synthesized, so it can use features that have no hardware meaning.

- **`initial begin ... end`** runs once, starting at simulation time 0. Unlike `always`, it does
  not repeat. Several `initial` blocks all start at time 0 and run in parallel.
- **`#5`** waits 5 time units (5 ns here, because of `` `timescale 1ns / 1ps ``).
- **`@(posedge clk)`** waits until the next rising edge of `clk`.
- **`repeat (n) ...`** repeats a statement `n` times.
- **`fork ... join`** starts several blocks in parallel and continues only when all of them
  have finished.
- **`task`** with `input` and `output` arguments, and time controls inside, works like a
  procedure that can take simulated time.
- **`===` and `!==`** compare including the unknown value `x` and the high-impedance value `z`.
  In simulation, an uninitialized signal is `x`; `x == 5` evaluates to `x`, which an `if`
  treats as false, so a bug could slip through silently. `===` always returns a clear 0 or 1.
- **System tasks** start with `$`: `$display` prints like `printf`, `$fopen`, `$fdisplay` and
  `$fclose` write files, `$random` returns a pseudo-random 32-bit number, `$finish` ends the
  simulation.
- **Hierarchical references** such as `dut.u_aes.rk` reach inside a module instance and read
  an internal signal directly. This is impossible on real hardware and is used here to prove
  that zeroize really clears the core's internals.

---

## 5.3 Clock, signals and the device under test

```verilog
// Testbench for hsm_top.
// Random (pt, ct) pairs are written to vectors.txt and checked by tools/check_vectors.py.
`timescale 1ns / 1ps

module tb_hsm_top;
    localparam N_RANDOM = 2000;

    reg clk = 0, rst_n = 0;
    always #5 clk = ~clk;   // 100 MHz
```

- A testbench module has no ports: nothing is outside it.
- `N_RANDOM` sets how many random blocks test T5 uses.
- `clk` and `rst_n` start at 0, so the design begins in reset.
- `always #5 clk = ~clk;` inverts the clock every 5 ns forever. One period is
  $5 + 5 = 10\ \text{ns}$, so the frequency is

$$
f = \frac{1}{10 \times 10^{-9}\ \text{s}} = 100\ \text{MHz}
$$

the same as `pl_clk0` on the board.

```verilog
    reg  [7:0]  awaddr; reg awvalid; wire awready;
    reg  [31:0] wdata;  reg [3:0] wstrb; reg wvalid; wire wready;
    wire [1:0]  bresp;  wire bvalid; reg bready;
    reg  [7:0]  araddr; reg arvalid; wire arready;
    wire [31:0] rdata;  wire [1:0] rresp; wire rvalid; reg rready;
    wire        trig;
```

Signals the testbench drives (the processor's side of the bus) are `reg`; signals the HSM
drives are `wire`.

```verilog
    hsm_top #(.LAB_BUILD(1)) dut (
        .s_axi_aclk(clk), .s_axi_aresetn(rst_n),
        ...
        .lab_trigger(trig)
    );

    integer errors = 0;
```

- `hsm_top #(.LAB_BUILD(1)) dut (...)` instantiates the design with the lab build enabled.
  `dut` stands for *device under test*. `KEY0` keeps its default, the FIPS-197 test key.
- `errors` counts failed checks.

---

## 5.4 The AXI4-Lite master tasks

These two tasks do exactly what the ARM processor does on the real bus. The protocol is
explained in [4.3 AXI4-Lite in detail](04-hsm-top.md#43-axi4-lite-in-detail).

```verilog
    task axi_write(input [7:0] a, input [31:0] d);
        begin
            @(posedge clk);
            awaddr <= a; awvalid <= 1; wdata <= d; wstrb <= 4'hF; wvalid <= 1; bready <= 1;
            fork
                begin : waw  @(posedge clk); while (!awready) @(posedge clk); awvalid <= 0; end
                begin : ww   @(posedge clk); while (!wready)  @(posedge clk); wvalid  <= 0; end
            join
            while (!bvalid) @(posedge clk);
            @(posedge clk); bready <= 0;
        end
    endtask
```

- Wait for a clock edge, so that all changes happen right after an edge, as they would in a
  real synchronous system.
- Offer the address and the data at the same time, with all four byte strobes enabled
  (`4'hF` = `1111`), and announce readiness for the response (`bready <= 1`).
- `fork ... join` starts two parallel threads. The first waits until `awready` is seen and
  then withdraws `awvalid`; the second does the same for `wready` and `wvalid`. Running them in
  parallel is necessary because the slave may accept address and data on different edges.
  `: waw` and `: ww` are block names.
- After both are accepted, wait for `bvalid`, the write response. One edge later, withdraw
  `bready`.

```verilog
    task axi_read(input [7:0] a, output [31:0] d);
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
- When `rvalid` is seen, copy `rdata` into the output argument `d`. A blocking `=` is used so
  the value is available to the caller immediately.
- One edge later, withdraw `rready`.

---

## 5.5 HSM helper tasks

These build HSM operations out of bus transfers, the same way `sw/hsm.c` does in C.

```verilog
    task write_din(input [127:0] v);
        begin
            axi_write(8'h20, v[127:96]); axi_write(8'h24, v[95:64]);
            axi_write(8'h28, v[63:32]);  axi_write(8'h2C, v[31:0]);
        end
    endtask
```

Writes a 128-bit block as four 32-bit words, most significant first, to `DIN0`–`DIN3`.

```verilog
    task read_dout(output [127:0] v);
        reg [31:0] t;
        begin
            axi_read(8'h30, t); v[127:96] = t; axi_read(8'h34, t); v[95:64] = t;
            axi_read(8'h38, t); v[63:32]  = t; axi_read(8'h3C, t); v[31:0]  = t;
        end
    endtask
```

Reads `DOUT0`–`DOUT3` through the temporary `t` and assembles the 128-bit result.

```verilog
    task wait_done(output [31:0] st);
        integer guard;
        begin
            guard = 0;
            axi_read(8'h08, st);
            while (!st[1] && guard < 1000) begin axi_read(8'h08, st); guard = guard + 1; end
            if (guard >= 1000) begin $display("  FAIL DONE timeout"); errors = errors + 1; end
        end
    endtask
```

Polls `STATUS` until bit 1 (DONE) is set and returns the last status read. `guard` limits the
loop to 1000 reads, so a design bug that leaves the device stuck in `ST_BUSY` produces a clear
failure message instead of a simulation that never ends.

```verilog
    task run_cmd(input [7:0] cmd, input [127:0] in, output [127:0] out, output [31:0] st, output [31:0] ec);
        begin
            write_din(in);
            axi_write(8'h04, {24'h0, cmd});
            wait_done(st);
            axi_read(8'h0C, ec);
            read_dout(out);
        end
    endtask
```

One complete command: write the input, write the opcode to `CMD` (padded to 32 bits), wait for
DONE, then read the error code and the output.

```verilog
    task check(input cond, input [8*64-1:0] msg);
        begin
            if (cond) $display("  OK   %0s", msg);
            else begin $display("  FAIL %0s", msg); errors = errors + 1; end
        end
    endtask
```

Prints `OK` or `FAIL` with a message, and counts failures. Classic Verilog has no string type,
so text is passed as a bit vector: `[8*64-1:0]` holds up to 64 ASCII characters of 8 bits each.
`%0s` prints it without the leading padding.

---

## 5.6 The tests

```verilog
    localparam [127:0] PT = 128'h00112233445566778899aabbccddeeff;   // FIPS-197 C.1
    localparam [127:0] CT = 128'h69c4e0d86a7b0430d8cdb78070b4c55a;

    reg [127:0] out, pt, ct, back;
    reg [31:0]  st, ec, r32;
    integer i, f, trig_cycles;

    always @(posedge clk) if (trig) trig_cycles = trig_cycles + 1;
```

- `PT` and `CT` are the official plaintext and ciphertext from FIPS-197 Appendix C.1.
- The `always` block counts how many clock edges `lab_trigger` is high. In week 4 the trigger
  starts the power measurements, so it must cover exactly the AES computation.

```verilog
    initial begin
        awvalid = 0; wvalid = 0; bready = 0; arvalid = 0; rready = 0;
        awaddr = 0; wdata = 0; wstrb = 0; araddr = 0;
        repeat (5) @(posedge clk); rst_n = 1; repeat (2) @(posedge clk);
```

Start with every bus signal inactive, hold reset for five clock cycles, release it, and wait
two more cycles for the design to settle.

**T1 — ID register.**

```verilog
        axi_read(8'h00, r32); check(r32 == 32'h48534D01, "ID == 0x48534D01");
```

The most basic check: the bus works and the right design responds.

**T2 — GET_INFO.**

```verilog
        run_cmd(8'h01, 128'h0, out, st, ec);
        check(out[127:96] == 32'h48534D01 && out[63:32] == 32'h1 && !st[2], "GET_INFO: ID and slot mask (slot 0 only)");
        check(out[95:64] == 32'h80000003, "GET_INFO: features = ENC|DEC|LAB");
```

`DOUT0` must hold the ID, `DOUT2` the slot mask `0x1` (only slot 0), ERR must be clear, and
`DOUT1` must report encrypt, decrypt and the lab build.

**T3 and T4 — the official test vector.**

```verilog
        trig_cycles = 0;
        axi_write(8'h10, 0);
        run_cmd(8'h02, PT, out, st, ec);
        check(out == CT && !st[2], "AES-128(000102..0f, 001122..ff) == 69c4e0d8...c55a");
        axi_read(8'h80, r32); $display("       LAB_CYCLES (encrypt) = %0d, trigger high = %0d cycles", r32, trig_cycles);
```

Select slot 0, encrypt `PT`, and compare with `CT`. Also print `LAB_CYCLES` and the trigger
length (expected: 11 and 10). T4 does the same in the other direction with `DECRYPT`
(expected `LAB_CYCLES` = 22).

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
  plaintext. `$random` is deterministic: every run uses the same sequence, so a failure can
  always be reproduced.
- Each plaintext is encrypted, the pair is written to the file (`%032h` = 32 hex digits with
  leading zeros), and the ciphertext is decrypted again.
- A block counts as bad if decryption does not return the original (`back !== pt`) or if the
  ciphertext equals the plaintext (`ct === pt`), which would mean nothing was encrypted.

This test proves that decryption undoes encryption. On its own it would not catch a design
that implements the wrong cipher consistently in both directions; that is what
`check_vectors.py` is for.

**T6 — error codes.**

```verilog
        axi_write(8'h10, 3);
        run_cmd(8'h02, PT, out, st, ec); check(st[2] && ec == 8'h03, "empty slot -> ERR_SLOT_EMPTY");
        axi_write(8'h10, 0);
        run_cmd(8'h77, PT, out, st, ec); check(st[2] && ec == 8'h01, "unknown opcode -> ERR_UNKNOWN");
        run_cmd(8'h20, PT, out, st, ec); check(st[2] && ec == 8'h05, "SIGN (not yet) -> ERR_NOT_IMPL");
```

Select empty slot 3 and expect `ERR_SLOT_EMPTY`; send undefined opcode `0x77` and expect
`ERR_UNKNOWN`; send the reserved `SIGN` opcode and expect `ERR_NOT_IMPL`.

**T7 — a command while busy.**

```verilog
        write_din(PT);
        axi_write(8'h04, 8'h02);
        axi_write(8'h04, 8'h02);
        axi_read(8'h0C, ec); check(ec == 8'h02, "second command -> ERR_BUSY");
        wait_done(st); read_dout(out);
        check(out == CT, "first operation still completed correctly");
```

Two `ENCRYPT` writes back to back, without waiting in between. One bus write takes only a few
cycles, while encryption takes 10, so the second one always arrives while the device is busy
and must be rejected with `ERR_BUSY`. The test then checks that the first operation was not
disturbed and still produced the correct ciphertext.

**T8 — zeroize.**

```verilog
        axi_write(8'h04, 8'hFF);
        axi_read(8'h08, st); check(st[7:4] == 4'd4, "state = ZEROIZED");
        read_dout(out); check(out == 128'h0, "DOUT cleared");
        run_cmd(8'h02, PT, out, st, ec); check(st[2] && ec == 8'h04 && out == 0, "ENCRYPT -> ERR_ZEROIZED, no output");
        run_cmd(8'h01, PT, out, st, ec); check(st[2] && ec == 8'h04, "GET_INFO also rejected");
        axi_write(8'h40, 32'h1);
        axi_read(8'h08, st); check(st[7:4] == 4'd4, "soft reset does not leave ZEROIZED");
```

Zeroize through `CMD`, then verify: the state field of `STATUS` is 4, the output registers are
zero, both `ENCRYPT` and `GET_INFO` are rejected with `ERR_ZEROIZED`, and writing the soft
reset bit (`CTRL` = 1) leaves the device in `ST_ZEROIZED`.

**T10 — hardware reset.**

```verilog
        rst_n = 0; repeat (3) @(posedge clk); rst_n = 1; repeat (2) @(posedge clk);
        run_cmd(8'h02, PT, out, st, ec); check(out == CT && !st[2], "ENCRYPT works again after reset");
```

Pull the reset line low for three cycles and release it. The device must work again. T10 runs
*before* T9 because the device is still zeroized after T8, and T9 needs a working device.

**T9 — zeroize in the middle of an operation.**

```verilog
        write_din(PT);
        axi_write(8'h04, 8'h02);
        axi_write(8'h40, 32'h2);
        repeat (30) @(posedge clk);
        read_dout(out); axi_read(8'h08, st);
        check(out == 128'h0 && st[7:4] == 4'd4, "partial result not released, state ZEROIZED");
        check(dut.u_aes.rk == 128'h0 && dut.u_aes.state == 128'h0, "AES core internal registers cleared");
```

Start an encryption and immediately zeroize through the second path, `CTRL` bit 1 (`32'h2`).
Wait 30 cycles, long enough for the encryption to have finished had it not been aborted. Then
check that no result was released and that the device is zeroized. The last check reaches
inside the AES core and confirms that the round key and state registers really are zero. This
is the strongest evidence that zeroize leaves nothing behind.

```verilog
        $display("");
        if (errors == 0) $display("RESULT: ALL TESTS PASSED");
        else             $display("RESULT: %0d FAILURES", errors);
        $finish;
    end
```

Print the summary and end the simulation.

**Which test covers which security property** (see
[4.13](04-hsm-top.md#413-security-properties-and-how-the-code-enforces-them)):

| Property | Test |
|---|---|
| Correct AES | T3, T4, T5 + `check_vectors.py` |
| Commands cannot overlap; running operation undisturbed | T7 |
| Zeroize clears outputs and blocks all commands | T8 |
| Software cannot undo zeroize | T8 |
| Only hardware reset restores the device | T10 |
| Zeroize works while busy and clears the core internals | T9 |
| Trigger covers exactly the AES computation | T3 (printed) |

---

## 5.7 The watchdog

```verilog
    initial begin #50_000_000; $display("TIMEOUT"); $finish; end
endmodule
```

A second `initial` block runs in parallel with the tests. If the tests have not finished after
50,000,000 ns (50 ms of simulated time, far more than the roughly 2.7 ms they need), it stops
the simulation. Underscores in numbers are only for readability.

---

## 5.8 `tools/check_vectors.py`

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
  `Crypto`; Ubuntu's `python3-pycryptodome` package installs it as `Cryptodome`, to avoid a
  clash with an older, unrelated library. The `try / except ImportError` accepts either.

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
- `AES.MODE_ECB` (*electronic codebook*) encrypts each 16-byte block on its own, with no
  chaining between blocks. It is the raw block cipher, exactly what the hardware implements.
  (ECB is unsafe for encrypting real messages longer than one block, but it is the right mode
  for testing the cipher itself.)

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
printed so that a failure can be investigated without flooding the terminal.

```python
    print(f"{total} vectors checked, {bad} mismatches")
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
```

Print a summary and exit with status 1 if anything differed, 0 otherwise. A non-zero exit
status makes `make sim` stop with an error, so the check can be used in automated builds.

---

## 5.9 Reading the output

A successful run looks like this:

```
T1 ID register
  OK   ID == 0x48534D01
T2 GET_INFO
  OK   GET_INFO: ID and slot mask (slot 0 only)
  OK   GET_INFO: features = ENC|DEC|LAB
T3 FIPS-197 C.1 encrypt
  OK   AES-128(000102..0f, 001122..ff) == 69c4e0d8...c55a
       LAB_CYCLES (encrypt) = 11, trigger high = 10 cycles
T4 FIPS-197 C.1 decrypt
  OK   AES-128^-1(CT) == PT
       LAB_CYCLES (decrypt) = 22
...
RESULT: ALL TESTS PASSED
2000 vectors checked, 0 mismatches
```

If a check fails, its line says `FAIL` and the summary reports the number of failures. Good
first steps when that happens:

- Add `$dumpfile("wave.vcd"); $dumpvars(0, tb_hsm_top);` at the start of the main `initial`
  block, re-run, and open `build/wave.vcd` in a waveform viewer such as GTKWave to see every
  signal over time.
- Add a `$display` inside the relevant state of `aes_core.v` to print intermediate values and
  compare them with the round-by-round tables in FIPS-197 Appendix C.1.
