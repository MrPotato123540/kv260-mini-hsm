# 2. `tools/gen_sbox.py`: generating the S-box

**What it does:** computes the AES S-box and inverse S-box from their mathematical
definition and writes them into `hw/rtl/aes_sbox_funcs.vh` as two Verilog functions.

**Why it exists:** the S-box is a table of 256 bytes, and its inverse is another 256. Copying
512 numbers by hand from a PDF is an invitation for a typo that would be very hard to find,
because a single wrong entry only shows up for inputs that happen to hit that entry. Computing
the tables from their definition and checking them against known values removes that risk.

**How to run it** (from the repository root):

```bash
python3 tools/gen_sbox.py      # or: make sbox
```

The mathematics behind every function in this file is explained in
[1. The mathematics of AES-128](01-aes-math.md), sections 1.4 to 1.10.

---

## Algorithm overview

The script follows the definition of the S-box directly:

1. Implement multiplication in $\mathrm{GF}(2^8)$ (`gmul`).
2. For each byte $a$, find its multiplicative inverse $b = a^{-1}$ (`inv`), with $0 \mapsto 0$.
3. Scramble $b$ with the affine transformation
   $S(a) = b \oplus (b \lll 1) \oplus (b \lll 2) \oplus (b \lll 3) \oplus (b \lll 4) \oplus \texttt{0x63}$.
4. Build the inverse table by reversing the mapping.
5. Check two known values from FIPS-197.
6. Print both tables as Verilog `case` statements.

---

## Line-by-line walkthrough

### Header and output path

```python
#!/usr/bin/env python3
"""Generate the AES S-box and inverse S-box as Verilog functions.

The tables are computed from GF(2^8) arithmetic instead of being copied by hand.
Run from the repository root:  python3 tools/gen_sbox.py
"""

OUT_PATH = "hw/rtl/aes_sbox_funcs.vh"
```

- `#!/usr/bin/env python3` is a *shebang* line. On Linux it lets the file be run directly
  (`./tools/gen_sbox.py`) by telling the shell which interpreter to use. `env` looks up
  `python3` in the user's `PATH`, so the script works wherever Python is installed.
- The triple-quoted string is the module *docstring*: documentation that Python attaches to
  the module and that tools such as `help()` display.
- `OUT_PATH` is a relative path. It is relative to the directory the script is run *from*,
  which is why the script must be started from the repository root.

### `gmul`: multiplication in GF(2^8)

```python
def gmul(a, b):
    """Multiply two bytes in GF(2^8) with the AES polynomial x^8 + x^4 + x^3 + x + 1."""
    p = 0
    for _ in range(8):
        if b & 1:
            p ^= a
        carry = a & 0x80
        a = (a << 1) & 0xFF
        if carry:
            a ^= 0x1B
        b >>= 1
    return p
```

This is the "shift and add" method for multiplication, the same method used for multiplying
binary numbers by hand, adapted to $\mathrm{GF}(2^8)$. The idea: write $b$ as a sum of powers
of two, $b = \sum_i b_i 2^i$; then $a \bullet b = \bigoplus_i b_i (a \bullet 2^i)$. The loop
visits the bits of $b$ from the lowest upwards while keeping $a \bullet 2^i$ up to date.

- `p = 0`: `p` (for *product*) accumulates the result. Starting from zero is correct because
  zero is the neutral element of XOR.
- `for _ in range(8):`: a byte has eight bits, so eight steps. The loop variable is never
  used, and the Python convention for an unused variable is `_`.
- `if b & 1:` tests the lowest bit of `b`. `&` is bitwise AND; `b & 1` is 1 exactly when the
  lowest bit is set.
- `p ^= a`: if that bit is set, add the current multiple of $a$ to the product. In
  $\mathrm{GF}(2^8)$ addition is XOR, so `^=` rather than `+=`.
- `carry = a & 0x80`: before shifting, remember whether the top bit of `a` is set
  (`0x80` = `1000 0000`). If it is, the shift will create an $x^8$ term that must be reduced.
