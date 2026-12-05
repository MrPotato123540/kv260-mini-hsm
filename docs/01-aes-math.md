# 1. The mathematics of AES-128

This document builds, from the ground up, every piece of mathematics that the code in
this repository uses. Nothing is assumed beyond binary numbers. Each idea is defined
when it first appears, then used in a worked example with real numbers, and finally
connected to the exact line of code that implements it.

If you only want to know *what* AES does, read sections 1.1 and 1.2. If you want to know
*why* the code looks the way it does, read everything.

**Contents**

- [1.1 What AES is](#11-what-aes-is)
- [1.2 The state and the byte order](#12-the-state-and-the-byte-order)
- [1.3 XOR: the only kind of addition AES uses](#13-xor-the-only-kind-of-addition-aes-uses)
- [1.4 Finite fields and GF(2^8)](#14-finite-fields-and-gf28)
- [1.5 Bytes as polynomials](#15-bytes-as-polynomials)
- [1.6 Multiplication and the irreducible polynomial](#16-multiplication-and-the-irreducible-polynomial)
- [1.7 xtime: multiplying by 2](#17-xtime-multiplying-by-2)
- [1.8 Multiplying by any constant](#18-multiplying-by-any-constant)
- [1.9 The multiplicative inverse](#19-the-multiplicative-inverse)
- [1.10 The S-box: inverse plus affine transformation](#110-the-s-box-inverse-plus-affine-transformation)
- [1.11 ShiftRows as a permutation](#111-shiftrows-as-a-permutation)
- [1.12 MixColumns as a matrix product](#112-mixcolumns-as-a-matrix-product)
- [1.13 AddRoundKey](#113-addroundkey)
- [1.14 The key schedule](#114-the-key-schedule)
- [1.15 Running the key schedule backwards](#115-running-the-key-schedule-backwards)
- [1.16 Putting it together: encryption and decryption](#116-putting-it-together-encryption-and-decryption)

---

## 1.1 What AES is

AES (Advanced Encryption Standard) is a **symmetric block cipher** standardized by NIST
as FIPS-197.

- *Block cipher* means it encrypts data in fixed-size pieces, called blocks. For AES a
  block is always 128 bits, or 16 bytes.
- *Symmetric* means the same secret key is used to encrypt and to decrypt.

AES comes in three key sizes: 128, 192 and 256 bits. The only difference between them is
the number of rounds (10, 12 or 14) and the details of the key schedule. This project
uses **AES-128**: a 128-bit key and 10 rounds.

Encryption is a function $E_k$ that takes a 128-bit plaintext $P$ and produces a 128-bit
ciphertext $C$:

$$
C = E_k(P), \qquad P = D_k(C)
$$

where $D_k$ is decryption with the same key $k$. The official test vector from FIPS-197
Appendix C.1, which our testbench and board test both check, is:

$$
\begin{aligned}
k &= \texttt{000102030405060708090a0b0c0d0e0f} \\
P &= \texttt{00112233445566778899aabbccddeeff} \\
C &= \texttt{69c4e0d86a7b0430d8cdb78070b4c55a}
\end{aligned}
$$

## 1.2 The state and the byte order

AES does not treat the block as one long number. It arranges the 16 bytes in a
$4 \times 4$ grid of bytes called the **state**. The grid is filled **column by column**
(column-major order). If $\text{in}_0, \text{in}_1, \dots, \text{in}_{15}$ are the input
bytes, the byte in row $r$ and column $c$ is

$$
s_{r,c} = \text{in}_{r + 4c}, \qquad r, c \in \{0, 1, 2, 3\}
$$

which gives this layout:

$$
S =
\begin{bmatrix}
\text{in}_0 & \text{in}_4 & \text{in}_8  & \text{in}_{12} \\
\text{in}_1 & \text{in}_5 & \text{in}_9  & \text{in}_{13} \\
\text{in}_2 & \text{in}_6 & \text{in}_{10} & \text{in}_{14} \\
\text{in}_3 & \text{in}_7 & \text{in}_{11} & \text{in}_{15}
\end{bmatrix}
$$

**How this maps to the 128-bit Verilog vector.** In `aes_core.v` the state is a single
128-bit register `state[127:0]`. Following FIPS-197, byte 0 is the *most significant*
byte, `state[127:120]`, and byte 15 is the least significant byte, `state[7:0]`. In
general, byte $i$ occupies

$$
\texttt{state}[127 - 8i \;:\; 120 - 8i]
$$

which is exactly what the helper function `getb` selects:

```verilog
getb = s[127 - 8*i -: 8];
```

Because the grid is filled column by column, four consecutive bytes form one column. So
each consecutive 32-bit piece of the vector is one column of the state:

| Column | Bytes | Bits of `state` |
|---|---|---|
| 0 | 0, 1, 2, 3 | `[127:96]` |
| 1 | 4, 5, 6, 7 | `[95:64]` |
| 2 | 8, 9, 10, 11 | `[63:32]` |
| 3 | 12, 13, 14, 15 | `[31:0]` |

This is why `mix_columns` writes each result column to `[127 - 32*c -: 32]`, and why the
key schedule splits a key into four 32-bit "words".

## 1.3 XOR: the only kind of addition AES uses

**XOR** (exclusive OR, written $\oplus$) compares two bits and outputs 1 if they are
different, 0 if they are the same:

| $a$ | $b$ | $a \oplus b$ |
|---|---|---|
| 0 | 0 | 0 |
| 0 | 1 | 1 |
| 1 | 0 | 1 |
| 1 | 1 | 0 |

For bytes, XOR is applied to each bit position independently:

$$
\begin{array}{r}
1100\,1010 \quad (\texttt{0xCA}) \\
\oplus\; 0101\,0011 \quad (\texttt{0x53}) \\
\hline
1001\,1001 \quad (\texttt{0x99})
\end{array}
$$

Three properties of XOR are used constantly:

1. **Zero is neutral:** $a \oplus 0 = a$.
2. **Every value is its own inverse:** $a \oplus a = 0$.
3. **Order does not matter:** $a \oplus b = b \oplus a$ and
   $(a \oplus b) \oplus c = a \oplus (b \oplus c)$.

Together they mean that XOR-ing the same value twice undoes it:

$$
(p \oplus k) \oplus k = p \oplus (k \oplus k) = p \oplus 0 = p
$$

This single fact is why AES can be decrypted at all, and why the key schedule can be run
backwards (section 1.15).

## 1.4 Finite fields and GF(2^8)

A **field** is a set of values together with an addition and a multiplication that
behave the way we expect from ordinary arithmetic: addition and multiplication are
associative and commutative, multiplication distributes over addition, there is a zero
and a one, every value has a negative, and every value except zero has a reciprocal.
The real numbers form a field. The integers do not, because $2$ has no integer
reciprocal.

A **finite field** is a field with a finite number of elements. Finite fields are also
called **Galois fields**, after Évariste Galois, and written $\mathrm{GF}(q)$ where $q$
is the number of elements.

The simplest example is $\mathrm{GF}(2) = \{0, 1\}$. Addition is XOR and multiplication
is AND:

| $+$ | 0 | 1 | | $\cdot$ | 0 | 1 |
|---|---|---|---|---|---|---|
| **0** | 0 | 1 | | **0** | 0 | 0 |
| **1** | 1 | 0 | | **1** | 0 | 1 |

Notice $1 + 1 = 0$. In $\mathrm{GF}(2)$ there is no carry, and subtraction is the same as
addition, because $-1 = 1$.

AES works in $\mathrm{GF}(2^8)$, a field with exactly $2^8 = 256$ elements. That is
precisely the number of values a byte can take, so **every byte is an element of the
field, and every result of adding or multiplying two bytes is again a byte**. Nothing
ever overflows. The next two sections show how this field is built.

## 1.5 Bytes as polynomials

The trick is to read the eight bits of a byte as the coefficients of a polynomial of
degree at most 7. A byte with bits $b_7 b_6 b_5 b_4 b_3 b_2 b_1 b_0$ represents

$$
b(x) = b_7 x^7 + b_6 x^6 + b_5 x^5 + b_4 x^4 + b_3 x^3 + b_2 x^2 + b_1 x + b_0
$$

where each coefficient $b_i$ is 0 or 1, an element of $\mathrm{GF}(2)$. The variable
$x$ is never given a value; it is only a placeholder that keeps track of bit positions.

**Example.** $\texttt{0x53} = 0101\,0011_2$, so

$$
\texttt{0x53} \;\longleftrightarrow\; x^6 + x^4 + x + 1
$$

and $\texttt{0xCA} = 1100\,1010_2$, so

$$
\texttt{0xCA} \;\longleftrightarrow\; x^7 + x^6 + x^3 + x
$$

**Addition.** To add two polynomials we add matching coefficients. Since the
coefficients live in $\mathrm{GF}(2)$, adding them is XOR, and no carry ever moves into
the next position. So adding two bytes in $\mathrm{GF}(2^8)$ is simply their XOR:

$$
(x^6 + x^4 + x + 1) + (x^7 + x^6 + x^3 + x) = x^7 + x^4 + x^3 + 1
\quad\Longleftrightarrow\quad
\texttt{0x53} \oplus \texttt{0xCA} = \texttt{0x99}
$$

The $x^6$ terms cancel because $1 + 1 = 0$, and so do the $x$ terms.

## 1.6 Multiplication and the irreducible polynomial

Multiplying two polynomials of degree 7 can produce a polynomial of degree up to 14,
which needs 15 bits and no longer fits in a byte. To bring the result back, we divide it
by a fixed polynomial of degree 8 and keep only the **remainder**, exactly like the
modulo operation on integers keeps the remainder of a division.

The fixed polynomial must be **irreducible**: it cannot be written as the product of two
smaller polynomials with coefficients in $\mathrm{GF}(2)$. Irreducible polynomials play
the same role among polynomials that prime numbers play among integers, and this is what
guarantees that every non-zero byte has a multiplicative inverse. FIPS-197 fixes the
polynomial as

$$
m(x) = x^8 + x^4 + x^3 + x + 1
$$

In binary this is $1\,0001\,1011_2 = \texttt{0x11B}$. Multiplication in
$\mathrm{GF}(2^8)$ is therefore

$$
a \bullet b = \big(a(x) \cdot b(x)\big) \bmod m(x)
$$

**Worked example: $\texttt{0x53} \bullet \texttt{0xCA}$.** First multiply the
polynomials, remembering that coefficients add with XOR:

$$
(x^6 + x^4 + x + 1)(x^7 + x^6 + x^3 + x)
$$

Expanding term by term:

$$
\begin{aligned}
x^6 \cdot (\ldots) &= x^{13} + x^{12} + x^{9} + x^{7} \\
x^4 \cdot (\ldots) &= x^{11} + x^{10} + x^{7} + x^{5} \\
x \cdot (\ldots)   &= x^{8} + x^{7} + x^{4} + x^{2} \\
1 \cdot (\ldots)   &= x^{7} + x^{6} + x^{3} + x
\end{aligned}
$$

Adding (XOR-ing) all sixteen terms: $x^7$ appears four times and cancels completely;
every other power appears once. The product is

$$
x^{13} + x^{12} + x^{11} + x^{10} + x^{9} + x^{8} + x^{6} + x^{5} + x^{4} + x^{3} + x^{2} + x
$$

which in binary is $11\,1111\,0111\,1110_2 = \texttt{0x3F7E}$.

Now reduce modulo $m(x)$. Long division of polynomials works like long division of
numbers: repeatedly take the highest remaining power, line $m(x)$ up underneath it, and
XOR it away.

| Step | Highest power | Subtract (XOR) | Remainder |
|---|---|---|---|
| start | | | `0x3F7E` |
| 1 | $x^{13}$ | $x^5 \cdot m(x) = $ `0x2360` | `0x1C1E` |
| 2 | $x^{12}$ | $x^4 \cdot m(x) = $ `0x11B0` | `0x0DAE` |
| 3 | $x^{11}$ | $x^3 \cdot m(x) = $ `0x08D8` | `0x0576` |
| 4 | $x^{10}$ | $x^2 \cdot m(x) = $ `0x046C` | `0x011A` |
| 5 | $x^{8}$  | $x^0 \cdot m(x) = $ `0x011B` | `0x0001` |

The remainder is $1$. So

$$
\texttt{0x53} \bullet \texttt{0xCA} = \texttt{0x01}
$$

which means $\texttt{0xCA}$ is the multiplicative inverse of $\texttt{0x53}$. We will
use this result again in section 1.10.

## 1.7 xtime: multiplying by 2

Doing full polynomial division in hardware would be expensive. Fortunately, almost
everything AES needs can be built from one cheap operation: multiplying by
$\texttt{0x02}$, which is the polynomial $x$.

Multiplying $b(x)$ by $x$ raises every power by one:

$$
x \cdot b(x) = b_7 x^8 + b_6 x^7 + b_5 x^6 + \cdots + b_0 x
$$

In binary this is a **left shift by one bit**. There are two cases:

- If $b_7 = 0$, there is no $x^8$ term, the result still fits in 8 bits, and we are done.
- If $b_7 = 1$, an $x^8$ term appears and must be reduced. From $m(x)$ we know
  $x^8 \equiv x^4 + x^3 + x + 1 \pmod{m(x)}$, because subtracting $m(x)$ from $x^8$
  leaves exactly those terms. So we drop the overflowing bit and XOR in
  $x^4 + x^3 + x + 1 = 0001\,1011_2 = \texttt{0x1B}$.

This operation is called **xtime**:

$$
\mathrm{xtime}(b) =
\begin{cases}
(b \ll 1) & \text{if } b_7 = 0 \\
(b \ll 1) \oplus \texttt{0x1B} & \text{if } b_7 = 1
\end{cases}
\qquad \text{(keeping only 8 bits)}
$$

In Verilog it is a single line in `aes_core.v`:

```verilog
xt = {a[6:0], 1'b0} ^ (a[7] ? 8'h1B : 8'h00);
```

`{a[6:0], 1'b0}` is the left shift (the low seven bits followed by a zero), and the
`?:` adds `0x1B` only when the top bit was 1.

**Worked example from FIPS-197.**

| Step | Binary before | Top bit | Shifted | XOR 0x1B? | Result |
|---|---|---|---|---|---|
| $\texttt{0x57} \bullet 2$ | `0101 0111` | 0 | `1010 1110` | no | `0xAE` |
| $\texttt{0xAE} \bullet 2$ | `1010 1110` | 1 | `0101 1100` | yes | `0x47` |
| $\texttt{0x47} \bullet 2$ | `0100 0111` | 0 | `1000 1110` | no | `0x8E` |
| $\texttt{0x8E} \bullet 2$ | `1000 1110` | 1 | `0001 1100` | yes | `0x07` |

So $\texttt{0x57} \bullet 2 = \texttt{0xAE}$, $\bullet 4 = \texttt{0x47}$,
$\bullet 8 = \texttt{0x8E}$ and $\bullet 16 = \texttt{0x07}$.

## 1.8 Multiplying by any constant

Because multiplication distributes over addition, multiplying by any constant can be
split into powers of two, and powers of two are repeated xtime:

$$
a \bullet (c_1 \oplus c_2) = (a \bullet c_1) \oplus (a \bullet c_2)
$$

For example $\texttt{0x13} = 16 + 2 + 1$, so

$$
\texttt{0x57} \bullet \texttt{0x13}
= (\texttt{0x57} \bullet 16) \oplus (\texttt{0x57} \bullet 2) \oplus \texttt{0x57}
= \texttt{0x07} \oplus \texttt{0xAE} \oplus \texttt{0x57}
= \texttt{0xFE}
$$

which matches the FIPS-197 example.

AES needs the constants 2 and 3 for MixColumns and 9, 11, 13 and 14 for its inverse:

$$
\begin{aligned}
3a  &= 2a \oplus a \\
9a  &= 8a \oplus a \\
11a &= 8a \oplus 2a \oplus a \\
13a &= 8a \oplus 4a \oplus a \\
14a &= 8a \oplus 4a \oplus 2a
\end{aligned}
$$

with $2a = \mathrm{xtime}(a)$, $4a = \mathrm{xtime}(\mathrm{xtime}(a))$ and
$8a = \mathrm{xtime}(\mathrm{xtime}(\mathrm{xtime}(a)))$. These five lines are, almost
symbol for symbol, the functions in `aes_core.v`:

```verilog
function automatic [7:0] m9;  input [7:0] a; m9  = xt(xt(xt(a))) ^ a;                 endfunction
function automatic [7:0] m11; input [7:0] a; m11 = xt(xt(xt(a))) ^ xt(a) ^ a;         endfunction
function automatic [7:0] m13; input [7:0] a; m13 = xt(xt(xt(a))) ^ xt(xt(a)) ^ a;     endfunction
function automatic [7:0] m14; input [7:0] a; m14 = xt(xt(xt(a))) ^ xt(xt(a)) ^ xt(a); endfunction
```

The general-purpose multiplier `gmul(a, b)` in `tools/gen_sbox.py` uses the same idea in
a loop: for each bit of $b$ from the lowest upwards, if the bit is 1 it XORs the current
$a$ into the result, and then it replaces $a$ by $\mathrm{xtime}(a)$. Here is that loop
traced for $\texttt{0x53} \bullet \texttt{0xCA}$ ($\texttt{0xCA} = 1100\,1010_2$, read
from the right):

| Step | Bit of b | Result p | a before | Top bit | a after xtime |
|---|---|---|---|---|---|
| 0 | 0 | `00` | `53` | 0 | `A6` |
| 1 | 1 | `A6` | `A6` | 1 | `57` |
| 2 | 0 | `A6` | `57` | 0 | `AE` |
| 3 | 1 | `08` | `AE` | 1 | `47` |
| 4 | 0 | `08` | `47` | 0 | `8E` |
| 5 | 0 | `08` | `8E` | 1 | `07` |
| 6 | 1 | `0F` | `07` | 0 | `0E` |
| 7 | 1 | `01` | `0E` | 0 | `1C` |

The final result is `01`, the same answer the long division in section 1.6 gave.

## 1.9 The multiplicative inverse

The **multiplicative inverse** of a non-zero byte $a$ is the unique byte $a^{-1}$ with

$$
a \bullet a^{-1} = \texttt{0x01}
$$

It always exists because $m(x)$ is irreducible. Zero has no inverse (nothing multiplied
by zero gives one), so AES simply defines the inverse of zero to be zero.

There are clever ways to compute inverses, but there are only 255 candidates, so
`tools/gen_sbox.py` just tries them all:

```python
for b in range(1, 256):
    if gmul(a, b) == 1:
        return b
```

From section 1.6 we already know $\texttt{0x53}^{-1} = \texttt{0xCA}$.

The inverse is the step that makes AES **non-linear**. A function $f$ is linear if
$f(a \oplus b) = f(a) \oplus f(b)$. Every other step of AES (ShiftRows, MixColumns,
AddRoundKey) is linear in this sense, and a cipher made only of linear steps could be
broken by solving a system of linear equations. Inversion is not linear, and it is the
only step that prevents this.

## 1.10 The S-box: inverse plus affine transformation

The **S-box** (substitution box) is a table that maps each of the 256 byte values to
another byte value. It is built in two steps.

**Step 1:** take the inverse, $b = a^{-1}$ (with $0 \mapsto 0$).

**Step 2:** apply an **affine transformation** over $\mathrm{GF}(2)$. "Affine" means a
linear transformation followed by adding a constant. With $c = \texttt{0x63} =
0110\,0011_2$ and bit indices taken modulo 8, each output bit is

$$
s_i = b_i \oplus b_{(i+4) \bmod 8} \oplus b_{(i+5) \bmod 8} \oplus b_{(i+6) \bmod 8} \oplus b_{(i+7) \bmod 8} \oplus c_i
$$

Taking bit $i + 4$ for every $i$ is the same as rotating the whole byte left by 4
positions (bits that fall off the left come back on the right), and so on. Writing
$\lll k$ for a left rotation of the byte by $k$ bits, the same formula becomes

$$
S(a) = b \oplus (b \lll 1) \oplus (b \lll 2) \oplus (b \lll 3) \oplus (b \lll 4) \oplus \texttt{0x63}
$$

which is the line in `tools/gen_sbox.py`:

```python
sbox.append(b ^ rotl8(b, 1) ^ rotl8(b, 2) ^ rotl8(b, 3) ^ rotl8(b, 4) ^ 0x63)
```

The affine step hides the simple algebraic structure of inversion, and the constant
`0x63` was chosen so that no byte maps to itself and no byte maps to its own bitwise
complement.

**Worked example: $S(\texttt{0x53})$.** Step 1 gives $b = \texttt{0xCA}$. Step 2:

| Term | Binary | Hex |
|---|---|---|
| $b$ | `1100 1010` | `CA` |
| $b \lll 1$ | `1001 0101` | `95` |
| $b \lll 2$ | `0010 1011` | `2B` |
| $b \lll 3$ | `0101 0110` | `56` |
| $b \lll 4$ | `1010 1100` | `AC` |
| XOR of the five rows | `1000 1110` | `8E` |
| $\oplus\ \texttt{0x63}$ | `1110 1101` | `ED` |

So $S(\texttt{0x53}) = \texttt{0xED}$, the example given in FIPS-197. The script asserts
exactly this value before writing any Verilog:

```python
assert sbox[0x00] == 0x63 and sbox[0x53] == 0xED
```

The first half of the assertion follows from the definition: the inverse of 0 is 0, all
rotations of 0 are 0, so $S(0) = \texttt{0x63}$.

**The inverse S-box.** The S-box is a **bijection**: every output value appears exactly
once, so it can be reversed. If $S(a) = v$ then $S^{-1}(v) = a$. The script builds the
inverse table by reading the forward table backwards:

```python
for i, v in enumerate(sbox):
    inv_sbox[v] = i
```

For example $S^{-1}(\texttt{0xED}) = \texttt{0x53}$ and $S^{-1}(\texttt{0x63}) = \texttt{0x00}$.

**SubBytes** applies the S-box to each of the 16 bytes of the state independently:

$$
s'_{r,c} = S(s_{r,c})
$$

and **InvSubBytes** applies $S^{-1}$.

## 1.11 ShiftRows as a permutation

**ShiftRows** rotates row $r$ of the state left by $r$ positions. Row 0 stays where it
is, row 1 moves one position, row 2 two, row 3 three:

$$
\begin{bmatrix}
s_{0,0} & s_{0,1} & s_{0,2} & s_{0,3} \\
s_{1,0} & s_{1,1} & s_{1,2} & s_{1,3} \\
s_{2,0} & s_{2,1} & s_{2,2} & s_{2,3} \\
s_{3,0} & s_{3,1} & s_{3,2} & s_{3,3}
\end{bmatrix}
\;\longrightarrow\;
\begin{bmatrix}
s_{0,0} & s_{0,1} & s_{0,2} & s_{0,3} \\
s_{1,1} & s_{1,2} & s_{1,3} & s_{1,0} \\
s_{2,2} & s_{2,3} & s_{2,0} & s_{2,1} \\
s_{3,3} & s_{3,0} & s_{3,1} & s_{3,2}
\end{bmatrix}
$$

As a formula, the new byte at row $r$, column $c$ is the old byte at row $r$, column
$(c + r) \bmod 4$:

$$
s'_{r,c} = s_{r,\,(c + r) \bmod 4}
$$

Using the linear index $i = r + 4c$ from section 1.2, the code writes the byte at
position $r + 4c$ from position $r + 4\big((c + r) \bmod 4\big)$:

```verilog
shift_rows[127 - 8*(r + 4*c) -: 8] = getb(s, r + 4*((c + r) % 4));
```

The resulting mapping, destination ← source, is:

| Dest | 0 | 1 | 2 | 3 | 4 | 5 | 6 | 7 | 8 | 9 | 10 | 11 | 12 | 13 | 14 | 15 |
|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|
| Source | 0 | 5 | 10 | 15 | 4 | 9 | 14 | 3 | 8 | 13 | 2 | 7 | 12 | 1 | 6 | 11 |

**InvShiftRows** rotates right instead:

$$
s'_{r,c} = s_{r,\,(c - r) \bmod 4}
$$

In Verilog the `%` operator can return a negative result when its left operand is
negative (for example, $-1 \,\%\, 4 = -1$). Adding 4 first keeps the operand between 1 and
7, so the result is always between 0 and 3 and means the same thing modulo 4:

```verilog
inv_shift_rows[127 - 8*(r + 4*c) -: 8] = getb(s, r + 4*((c + 4 - r) % 4));
```

A permutation only moves bytes around. In hardware it is implemented purely with wires
and costs no logic at all.

## 1.12 MixColumns as a matrix product

**MixColumns** treats each column of the state as a vector of four bytes and multiplies
it by a fixed $4 \times 4$ matrix, using $\mathrm{GF}(2^8)$ addition (XOR) and
multiplication ($\bullet$):

$$
\begin{bmatrix} a'_0 \\ a'_1 \\ a'_2 \\ a'_3 \end{bmatrix}
=
\begin{bmatrix}
02 & 03 & 01 & 01 \\
01 & 02 & 03 & 01 \\
01 & 01 & 02 & 03 \\
03 & 01 & 01 & 02
\end{bmatrix}
\begin{bmatrix} a_0 \\ a_1 \\ a_2 \\ a_3 \end{bmatrix}
$$

Each row of the matrix is the row above rotated one step to the right. Writing out the
first row:

$$
a'_0 = (02 \bullet a_0) \oplus (03 \bullet a_1) \oplus a_2 \oplus a_3
$$

With $02 \bullet a = \mathrm{xt}(a)$ and $03 \bullet a = \mathrm{xt}(a) \oplus a$ this is
exactly the first line of the Verilog concatenation:

```verilog
xt(a0) ^ (xt(a1) ^ a1) ^ a2 ^ a3,
a0 ^ xt(a1) ^ (xt(a2) ^ a2) ^ a3,
a0 ^ a1 ^ xt(a2) ^ (xt(a3) ^ a3),
(xt(a0) ^ a0) ^ a1 ^ a2 ^ xt(a3)
```

**Worked example.** A commonly used test column is $(\texttt{db}, \texttt{13},
\texttt{53}, \texttt{45})$. We need
$\mathrm{xt}(\texttt{db}) = \texttt{ad}$ and $\mathrm{xt}(\texttt{13}) = \texttt{26}$,
so $03 \bullet \texttt{13} = \texttt{26} \oplus \texttt{13} = \texttt{35}$. Then

$$
a'_0 = \texttt{ad} \oplus \texttt{35} \oplus \texttt{53} \oplus \texttt{45} = \texttt{8e}
$$

Doing the same for the other three rows gives

$$
(\texttt{db}, \texttt{13}, \texttt{53}, \texttt{45}) \;\xrightarrow{\text{MixColumns}}\; (\texttt{8e}, \texttt{4d}, \texttt{a1}, \texttt{bc})
$$

MixColumns provides **diffusion**: every output byte depends on all four input bytes of
its column. Combined with ShiftRows, which moves bytes between columns, a change in a
single input byte affects all 16 bytes of the state after only two rounds.

**InvMixColumns** multiplies by the inverse matrix:

$$
\begin{bmatrix}
0E & 0B & 0D & 09 \\
09 & 0E & 0B & 0D \\
0D & 09 & 0E & 0B \\
0B & 0D & 09 & 0E
\end{bmatrix}
$$

This is why the decryption path needs the constants $14 = \texttt{0E}$,
$11 = \texttt{0B}$, $13 = \texttt{0D}$ and $9 = \texttt{09}$ from section 1.8. Applied to
$(\texttt{8e}, \texttt{4d}, \texttt{a1}, \texttt{bc})$ it returns the original column
$(\texttt{db}, \texttt{13}, \texttt{53}, \texttt{45})$.

## 1.13 AddRoundKey

**AddRoundKey** XORs the whole 128-bit state with a 128-bit round key $k_i$:

$$
\text{state} \leftarrow \text{state} \oplus k_i
$$

Because XOR is its own inverse (section 1.3), AddRoundKey is also its own inverse:
applying it again with the same round key removes it. In the code it appears as a plain
`^` with `enc_nk`, `dec_pk` or `rk`.

## 1.14 The key schedule

AES-128 uses 11 round keys $k_0, k_1, \dots, k_{10}$, each 128 bits. The first is the
cipher key itself, $k_0 = k$. Each following key is derived from the one before it.

Split a round key into four 32-bit words, most significant first:
$k_{i-1} = (w_0, w_1, w_2, w_3)$. The next key $k_i = (n_0, n_1, n_2, n_3)$ is

$$
\begin{aligned}
n_0 &= w_0 \oplus \mathrm{SubWord}(\mathrm{RotWord}(w_3)) \oplus \mathrm{Rcon}_i \\
n_1 &= w_1 \oplus n_0 \\
n_2 &= w_2 \oplus n_1 \\
n_3 &= w_3 \oplus n_2
\end{aligned}
$$

The three helper operations are:

- **RotWord** rotates the four bytes of a word left by one byte:
  $(b_0, b_1, b_2, b_3) \mapsto (b_1, b_2, b_3, b_0)$.
- **SubWord** applies the S-box to each of the four bytes.
- **Rcon** ("round constant") is the word $(\mathrm{rc}_i, 0, 0, 0)$ where
  $\mathrm{rc}_1 = 1$ and $\mathrm{rc}_i = \mathrm{xtime}(\mathrm{rc}_{i-1})$. The ten
  values are `01 02 04 08 10 20 40 80 1B 36`; the last two show xtime's reduction
  ($\texttt{80} \bullet 2 = \texttt{1B}$, $\texttt{1B} \bullet 2 = \texttt{36}$). Rcon makes
  every round's key derivation different, so the round keys have no repeating pattern.

In Verilog, `sub_rot` combines RotWord and SubWord in one step by taking the bytes in
rotated order and passing each through the S-box:

```verilog
sub_rot = {aes_sbox(w[23:16]), aes_sbox(w[15:8]), aes_sbox(w[7:0]), aes_sbox(w[31:24])};
```

and `next_key` implements the four equations directly, with `{rcon(i), 24'h0}` building
the Rcon word:

```verilog
n0 = w0 ^ sub_rot(w3) ^ {rcon(i), 24'h0};
n1 = w1 ^ n0;
n2 = w2 ^ n1;
n3 = w3 ^ n2;
```

**Worked example: $k_1$ for the FIPS-197 key.**

$$
k_0 = (\texttt{00010203},\; \texttt{04050607},\; \texttt{08090a0b},\; \texttt{0c0d0e0f})
$$

| Step | Value |
|---|---|
| $w_3$ | `0c0d0e0f` |
| $\mathrm{RotWord}(w_3)$ | `0d0e0f0c` |
| $\mathrm{SubWord}(\ldots)$ | `d7ab76fe` |
| $\oplus\ \mathrm{Rcon}_1 = $ `01000000` | `d6ab76fe` |
| $n_0 = w_0 \oplus \ldots = $ `00010203` $\oplus$ `d6ab76fe` | `d6aa74fd` |
| $n_1 = w_1 \oplus n_0$ | `d2af72fa` |
| $n_2 = w_2 \oplus n_1$ | `daa678f1` |
| $n_3 = w_3 \oplus n_2$ | `d6ab76fe` |

So $k_1 = \texttt{d6aa74fdd2af72fadaa678f1d6ab76fe}$, matching the key expansion table in
FIPS-197.

## 1.15 Running the key schedule backwards

Decryption needs the round keys in reverse order: $k_{10}$ first, then $k_9$, down to
$k_0$. One option would be to compute all eleven keys and store them, which costs
$11 \times 128 = 1408$ flip-flops. Our core stores only the current round key and instead
computes the **previous** key from the current one. This is possible because every
equation in section 1.14 can be solved backwards using the XOR rules from section 1.3.

Let the current key be $k_i = (n_0, n_1, n_2, n_3)$ and the unknown previous key
$k_{i-1} = (v_0, v_1, v_2, v_3)$. Start from the last equation, $n_3 = v_3 \oplus n_2$,
and XOR both sides with $n_2$:

$$
n_3 \oplus n_2 = v_3 \oplus n_2 \oplus n_2 = v_3
$$

The same step works for the next two equations:

$$
v_3 = n_3 \oplus n_2, \qquad v_2 = n_2 \oplus n_1, \qquad v_1 = n_1 \oplus n_0
$$

Now $v_3$ is known, so the first equation,
$n_0 = v_0 \oplus \mathrm{SubWord}(\mathrm{RotWord}(v_3)) \oplus \mathrm{Rcon}_i$, can be
solved for $v_0$ by XOR-ing both sides with the last two terms:

$$
v_0 = n_0 \oplus \mathrm{SubWord}(\mathrm{RotWord}(v_3)) \oplus \mathrm{Rcon}_i
$$

These are exactly the lines of `prev_key`. Note that `v3` must be computed first because
`v0` uses it, and that only the forward S-box is needed:

```verilog
v3 = w3 ^ w2;
v2 = w2 ^ w1;
v1 = w1 ^ w0;
v0 = w0 ^ sub_rot(v3) ^ {rcon(i), 24'h0};
```

(In the code, `w0..w3` are the words of the *current* key, which this section calls
$n_0..n_3$.)

**Check with the example.** Starting from
$k_1 = (\texttt{d6aa74fd}, \texttt{d2af72fa}, \texttt{daa678f1}, \texttt{d6ab76fe})$:
$v_3 = \texttt{d6ab76fe} \oplus \texttt{daa678f1} = \texttt{0c0d0e0f}$, and following the
remaining steps returns
$k_0 = (\texttt{00010203}, \texttt{04050607}, \texttt{08090a0b}, \texttt{0c0d0e0f})$.

## 1.16 Putting it together: encryption and decryption

**Encryption** of a block $P$ with key $k$:

$$
\begin{aligned}
&\text{state} \leftarrow P \oplus k_0 \\
&\text{for } i = 1 \text{ to } 9: \quad
\text{state} \leftarrow \mathrm{MixColumns}(\mathrm{ShiftRows}(\mathrm{SubBytes}(\text{state}))) \oplus k_i \\
&\text{state} \leftarrow \mathrm{ShiftRows}(\mathrm{SubBytes}(\text{state})) \oplus k_{10} \\
&C \leftarrow \text{state}
\end{aligned}
$$

The last round omits MixColumns. This is part of the standard; it makes decryption have
the same structure as encryption and adds no security on its own.

**Decryption** applies the inverse steps in reverse order:

$$
\begin{aligned}
&\text{state} \leftarrow C \oplus k_{10} \\
&\text{for } i = 9 \text{ down to } 1: \quad
\text{state} \leftarrow \mathrm{InvMixColumns}(\mathrm{InvSubBytes}(\mathrm{InvShiftRows}(\text{state})) \oplus k_i) \\
&\text{state} \leftarrow \mathrm{InvSubBytes}(\mathrm{InvShiftRows}(\text{state})) \oplus k_0 \\
&P \leftarrow \text{state}
\end{aligned}
$$

Two details are worth noticing, because the hardware relies on them:

- InvShiftRows only moves bytes and InvSubBytes changes each byte independently, so the
  two can be applied in either order with the same result. The core computes
  `inv_sub_bytes(inv_shift_rows(state))`.
- In decryption the round key is XOR-ed *before* InvMixColumns. That is why the core
  first computes `dec_t = ... ^ dec_pk` and only then applies `inv_mix_columns(dec_t)`.

How these equations are turned into a circuit that performs one round per clock cycle is
the subject of [3. The AES core](03-aes-core.md).
