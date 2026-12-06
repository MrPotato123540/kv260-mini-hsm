# 9. Week 2: IP protection — metering lock, watermark and fingerprint

**What this is:** the week 2 layer of the HSM. The course's second week, *Intellectual Property
Protection*, asks how a designer can keep control of a design after handing it to someone
else. This chapter explains the lecture's three answers (watermarking, fingerprinting and
hardware metering), shows how each one was applied to the HSM, walks through the new code, and
ends with what the protection does **not** achieve yet.

**New and changed files**

| File | What changed |
|---|---|
| `hw/rtl/device_dna.v` | new: reads the chip's 96-bit factory ID |
| `hw/rtl/hsm_ip.vh` | new, generated: metering key and watermark function |
| `hw/rtl/hsm_top.v` | `ST_LOCKED`, `ST_UNLOCK`, `UNLOCK` command, `CHIP_ID`/`METER` registers, watermark in the read path ([4](04-hsm-top.md)) |
| `tools/ip_protect.py` | new: the designer's tool (`gen`, `unlock`, `verify`) |
| `hw/tb/tb_hsm_top.v` | locked reset, tests T20–T26 ([5.8](05-testbench.md#58-week-2-tests-t20t26)) |
| `sw/hsm.[ch]`, `sw/hsm_test.c` | `hsm_chip_id`, `hsm_unlock`, options `-i`, `-u`, `-w` ([6](06-software.md)) |

**Contents**

- [9.1 What week 2 teaches](#91-what-week-2-teaches)
- [9.2 Who is who on an FPGA](#92-who-is-who-on-an-fpga)
- [9.3 The metering lock](#93-the-metering-lock)
- [9.4 Reading the chip ID: `device_dna.v`](#94-reading-the-chip-id-device_dnav)
- [9.5 The generated file `hsm_ip.vh`](#95-the-generated-file-hsm_ipvh)
- [9.6 The watermark](#96-the-watermark)
- [9.7 The designer tool: `ip_protect.py`](#97-the-designer-tool-ip_protectpy)
- [9.8 Limits and open items](#98-limits-and-open-items)

---

## 9.1 What week 2 teaches

**Intellectual property (IP)** in hardware is a reusable design block: an AES core, a bus
interface, a whole processor. The lecture distinguishes three forms by how far the design has
been carried towards silicon:

| Form | What is delivered | Flexibility | Ease of copying |
|---|---|---|---|
| **Soft IP** | source code (Verilog) | highest | easiest |
| **Firm IP** | a synthesized netlist | medium | medium |
| **Hard IP** | a finished layout (or, on an FPGA, a bitstream) | lowest | hardest, but still possible |

Once an IP block leaves the designer, three things can go wrong: it can be **reverse
engineered**, **copied and resold** (piracy), or **overbuilt**, meaning the manufacturer simply
makes more chips than were ordered and sells the extra ones. The lecture separates two kinds of
defence:

- **Deterrents** do not stop the theft but make it provable afterwards. Watermarks and
  fingerprints belong here. As the lecture puts it, they "make the attackers think twice".
- **Protection** stops the misuse itself. Encryption, obfuscation and **active metering**
  belong here.

The three techniques of the week:

1. **Watermarking.** The designer turns a secret signature into extra design constraints and
   lets the normal tools find a design that satisfies both the original specification and the
   signature. The signature is then hidden in the design and can be shown later to prove
   authorship. The example the lecture builds on is the **don't-care watermark**: the inputs a
   specification leaves open are free, so the designer chooses some of them, according to the
   signature, and fixes their outputs.
2. **Fingerprinting.** The same idea with a different signature for each buyer, so that a pirated
   copy reveals *which* licensee leaked it.
3. **Hardware metering.** Against overbuilding, watermarks and fingerprints fail: the foundry
   does not claim authorship, and an overbuilt chip carrying a fingerprint would wrongly blame an
   innocent customer. Metering gives every chip a unique tag that the **design house**, not the
   foundry, controls. In **active** metering the tag also enables the chip: each chip starts
   locked, and only the design house can produce the input that unlocks it.

The lecture also lists what a good watermark must satisfy; section 9.6 checks the HSM's
watermark against each item.

---

## 9.2 Who is who on an FPGA

The lecture's roles come from chip manufacturing. On an FPGA the same roles exist, but the
"manufacturer" is whoever receives the bitstream and loads it into boards:

| Lecture role | In this project |
|---|---|
| Design house | us: we write the RTL and keep the secret used by `ip_protect.py` |
| Foundry / integrator | whoever gets `hsm.bit.bin` and puts it on KV260 boards |
| Customer / licensee | a buyer of a licensed copy, named when the copy is generated |
| Chip with a unique tag | each KV260; its FPGA has a 96-bit factory ID called **device DNA** |

What we built from the lecture:

| Lecture technique | In the HSM |
|---|---|
| Active metering: chip starts locked, design house unlocks each chip | `ST_LOCKED` after every reset, `UNLOCK` with a per-chip code ([9.3](#93-the-metering-lock)) |
| Unique tag per chip | device DNA, readable at `CHIP_ID` ([9.4](#94-reading-the-chip-id-device_dnav)) |
| Don't-care watermark | unused register addresses carry the author's signature ([9.6](#96-the-watermark)) |
| Fingerprint | part of the same signature identifies the licensee ([9.6](#96-the-watermark)) |

---

## 9.3 The metering lock

### The protocol

```
   board (owner)                               design house (us)
   ─────────────                               ─────────────────
   load bitstream  → HSM is LOCKED
   hsm_test -i     → chip ID (96 bits)  ───►   ip_protect.py unlock <ID>
                                               code = AES(METER_KEY, 0^32 || ID)
   hsm_test -u <code>              ◄───────    code (128 bits)
   HSM computes the same AES itself,
   compares, and goes to READY
```

An owner who never contacts us gets a device that refuses every useful command. Every chip has
a different ID, so a code bought for one board is worthless on another: the design house sees,
and controls, every chip that is put into use. That is the "reverse metering" idea of the
lecture: the user (design house) monitors the provider (the integrator).

### The mathematics

Write $K_m$ for the 128-bit metering key, $D$ for the 96-bit device DNA and $E_K(x)$ for AES-128
encryption of the block $x$ under key $K$. The code for a chip is

$$
c(D) = E_{K_m}\!\left(0^{32} \,\|\, D\right)
$$

where $0^{32}$ is 32 zero bits and $\|$ means "followed by", so the input is exactly one 128-bit
block. The HSM already contains an AES engine, and in this role it works as a **message
authentication code**: a short value that only a holder of the key can compute for a given
message. Two properties of AES give the lock its strength:

- Without $K_m$, $c(D)$ looks like a random 128-bit number, even to someone who knows the codes of
  many other chips. Seeing the code for board A does not help to compute the code for board B.
- Inside the HSM the check runs the *same* function, so the hardware never needs to store a
  list of valid codes; it recomputes the one value its own chip expects.

**Guessing.** A guess is right with probability $2^{-128}$. The device allows three wrong codes and
then zeroizes; a hardware reset (reloading the bitstream) gives three new attempts. After $r$
resets the chance of success is at most

$$
P \;\le\; \frac{3r}{2^{128}} .
$$

Even with $r = 10^{9}$ resets, $P \le 3 \cdot 10^{9} / (3.4 \cdot 10^{38}) \approx 8.8 \cdot 10^{-30}$.
The counter is therefore not what makes guessing hopeless; the 128-bit code is. The counter
limits a different attack: repeated tries combined with physical tricks (glitches, week 3),
where each attempt costs the attacker a reload and gives the device a chance to react.

### Where it lives in the code

The state machine is explained in [4.10](04-hsm-top.md#410-the-command-state-machine). In short:

```verilog
    // While checking an unlock code the core encrypts {0, DNA}; DIN holds the code.
    assign aes_in = (hsm_state == ST_UNLOCK) ? {32'h0, dna} : din;
```

During the check, the AES core's input is switched from `din` to the padded chip ID, and the key
is `METER_KEY`. When the core finishes:

```verilog
                if (aes_dout == din) begin
                    fail_cnt  <= 2'd0;
                    hsm_state <= ST_READY;
```

Its output, the expected code, is compared with what software wrote into `din`. The expected
code is never copied to `dout`, and `din` is wiped afterwards.

### How it relates to the lecture's two active-metering examples

- The **boosted finite state machine** adds flip-flops to the design's state machine. A chip
  powers up in a random state, chosen by its unclonable variation, and only the design house
  knows the input sequence that leads from that state to the real initial state. Our device has
  one dedicated locked state instead of a random one, because a random power-up state needs a
  PUF (week 6). What we kept is the core principle: the chip cannot work until it receives an
  input that only the design house can compute for that particular chip.
- The **external key** example adds control gates whose correct values come from the design
  house, computed with public-key cryptography. Our code plays the role of that key, but it is
  computed with a symmetric key that the hardware also holds. With RSA, which arrives in
  week 3, the design house could instead *sign* the chip ID and the HSM would only need the
  public key; then even a copy of the bitstream would not reveal how to make codes. Section 9.8
  explains why that matters.

In the lecture's classification the lock is **active** (it enables the chip), **internally
controlled** (the check is part of the design's own state machine), **extrinsic** (it adds
logic) and **functional** (without it, nothing works). Whether it is **unclonable** depends on
the tag, discussed in 9.8.

---

## 9.4 Reading the chip ID: `device_dna.v`

Every AMD UltraScale+ FPGA carries a factory-programmed identifier, readable from the PL
through a primitive called `DNA_PORTE2`. A **primitive** is a building block that exists as
real silicon; the code instantiates it rather than describing it. It behaves like a 96-bit shift
register: one control input (`READ`) loads the ID into it, another (`SHIFT`) moves it one bit to
the right per clock cycle, and the bit falling out appears on `DOUT`.

```verilog
module device_dna #(
    parameter [95:0] SIM_DNA = 96'h0123_4567_89AB_CDEF_1357_9BDF
)(
    input  wire        clk,
    input  wire        rst_n,
    output reg  [95:0] dna,
    output reg         valid
);
```

`SIM_DNA` is the value the simulation pretends to read. On the board it is only passed to the
primitive's simulation attribute and has no effect on the real ID. `valid` tells the rest of the
design when `dna` holds the complete ID.

```verilog
    // cnt 0 (also during reset): load; 1..96: shift one bit each
    reg  [6:0] cnt;
    wire       rd = (cnt == 7'd0);
    wire       sh = (cnt >= 7'd1) && (cnt <= 7'd96);
    wire       dout;
```

A 7-bit counter (0 to 127) sequences the readout. While it is 0, `READ` is high; from 1 to 96,
`SHIFT` is high, one cycle per bit. `rd` and `sh` depend only on the counter. An earlier version
also required `rst_n` to be high; in simulation this created a **race**: in the cycle where reset
was released, one `always` block could see the old value of `rst_n` and the other the new one,
so the ID was never loaded. Holding `READ` high during reset is harmless and removes the race.

```verilog
`ifdef SYNTHESIS
    DNA_PORTE2 #(.SIM_DNA_VALUE(SIM_DNA)) u_dna (
        .CLK(clk), .DIN(1'b0), .READ(rd), .SHIFT(sh), .DOUT(dout)
    );
`else
    reg [95:0] sr;
    always @(posedge clk)
        if (rd)      sr <= SIM_DNA;
        else if (sh) sr <= {1'b0, sr[95:1]};
    assign dout = sr[0];
`endif
```

- `` `ifdef SYNTHESIS `` selects code at compile time. Vivado's synthesis defines the macro
  `SYNTHESIS`, so the board gets the real primitive. Icarus Verilog does not define it, so the
  simulation gets the model below `` `else ``, which needs no vendor library.
- `DIN` would feed new bits into the top of the shift register; it is tied to 0 because nothing
  is written back.
- The model loads `SIM_DNA` on `rd` and shifts right on `sh`: `{1'b0, sr[95:1]}` drops bit 0 and
  pushes a 0 in at the top. `dout` is always the lowest bit.

```verilog
    always @(posedge clk) begin
        if (!rst_n) begin
            cnt <= 7'd0; dna <= 96'h0; valid <= 1'b0;
        end else if (!valid) begin
            cnt <= cnt + 7'd1;
            if (sh) dna <= {dout, dna[95:1]};   // bit 0 comes out first
            if (cnt == 7'd96) valid <= 1'b1;
        end
    end
endmodule
```

On every shift cycle the bit on `dout` is pushed in at the **top** of `dna` while the rest moves
down. The first bit out is bit 0 of the ID; after 96 shifts it has travelled all the way down to
`dna[0]`, and every other bit has landed in its own position. At count 96 the last bit is
captured and `valid` goes high; from then on the block does nothing. The whole readout takes
97 cycles, under one microsecond at 100 MHz. Test T25 checks that `UNLOCK` is refused before
that.

**Does the bit order matter?** Not for security. The value `hsm_test -i` prints is read from the
same `dna` register the HSM uses in its check, and the designer computes the code from exactly
that printed value. Even if the hardware's shift direction were the opposite of the model's,
both sides would see the same 96 bits. The printed ID might then look reversed compared with the
DNA that Vivado's hardware manager shows, which is cosmetic.

---

## 9.5 The generated file `hsm_ip.vh`

`hsm_top.v` includes a file that the designer tool writes:

```verilog
// Generated by tools/ip_protect.py gen -- do not edit.
// customer = demo   (DEMO secret)
localparam [127:0] METER_KEY = 128'hfed9bbbe29ff5cf56b07831c64a859d4;

// Watermark: unused addresses are don't cares; the signature picks which
// of them read a non-zero word. Everything else still reads 0.
function automatic [31:0] wm_word;
    input [11:0] a;
    begin
        case (a)
            12'h410: wm_word = 32'hC8EB6C43;
            12'h420: wm_word = 32'hF368649F;
            12'h454: wm_word = 32'h0D03BB1F;
```

and so on for 32 entries, ending with `default: wm_word = 32'h0;`.

- `METER_KEY` is the metering key $K_m$ from 9.3. It is a `localparam`, a constant built into the
  logic.
- `wm_word` is a **function**: combinational logic that maps a 12-bit address to a 32-bit word.
  `automatic` gives each call its own variables. The read multiplexer calls it for every address
  that is not a named register ([4.11](04-hsm-top.md#411-the-read-channel)).

The committed file is made with the **demo secret**, which is printed in the tool's source code
and therefore known to everyone. It exists so that the repository builds and simulates out of
the box. For a real build, generate the file with your own secret (9.7). The secret file is
ignored by git (`keys/`, `*.secret` in `.gitignore`).

---

## 9.6 The watermark

### The idea: unused addresses are don't cares

The register window has 1024 word addresses, and the specification names 19 of them. For all
the others, the week 1 rule is "read as 0", but in the language of the course they are inputs
whose output the specification never asked for: **don't cares**. The lecture's don't-care
watermark uses exactly such freedom: the signature picks some unspecified inputs and fixes
their outputs, and a design that happens to have those outputs by chance is extremely unlikely.

The lecture's example encodes the letters "DA" plus a parity bit as 15 bits, and then embeds
them **three bits at a time**: each 3-bit group selects one of eight still-unused don't-care
entries. The HSM does the same with a 96-bit signature over the address range
`0x400`–`0x7FC`.

### The construction

The signature has two parts,

$$
S = A \,\|\, F, \qquad A \in \{0,1\}^{64}, \quad F \in \{0,1\}^{32},
$$

where $A$ is the **author mark**, identical in every copy, and $F$ is the **fingerprint**, different
for every licensee. Both are derived from the designer's secret $s$ with HMAC-SHA256, a keyed
hash that nobody can compute without $s$:

$$
A = \mathrm{HMAC}_s(\texttt{"author"})_{[0..7]}, \qquad
F = \mathrm{HMAC}_s(\texttt{"customer:"}\,\|\,\text{name})_{[0..3]}
$$

(the subscripts mean "the first 8 bytes" and "the first 4 bytes").

The 96 bits are cut into 32 chunks of 3 bits, most significant first:

$$
c_j = \left\lfloor \frac{S}{2^{\,93 - 3j}} \right\rfloor \bmod 8, \qquad j = 0, 1, \dots, 31 .
$$

Dividing by $2^{93-3j}$ shifts the wanted chunk down to the bottom, and $\bmod 8$ keeps its three
bits. Chunk $j$ owns a **window** of eight consecutive words and marks the word at position $c_j$
inside it:

$$
a_j = \texttt{0x400} + 4\,(8j + c_j) .
$$

The marked word gets a value that also depends on the secret:

$$
w_j = \mathrm{HMAC}_s(\texttt{"word}j\texttt{:}c_j\texttt{"})_{[0..3]} \;\lor\; 1 ,
$$

where $\lor\,1$ sets bit 0 so the word can never be zero. The other seven words of the window
read 0, as do all addresses outside the region. So 32 of the 256 words in `0x400`–`0x7FC` are
non-zero: the 3 signature bits of each window are encoded by **where** the word is, and the
secret is confirmed again by **what** it holds.

**Worked example (demo secret).** The first entry of the generated file is
`12'h410: wm_word = 32'hC8EB6C43;`. Address `0x410` is in window 0 (`0x400`–`0x41C`), at
position $(\texttt{0x410} - \texttt{0x400}) / 4 = 4$, so the first three bits of the demo author
mark are $c_0 = 4 = 100_2$.

### Proving authorship

Verification reads the region from a running board and checks the 21 windows that carry only
author bits (windows 0 to 20 hold bits 95 to 33; window 21 mixes one author bit with two
fingerprint bits). For a design that was not made with $s$ to pass, each of those 21 words
would have to match a value with 31 unpredictable bits:

$$
P_{\text{coincidence}} \;\le\; \left(2^{-31}\right)^{21} = 2^{-651} .
$$

This is the lecture's credibility argument: the smaller the probability that the signature
appears by accident, the stronger the proof. Here it is far beyond any doubt, and it is backed
by a secret, so a pirate cannot claim the design by producing his own "signature" either.

### Identifying the licensee

The designer keeps the list of customer names. `verify` recomputes the full 32-window pattern
for each name and reports the one that matches. Two different customers get the same 32-bit
fingerprint only by chance; among $n$ customers the probability of any such clash is about

$$
P_{\text{clash}} \approx \frac{n^2}{2 \cdot 2^{32}},
$$

for example about $1.2 \cdot 10^{-6}$ for $n = 100$.

**Collusion.** Two customers who compare their dumps find the windows where they differ and can
conclude that those carry the fingerprint. They can blank them, and `verify` then reports
"no customer in the list matches". The author mark, which is identical in both copies, survives,
so authorship can still be proven; only the tracing is lost. The lecture's answer is to make
copies differ structurally in many places; a 32-bit field in one region is the simple version.

### The lecture's requirements, applied

| Requirement | This watermark |
|---|---|
| Functionality | unchanged: no specified register or behaviour is touched; test T1–T25 still pass |
| Low overhead | a 32-entry constant table in the read multiplexer; no flip-flops, no effect on AES timing |
| Credibility | coincidence below $2^{-651}$ (above) |
| Detectability | one command on the board (`hsm_test -w`) and one on the PC (`ip_protect.py verify`) |
| Resilience | weak: someone who can edit the netlist or RTL can remove the table (see 9.8) |
| Transparency | invisible to software that follows the register map; only reading unused addresses reveals it |
| Partial protection | the 21 author windows are independent: damaging a few leaves the others as evidence, though `verify` currently demands all 21 |
| Fairness | the author mark cannot be forged without $s$; a licensee cannot be framed without $s$ either |

**Why synthesis keeps it.** A watermark built on observability don't cares can be removed by a
synthesis tool, because by definition nobody can see it. This one sits directly on the read
data output, so it is observable and no optimizer may remove it; no `DONT_TOUCH` attribute is
needed.

---

## 9.7 The designer tool: `ip_protect.py`

```bash
python3 tools/ip_protect.py gen --customer acme
#   gen             : write hw/rtl/hsm_ip.vh (metering key + watermark for this customer)
#   --customer acme : the licensee name that goes into the fingerprint (default "demo")

python3 tools/ip_protect.py unlock 0123456789ABCDEF13579BDF
#   unlock : print the 32-hex-digit unlock code for the 96-bit chip ID given

python3 tools/ip_protect.py verify wm.txt --customers customers.txt
#   verify           : check a dump made with "hsm_test -w" for the author mark
#   --customers FILE : names to try for the fingerprint, one per line

python3 tools/ip_protect.py --secret keys/designer.secret gen --customer acme
#   --secret FILE : use your own secret instead of the demo one; must come before the subcommand
```

A secret file can be created with
`mkdir -p keys && head -c 32 /dev/urandom | base64 > keys/designer.secret`
(`head -c 32` takes 32 random bytes from the kernel's random generator; `base64` turns them into
printable text so the file has no line-ending surprises). The same secret must be used for
`gen`, `unlock` and `verify`.

### Walkthrough

```python
try:
    from Crypto.Cipher import AES
except ImportError:
    from Cryptodome.Cipher import AES
```

The same pycryptodome import as `check_vectors.py`; Ubuntu's package installs it under the second
name.

```python
DEMO_SECRET = b"kv260-mini-hsm demo secret - NOT FOR REAL USE"
WM_BASE     = 0x400        # first byte address of the watermark region
WIN_WORDS   = 8            # one 3-bit chunk selects 1 of 8 unused words
AUTHOR_BITS = 64
FP_BITS     = 32
N_WIN       = (AUTHOR_BITS + FP_BITS) // 3          # 32 windows -> 0x400..0x7FC
```

The parameters of 9.6. $96 / 3 = 32$ windows of $8 \times 4 = 32$ bytes cover
$32 \times 32 = 1024$ bytes, from `0x400` up to `0x7FC`.

```python
def mac(secret, label, nbytes):
    return hmac.new(secret, label.encode(), hashlib.sha256).digest()[:nbytes]


def meter_key(secret):
    return mac(secret, "meter-key", 16)
```

`mac` computes HMAC-SHA256 of a text label under the secret and keeps the first `nbytes`. Every
value the tool needs (the metering key, the author mark, each fingerprint, each marked word) is
`mac` of a different label, so one secret yields many independent values. Learning one of them
reveals nothing about the others or about the secret.

```python
def signature(secret, customer):
    author = int.from_bytes(mac(secret, "author", AUTHOR_BITS // 8), "big")
    fp     = int.from_bytes(mac(secret, "customer:" + customer, FP_BITS // 8), "big")
    return (author << FP_BITS) | fp
```

$S = A \| F$ as one 96-bit integer: the author mark shifted up by 32 bits, the fingerprint in the
low 32 bits. `"big"` reads the bytes most significant first.

```python
def chunks(sig):
    """96-bit signature -> 32 values in 0..7, most significant chunk first."""
    total = AUTHOR_BITS + FP_BITS
    return [(sig >> (total - 3 * (j + 1))) & 7 for j in range(N_WIN)]
```

The formula for $c_j$: `>> (96 - 3(j+1))` is the division by $2^{93-3j}$, and `& 7` is $\bmod 8$.

```python
def marks(secret, customer):
    """{byte address: 32-bit word} for the words that must read non-zero."""
    out = {}
    for j, c in enumerate(chunks(signature(secret, customer))):
        addr = WM_BASE + 4 * (WIN_WORDS * j + c)
        word = int.from_bytes(mac(secret, f"word{j}:{c}", 4), "big") | 1   # never 0
        out[addr] = word
    return out
```

The heart of the watermark: $a_j$ and $w_j$ for all 32 windows, as a dictionary from address to
word. `gen` writes it into Verilog; `verify` compares a dump against it.

```python
def cmd_gen(a):
    s = load_secret(a.secret)
    lines = [
        "// Generated by tools/ip_protect.py gen -- do not edit.",
```

`gen` writes the header shown in 9.5: the key in hexadecimal and one `case` line per marked
word, sorted by address, with `default` returning 0.

```python
def unlock_code(secret, dna_hex):
    dna = int(dna_hex, 16)
    if dna >> 96:
        sys.exit("DNA must fit in 96 bits")
    block = (4 * b"\x00") + dna.to_bytes(12, "big")       # {32'h0, dna}
    return AES.new(meter_key(secret), AES.MODE_ECB).encrypt(block)
```

$c(D)$ from 9.3. Four zero bytes followed by the 12 ID bytes form the same 128-bit block as
`{32'h0, dna}` in Verilog, because both put the most significant byte first. ECB mode with a
single block is just one AES encryption. The Makefile runs this for the simulated chip and hands
the result to the testbench, so `make sim` proves that the Python and Verilog sides agree.

```python
def cmd_verify(a):
    s, dump = load_secret(a.secret), read_dump(a.dump)
    # Windows 0..20 carry only author bits (window 21 mixes author and customer bits)
    author_win = AUTHOR_BITS // 3
    ref = sorted(marks(s, "").items())[:author_win]   # one entry per window, in address order
    author_hits = sum(1 for addr, w in ref if dump.get(addr) == w)
```

The author windows do not depend on the customer, so `marks(s, "")` gives them for any name.
Sorting by address puts the 32 entries in window order, and the first 21 are the author windows.
`dump.get(addr)` returns `None` for an address missing from the dump, which never equals a word.
Exit status: 0 = author and customer found, 1 = author mark not found, 2 = author found but no
listed customer matches.

---

## 9.8 Limits and open items

The honest summary: the lock and the watermark are correct as designed and tested, but each
rests on something week 2 cannot provide yet.

- **The secrets are in an unencrypted bitstream.** `METER_KEY` and the watermark table are
  constants in `hsm.bit.bin`, which lies readable on the SD card. Anyone with the file and the
  skill to analyse it can, in principle, extract the key and make codes for every chip, or patch
  the lock out. On an FPGA, the "foundry" receives the full design, which is exactly the
  lecture's starting point. The answer is **bitstream encryption** with a key held in the
  device's battery-backed RAM (BBRAM), which belongs to week 6. (eFUSE keys are permanent and
  are never used in this project.) An RSA-signed code (week 3) would at least keep the
  code-making secret off the board.
- **The device DNA is an identifier, not a PUF.** It is fixed at the factory and cannot be
  changed, but it is readable by anyone, and a modified bitstream can report any value it likes.
  In the lecture's terms it is closer to a serial number than to an unclonable tag. A PUF-based
  ID (week 6) comes from physical variation that even the manufacturer cannot reproduce.
- **A legal-value fault can skip the lock.** Test T11 shows that every *unused* state value
  zeroizes the device. But `LOCKED` (1) and `READY` (2) are both legal, so a fault that turns one
  directly into the other is not detected. Two bits differ between them ($01_2 \to 10_2$), so it is
  not a single bit flip, but a clock glitch can do it. Detecting legal-looking jumps needs
  redundancy, which is week 3's subject, together with the round-counter jump already listed in
  [8.4](08-week1-security-review.md#84-open-items).
- **The failure counter forgets on reset.** It lives in flip-flops. As shown in 9.3 this does not
  weaken the lock against guessing; a counter that survives reloads would need non-volatile
  storage.
- **The watermark can be removed by a capable attacker.** It sits in one recognizable table. It
  is a deterrent, as the lecture says of all watermarks: it proves authorship of copies that
  were not modified, and modifying a bitstream is far from trivial.
- **Cost.** The additions are one 96-bit register and a 7-bit counter for the ID, a 2-bit
  failure counter, a 128-bit comparator, a 128-bit multiplexer at the AES input, and the
  32-entry table. As in [8.5](08-week1-security-review.md#85-cost-of-the-fixes), the number to
  record is the LUT and flip-flop difference in Vivado's utilization report against the week 1
  baseline, not a Yosys estimate.