- `a = (a << 1) & 0xFF`: shift `a` left one bit, which multiplies it by $x$ (that is, by 2).
  Python integers have unlimited size, so the bit that moves past position 7 would not
  disappear by itself; `& 0xFF` keeps only the low eight bits.
- `if carry: a ^= 0x1B`: if a bit did overflow, reduce modulo $m(x)$ by XOR-ing with `0x1B`,
  because $x^8 \equiv x^4 + x^3 + x + 1$. Together, these three lines are `xtime`.
- `b >>= 1`: shift `b` right so that its next bit becomes the lowest bit for the next step.
- `return p`: after eight steps every bit of `b` has been processed.

A full trace of this loop for $\texttt{0x53} \bullet \texttt{0xCA}$ is in
[section 1.8](01-aes-math.md#18-multiplying-by-any-constant).

### `inv`: the multiplicative inverse

```python
def inv(a):
    """Multiplicative inverse in GF(2^8). AES defines inv(0) = 0."""
    if a == 0:
        return 0
    for b in range(1, 256):
        if gmul(a, b) == 1:
            return b
    raise ValueError("no inverse found")
```

- `if a == 0: return 0`: zero has no inverse, so AES defines the result as zero.
- `for b in range(1, 256)`: tries every non-zero byte as a candidate. `range(1, 256)`
  produces 1 to 255; the upper bound is not included.
- `if gmul(a, b) == 1: return b`: the inverse is the byte whose product with `a` is 1.
- `raise ValueError(...)`: can never happen, because $m(x)$ is irreducible and every non-zero
  element has an inverse. The line is there so that a bug in `gmul` would stop the script with
  a clear error instead of silently returning `None`.

Trying all candidates costs at most 255 multiplications per byte, about 65,000 in total.
This runs in a fraction of a second, so there is no reason to use a faster but more
complicated algorithm.

### `rotl8`: rotating a byte

```python
def rotl8(x, s):
    return ((x << s) | (x >> (8 - s))) & 0xFF
```

A *rotation* is a shift in which the bits that fall off one end come back in at the other.

- `x << s` moves all bits left by `s`; the top `s` bits end up above bit 7.
- `x >> (8 - s)` moves the original top `s` bits down to the bottom.
- `|` (bitwise OR) combines the two parts. They never overlap, so OR simply joins them.
- `& 0xFF` removes the bits that were pushed above bit 7.

Example: `rotl8(0xCA, 1)`. `0xCA` = `1100 1010`. Shifting left gives `1 1001 0100`; the
leading 1 is brought back to the bottom, giving `1001 0101` = `0x95`.

### `build_tables`: building both tables

```python
def build_tables():
    sbox = []
    for a in range(256):
        b = inv(a)
        sbox.append(b ^ rotl8(b, 1) ^ rotl8(b, 2) ^ rotl8(b, 3) ^ rotl8(b, 4) ^ 0x63)
    inv_sbox = [0] * 256
    for i, v in enumerate(sbox):
        inv_sbox[v] = i
    # Known values from FIPS-197
    assert sbox[0x00] == 0x63 and sbox[0x53] == 0xED
    return sbox, inv_sbox
```

- `sbox = []` starts an empty list; entry `a` of the list will be $S(a)$.
- `for a in range(256)` visits every byte value from `0x00` to `0xFF` in order, so the list is
  filled in index order.
- `b = inv(a)` is step 1 of the S-box definition.
- The `append` line is step 2, the affine transformation, written as five XOR-ed rotations
  plus the constant `0x63` ([section 1.10](01-aes-math.md#110-the-s-box-inverse-plus-affine-transformation)).
- `inv_sbox = [0] * 256` creates a list of 256 zeros. Unlike `sbox`, this list is filled out
  of order, so it must exist at full size before any assignment.
- `for i, v in enumerate(sbox)`: `enumerate` yields each index together with its value, so
  `i` is the input byte and `v` is $S(i)$. Writing `inv_sbox[v] = i` stores the reverse
  mapping, so that $S^{-1}(v) = i$. Because the S-box is a bijection, every position of
  `inv_sbox` is written exactly once.
- The `assert` checks two values given in FIPS-197: $S(\texttt{0x00}) = \texttt{0x63}$ and
  $S(\texttt{0x53}) = \texttt{0xED}$. If either is wrong, Python stops with an
  `AssertionError` *before* any file is written, so a broken table can never reach the
  hardware.
- `return sbox, inv_sbox` returns both lists as a tuple.

### `emit`: writing a Verilog function

```python
def emit(name, table):
    lines = [f"function automatic [7:0] {name};", "    input [7:0] x;", "    case (x)"]
    for i, v in enumerate(table):
        lines.append(f"        8'h{i:02x}: {name} = 8'h{v:02x};")
    lines += ["    endcase", "endfunction", ""]
    return "\n".join(lines)
```

This function turns a Python list into Verilog source text.

- The first list element opens a Verilog function that returns 8 bits (`[7:0]`). The keyword
  `automatic` gives every call its own private copy of the function's variables. In
  `aes_core.v` this function is called many times in the same expression (16 times for
  SubBytes alone), and without `automatic` the calls would share variables.
- `input [7:0] x;` declares the 8-bit input.
- `case (x)` starts a lookup: one branch per possible value of `x`.
- For each entry the f-string produces a line such as `8'h53: aes_sbox = 8'hed;`.
  - `8'h` is Verilog notation for "an 8-bit number written in hexadecimal".
  - `{i:02x}` is Python formatting: hexadecimal (`x`), at least two digits, padded with a
    leading zero (`02`). So 5 becomes `05`, not `5`.
  - Assigning to the function's own name (`aes_sbox = ...`) is how a Verilog function returns
    a value.
- `endcase` and `endfunction` close the two blocks; the trailing `""` adds an empty line
  between the two functions.
- `"\n".join(lines)` joins all lines with newline characters into one string.

Because the `case` covers all 256 possible inputs, the synthesis tool can implement it as a
pure lookup table. On an FPGA it maps directly onto LUTs (look-up tables), the basic logic
element of the chip.

### `main` and the entry point

```python
def main():
    sbox, inv_sbox = build_tables()
    with open(OUT_PATH, "w") as f:
        f.write("// Generated by tools/gen_sbox.py -- do not edit by hand.\n\n")
        f.write(emit("aes_sbox", sbox))
        f.write(emit("aes_inv_sbox", inv_sbox))
    print(f"wrote {OUT_PATH}")


if __name__ == "__main__":
    main()
```

- `with open(OUT_PATH, "w") as f:` opens the file for writing, creating it or overwriting it.
  The `with` block guarantees that the file is closed even if an error occurs while writing.
- The first `write` adds a warning comment at the top of the generated file. Anyone opening
  `aes_sbox_funcs.vh` sees immediately that changes must be made in the script.
- The two `emit` calls write the forward and inverse functions.
- `if __name__ == "__main__":` is the standard Python idiom for "run this only when the file
  is executed directly". When the file is *imported* by another script (for example, to reuse
  `gmul` for experiments), `main()` does not run and no file is overwritten.

---

## The output: `hw/rtl/aes_sbox_funcs.vh`

The generated file begins like this:

```verilog
// Generated by tools/gen_sbox.py -- do not edit by hand.

function automatic [7:0] aes_sbox;
    input [7:0] x;
    case (x)
        8'h00: aes_sbox = 8'h63;
        8'h01: aes_sbox = 8'h7c;
        8'h02: aes_sbox = 8'h77;
        8'h03: aes_sbox = 8'h7b;
```

The `.vh` extension marks a Verilog *header*: a file that is not a module of its own and is
pasted into another file with `` `include ``. `aes_core.v` includes it inside the module, which
is why the functions can be called from there. In Vivado, mark this file as *Verilog Header*
so that the tool does not try to compile it on its own.

To change the tables (for example, to experiment with a different S-box in a later week),
edit the script and run `make sbox`; never edit the generated file directly.
