# 6. Software: `sw/hsm.h`, `sw/hsm.c`, `sw/hsm_test.c`

**What they do:** let a program on Linux use the HSM. `hsm.h` and `hsm.c` form a small
library that hides the register details behind functions such as `hsm_encrypt()`.
`hsm_test.c` uses the library to run the on-board test.

**Where they run:** on the ARM Cortex-A53 processor of the KV260, under Linux, as an ordinary
user-space program (with root rights, because it touches hardware).

**How to build:**

```bash
make -C sw            # native build (on the board, or on a PC to check for compile errors)
make -C sw cross      # static ARM64 build on a PC, for copying to the board
```

**Contents**

- [6.1 How a Linux program reaches hardware registers](#61-how-a-linux-program-reaches-hardware-registers)
- [6.2 `hsm.h`: the hardware/software contract](#62-hsmh-the-hardwaresoftware-contract)
- [6.3 `hsm.c`: the library](#63-hsmc-the-library)
- [6.4 `hsm_test.c`: the on-board test](#64-hsm_testc-the-on-board-test)
- [6.5 `sw/Makefile`](#65-swmakefile)
- [6.6 Function reference](#66-function-reference)

---

## 6.1 How a Linux program reaches hardware registers

In Vivado the HSM's registers are given a **physical address**: `0xA0000000` to `0xA0000FFF`.
A read or write by the processor to an address in that range becomes an AXI4-Lite transaction
to the HSM.

A normal Linux program, however, never sees physical addresses. Every process works with
**virtual addresses**, and the kernel's memory management unit translates them. To touch the
HSM, the program must ask the kernel to make the physical register window appear somewhere in
its virtual address space. The system call that does this is **`mmap`** (memory map). After a
successful `mmap`, the program gets a pointer, and reading or writing through that pointer is
the same as reading or writing the hardware registers.

There are two ways to get a file that `mmap` can map:

- **UIO** (Userspace I/O) is a Linux subsystem for exactly this case. When the device tree
  describes a device as `compatible = "generic-uio"` and the UIO driver is configured to accept
  it, the kernel creates `/dev/uioN`. Mapping that file maps the device's registers, and only
  those. The kernel also publishes the size of the window in
  `/sys/class/uio/uioN/maps/map0/size`.
- **`/dev/mem`** is a file that represents all of physical memory. Mapping it at offset
  `0xA0000000` gives the same registers. It needs no driver configuration, which makes it
  convenient for lab work, but it requires root and gives access to far more than the HSM.

The library supports both: `hsm_open()` for UIO and `hsm_open_mem()` for `/dev/mem`.

In the threat model of this project, Linux is untrusted anyway. Even with full access to the
register window, software can only do what the registers allow, and no register returns the
key.

---

## 6.2 `hsm.h`: the hardware/software contract

```c
/* Mini HSM user-space library. Register map matches hw/rtl/hsm_top.v. */
#ifndef HSM_H
#define HSM_H

#include <stdint.h>
#include <stddef.h>
```

- `#ifndef HSM_H` / `#define HSM_H` / `#endif` (at the end) form an **include guard**. If the
  header is included twice in one compilation, the second copy is skipped, which prevents
  "redefinition" errors.
- `<stdint.h>` provides fixed-width integer types such as `uint8_t` and `uint32_t`. Hardware
  registers are exactly 32 bits, so a type whose size is guaranteed is essential; the size of
  plain `int` or `long` depends on the platform.
- `<stddef.h>` provides `size_t`, the standard type for sizes in bytes.

```c
#define HSM_REG_ID         0x00
#define HSM_REG_CMD        0x04
#define HSM_REG_STATUS     0x08
#define HSM_REG_ERRCODE    0x0C
#define HSM_REG_SLOT       0x10
#define HSM_REG_DIN0       0x20
#define HSM_REG_DOUT0      0x30
#define HSM_REG_CTRL       0x40
#define HSM_REG_LAB_CYCLES 0x80
```

The byte offset of each register, identical to `hsm_top.v`. Registers are 4 bytes wide, so
offsets are multiples of 4. Only the first word of `DIN` and `DOUT` is named; the other three
are at `+4`, `+8` and `+12`.

```c
#define HSM_ST_BUSY        (1u << 0)
#define HSM_ST_DONE        (1u << 1)
#define HSM_ST_ERR         (1u << 2)
#define HSM_ST_STATE(s)    (((s) >> 4) & 0xF)
```

- The three status bits as masks: `0x1`, `0x2` and `0x4`. The `u` suffix makes the constant
  unsigned; shifting signed values can produce undefined behaviour in C.
- `HSM_ST_STATE(s)` extracts bits 7 to 4 of a status value: shift right by 4, then keep the
  low four bits. The extra parentheses around `s` make the macro safe when called with an
  expression such as `HSM_ST_STATE(a | b)`.

```c
enum { HSM_S_RESET = 0, HSM_S_LOCKED = 1, HSM_S_READY = 2, HSM_S_BUSY = 3, HSM_S_ZEROIZED = 4 };

enum {
    HSM_CMD_GET_INFO = 0x01,
    HSM_CMD_ENCRYPT  = 0x02,
    HSM_CMD_DECRYPT  = 0x03,
    HSM_CMD_ZEROIZE  = 0xFF,
};

enum {
    HSM_ERR_NONE       = 0x00,
    HSM_ERR_UNKNOWN    = 0x01,
    HSM_ERR_BUSY       = 0x02,
    HSM_ERR_SLOT_EMPTY = 0x03,
    HSM_ERR_ZEROIZED   = 0x04,
    HSM_ERR_NOT_IMPL   = 0x05,
};
```

Device states, commands and error codes, mirroring the `localparam`s of `hsm_top.v`. An
anonymous `enum` is a common C way to define a group of named integer constants.

```c
/* Return codes: >= 0 hardware ERRCODE, < 0 library error */
#define HSM_E_IO       (-1)
#define HSM_E_TIMEOUT  (-2)
```

Library functions return one `int` that can mean two different things. Non-negative values are
hardware error codes (0 is success). Negative values are problems on the software side: the
device could not be opened, or the hardware never answered. Because hardware codes are never
negative, the two kinds can never be confused.

```c
typedef struct {
    int                fd;
    volatile uint32_t *regs;
    size_t             map_size;
} hsm_t;
```

A handle for one open connection:

- `fd` is the file descriptor of the opened `/dev/uioN` or `/dev/mem`.
- `regs` points to the mapped registers. `regs[0]` is the ID register, `regs[1]` is `CMD`, and
  so on: index = byte offset / 4.
- `map_size` remembers how much was mapped, so it can be unmapped later.

**`volatile`** is the most important word in this file. It tells the compiler that the memory
behind `regs` can change on its own and that every read and write has an effect, so none may
be removed, merged or reordered. Without it, an optimizing compiler could turn a polling loop
like

```c
while (!(regs[2] & HSM_ST_DONE)) { }
```

into "read `regs[2]` once, and if DONE is not set, loop forever", because from the compiler's
point of view nothing inside the loop changes that memory. With `volatile`, every iteration
really reads the register.

```c
typedef struct {
    uint32_t id;
    uint32_t features;    /* bit0 ENC, bit1 DEC, bit31 LAB_BUILD */
    uint32_t slot_mask;
} hsm_info_t;
```

The three values returned by `GET_INFO`.

```c
int  hsm_open(hsm_t *h, const char *uio_dev);        /* e.g. "/dev/uio0" */
int  hsm_open_mem(hsm_t *h, unsigned long phys);     /* via /dev/mem, e.g. 0xA0000000 */
void hsm_close(hsm_t *h);

int  hsm_get_info(hsm_t *h, hsm_info_t *info);
int  hsm_encrypt(hsm_t *h, unsigned slot, const uint8_t in[16], uint8_t out[16]);
int  hsm_decrypt(hsm_t *h, unsigned slot, const uint8_t in[16], uint8_t out[16]);
int  hsm_zeroize(hsm_t *h);
void hsm_soft_reset(hsm_t *h);

uint32_t    hsm_status(hsm_t *h);
uint32_t    hsm_lab_cycles(hsm_t *h);
const char *hsm_strerror(int code);

#endif
```

The public functions; each is described in section 6.3 and summarised in section 6.6. `const`
on `in[16]` promises that the input buffer is not modified.

---

## 6.3 `hsm.c`: the library

### Includes and register helpers

```c
#include "hsm.h"

#include <fcntl.h>
#include <stdio.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>

#define POLL_LIMIT 1000000

static inline void wr(hsm_t *h, uint32_t off, uint32_t v) { h->regs[off / 4] = v; }
static inline uint32_t rd(hsm_t *h, uint32_t off)         { return h->regs[off / 4]; }
```

- `<fcntl.h>`: `open` and its flags. `<sys/mman.h>`: `mmap`, `munmap` and their flags.
  `<unistd.h>`: `close`. `<stdio.h>`: file reading and `perror`. `<string.h>`: `memset` and
  `strrchr`.
- `POLL_LIMIT` caps how many times `STATUS` is read while waiting for a command to finish.
- `wr` and `rd` write and read one register given its **byte offset**. Because `regs` is a
  pointer to 32-bit values, index 1 is 4 bytes further than index 0 (C pointer arithmetic), so
  the byte offset is divided by 4. For example, `STATUS` at `0x08` is `regs[2]`.
- `static` makes these helpers private to this file. `inline` suggests that the compiler insert
  their body at each call site instead of making a function call; for a single memory access
  that is both smaller and faster.

### Finding the size of the UIO window

```c
/* UIO publishes the region size in /sys/class/uio/uioN/maps/map0/size */
static size_t uio_map_size(const char *dev)
{
    const char *name = strrchr(dev, '/');
    name = name ? name + 1 : dev;
    char path[128];
    snprintf(path, sizeof path, "/sys/class/uio/%s/maps/map0/size", name);
    FILE *f = fopen(path, "r");
    if (!f) return 0x1000;
    unsigned long sz = 0x1000;
    if (fscanf(f, "%lx", &sz) != 1) sz = 0x1000;
    fclose(f);
    return (size_t)sz;
}
```

- `strrchr(dev, '/')` finds the last `/` in a path such as `/dev/uio0`. The next line moves one
  character past it to get `uio0`; if there is no `/`, the whole string is used.
- `snprintf` builds the sysfs path into `path`. Unlike `sprintf`, it never writes more than
  `sizeof path` bytes, so it cannot overflow the buffer.
- **sysfs** (`/sys`) is a virtual file system through which the kernel publishes information
  about devices as small text files.
- `fscanf(f, "%lx", &sz)` reads a hexadecimal number (the file contains something like
  `0x0000000000001000`). `%lx` means unsigned long, hexadecimal.
- If anything fails, the function falls back to `0x1000` (4096 bytes, one memory page), which
  is the size Vivado assigns to this design.

### Mapping the registers

```c
static int map_regs(hsm_t *h, const char *path, size_t size, off_t offset)
{
    h->fd = open(path, O_RDWR | O_SYNC);
    if (h->fd < 0) { perror(path); return HSM_E_IO; }
    h->map_size = size;
    void *p = mmap(NULL, size, PROT_READ | PROT_WRITE, MAP_SHARED, h->fd, offset);
    if (p == MAP_FAILED) { perror("mmap"); close(h->fd); h->fd = -1; return HSM_E_IO; }
    h->regs = (volatile uint32_t *)p;
    return 0;
}
```

This helper does the actual work for both open functions.

- `open(path, O_RDWR | O_SYNC)`
  - `O_RDWR`: open for reading and writing.
  - `O_SYNC`: for these device files, it asks for an **uncached** mapping. Normal memory goes
    through the processor's caches, which may delay or combine writes; for hardware registers
    every access must reach the device immediately and in order.
- `perror(path)` prints the path followed by the reason for the failure (for example,
  "Permission denied" when not run as root).
- `mmap(NULL, size, PROT_READ | PROT_WRITE, MAP_SHARED, h->fd, offset)`
  - `NULL`: let the kernel choose the virtual address.
  - `size`: how many bytes to map.
  - `PROT_READ | PROT_WRITE`: the mapped memory may be read and written.
  - `MAP_SHARED`: writes go to the underlying object, here the hardware. With `MAP_PRIVATE`
    they would go to a private copy and never reach the device.
  - `h->fd`: the file to map.
  - `offset`: where in the file to start. For UIO, map 0 is at offset 0. For `/dev/mem`, the
    offset *is* the physical address.
- On failure `mmap` returns the special value `MAP_FAILED`, not `NULL`. The file is closed so
  that no descriptor leaks, and `fd` is set to `-1` so that a later `hsm_close` does not close
  it a second time.
- On success the pointer is converted to `volatile uint32_t *` and stored.

### Opening and closing

```c
int hsm_open(hsm_t *h, const char *uio_dev)
{
    memset(h, 0, sizeof *h);
    return map_regs(h, uio_dev, uio_map_size(uio_dev), 0);   /* map0 is at offset 0 */
}

/* Fallback when no UIO driver is bound; needs root. */
int hsm_open_mem(hsm_t *h, unsigned long phys)
{
    memset(h, 0, sizeof *h);
    return map_regs(h, "/dev/mem", 0x1000, (off_t)phys);
}
```

Both start by clearing the handle with `memset`, then call `map_regs` with the right file,
size and offset.

```c
void hsm_close(hsm_t *h)
{
    if (h->regs) munmap((void *)h->regs, h->map_size);
    if (h->fd >= 0) close(h->fd);
    h->regs = NULL;
    h->fd = -1;
}
```

Undoes `hsm_open`: remove the mapping, close the file, and reset the fields so that calling
`hsm_close` twice is harmless. The cast `(void *)` removes the `volatile` qualifier, which
`munmap` does not accept.

```c
uint32_t hsm_status(hsm_t *h)     { return rd(h, HSM_REG_STATUS); }
uint32_t hsm_lab_cycles(hsm_t *h) { return rd(h, HSM_REG_LAB_CYCLES); }
```

Direct reads of two registers.

### Packing a block into registers

```c
/* Bytes 0..3 go to DIN0 (most significant word), matching FIPS-197 byte order. */
static void put_block(hsm_t *h, const uint8_t b[16])
{
    for (int i = 0; i < 4; i++) {
        uint32_t w = ((uint32_t)b[4*i] << 24) | ((uint32_t)b[4*i+1] << 16) |
                     ((uint32_t)b[4*i+2] << 8) | b[4*i+3];
        wr(h, HSM_REG_DIN0 + 4*i, w);
    }
}
```

The block is an array of 16 bytes; the hardware wants four 32-bit words, with byte 0 in the
**most significant** position of `DIN0` (the FIPS-197 order, see
[section 1.2](01-aes-math.md#12-the-state-and-the-byte-order)).

For word `i`, bytes `4i` to `4i+3` are placed into bits 31–24, 23–16, 15–8 and 7–0 by shifting
and joined with `|`. For example, the bytes `00 11 22 33` become `0x00112233`.

Why not simply copy the 16 bytes with `memcpy`? Because the ARM processor is
**little-endian**: when it stores a 32-bit value in memory, the *least* significant byte comes
first. Copying the bytes `00 11 22 33` directly into a 32-bit register would produce
`0x33221100`. Building the word with shifts gives the right value regardless of the
processor's byte order. The `(uint32_t)` casts make sure each byte is shifted as a 32-bit value.

```c
static void get_block(hsm_t *h, uint8_t b[16])
{
    for (int i = 0; i < 4; i++) {
        uint32_t w = rd(h, HSM_REG_DOUT0 + 4*i);
        b[4*i] = w >> 24; b[4*i+1] = w >> 16; b[4*i+2] = w >> 8; b[4*i+3] = w;
    }
}
```

The reverse: read each output word and split it into four bytes. Assigning a 32-bit value to a
`uint8_t` keeps only its low 8 bits, so `w >> 16` stored into a byte gives bits 23–16.

### Running a command

```c
static int run_cmd(hsm_t *h, uint8_t cmd)
{
    wr(h, HSM_REG_CMD, cmd);
    for (int i = 0; i < POLL_LIMIT; i++) {
        uint32_t st = rd(h, HSM_REG_STATUS);
        if (st & HSM_ST_DONE)
            return (st & HSM_ST_ERR) ? (int)(rd(h, HSM_REG_ERRCODE) & 0xFF) : HSM_ERR_NONE;
    }
    return HSM_E_TIMEOUT;
}
```

- Writing the opcode to `CMD` starts the command in hardware.
- The loop **polls**: it reads `STATUS` again and again until DONE is set. If ERR is also set,
  it returns the hardware error code; otherwise it returns success.
- If DONE never appears within `POLL_LIMIT` reads, it returns `HSM_E_TIMEOUT` instead of hanging
  forever.

Polling is used instead of an interrupt because the hardware is extremely fast: an encryption
takes about 110 ns. Handling an interrupt in Linux (switching into the kernel, waking the
process) takes microseconds, much longer than simply asking a few times.

### Public operations

```c
int hsm_get_info(hsm_t *h, hsm_info_t *info)
{
    int rc = run_cmd(h, HSM_CMD_GET_INFO);
    if (rc) return rc;
    info->id        = rd(h, HSM_REG_DOUT0 + 0);
    info->features  = rd(h, HSM_REG_DOUT0 + 4);
    info->slot_mask = rd(h, HSM_REG_DOUT0 + 8);
    return 0;
}
```

Runs `GET_INFO` and copies the first three output words into the structure.

```c
static int crypt(hsm_t *h, uint8_t cmd, unsigned slot, const uint8_t in[16], uint8_t out[16])
{
    wr(h, HSM_REG_SLOT, slot & 7);
    put_block(h, in);
    int rc = run_cmd(h, cmd);
    if (rc == HSM_ERR_NONE) get_block(h, out);
    return rc;
}

int hsm_encrypt(hsm_t *h, unsigned slot, const uint8_t in[16], uint8_t out[16])
{ return crypt(h, HSM_CMD_ENCRYPT, slot, in, out); }

int hsm_decrypt(hsm_t *h, unsigned slot, const uint8_t in[16], uint8_t out[16])
{ return crypt(h, HSM_CMD_DECRYPT, slot, in, out); }
```

Encryption and decryption differ only in the opcode, so both use one private helper. It selects
the slot (`& 7` keeps the value in the valid range 0–7), writes the input block, runs the
command, and reads the output only if the command succeeded. On failure `out` is left
untouched.

```c
int  hsm_zeroize(hsm_t *h)    { return run_cmd(h, HSM_CMD_ZEROIZE); }
void hsm_soft_reset(hsm_t *h) { wr(h, HSM_REG_CTRL, 0x1); }
```

`hsm_zeroize` sends `0xFF` through `CMD` and waits for DONE. `hsm_soft_reset` writes bit 0 of
`CTRL`; it does not wait, because a soft reset has no DONE.

```c
const char *hsm_strerror(int code)
{
    switch (code) {
    case HSM_ERR_NONE:       return "success";
    ...
    default:                 return "undefined error";
    }
}
```

Translates any return code, hardware or software, into a short message for printing.

---

## 6.4 `hsm_test.c`: the on-board test

This program is the board's equivalent of the testbench. It uses only the public library
functions (plus one direct register read for the ID), so it also serves as an example of how
to use the library.

### Helpers

```c
static int errors;

static void check(int cond, const char *msg)
{
    printf("  %s %s\n", cond ? "OK  " : "FAIL", msg);
    if (!cond) errors++;
}
```

`errors` is a file-level `static` variable; C initializes such variables to zero. `check` prints
the result of one test and counts failures.

```c
static void hex(const char *label, const uint8_t *b)
{
    printf("       %s ", label);
    for (int i = 0; i < 16; i++) printf("%02x", b[i]);
    printf("\n");
}
```

Prints 16 bytes as 32 hex digits. `%02x` means hexadecimal, at least two digits, padded with a
leading zero.

```c
static double now_s(void)
{
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return t.tv_sec + t.tv_nsec * 1e-9;
}
```

Returns the current time in seconds with nanosecond resolution. `CLOCK_MONOTONIC` is a clock
that only moves forward; unlike the wall-clock time, it does not jump when the system time is
adjusted, which makes it the right clock for measuring durations.

### Command-line options

```c
    const char *dev = "/dev/uio0";
    unsigned long phys = 0;
    long n = 10000;
    int do_zeroize = 0, opt;

    while ((opt = getopt(argc, argv, "d:m:n:z")) != -1) {
        switch (opt) {
        case 'd': dev = optarg; break;
        case 'm': phys = strtoul(optarg, NULL, 0); break;
        case 'n': n = strtol(optarg, NULL, 0); break;
        case 'z': do_zeroize = 1; break;
        default:
            fprintf(stderr, "usage: %s [-d /dev/uioN | -m phys_addr] [-n blocks] [-z]\n", argv[0]);
            return 2;
        }
    }
```

- `getopt` is the standard POSIX parser for command-line options. In the option string
  `"d:m:n:z"`, a letter followed by `:` takes a value (available in `optarg`); `z` takes none.
- `strtoul` / `strtol` convert text to numbers. The base argument `0` accepts decimal (`10000`),
  hexadecimal with `0x` (`0xA0000000`) and octal with a leading `0`.
- An unknown option prints usage to `stderr` and exits with status 2, the usual convention for
  "wrong usage".

| Option | Meaning | Default |
|---|---|---|
| `-d /dev/uioN` | connect through UIO | `/dev/uio0` |
| `-m 0xA0000000` | connect through `/dev/mem` at this physical address | not used |
| `-n N` | number of random round trips | 10000 |
| `-z` | also run the destructive zeroize test | off |

```c
    hsm_t h;
    if (phys ? hsm_open_mem(&h, phys) : hsm_open(&h, dev)) return 1;
```

If `-m` was given, open through `/dev/mem`; otherwise through UIO. Any non-zero return means
failure.

### The tests

```c
    printf("T1 ID register\n");
    uint32_t id = h.regs[HSM_REG_ID / 4];
    printf("       ID = 0x%08x\n", id);
    check(id == 0x48534D01, "ID == 0x48534D01 (otherwise: wrong device or bitstream not loaded)");
    if (id != 0x48534D01) { hsm_close(&h); return 1; }
```

Read the ID directly. If it is wrong, nothing else can work: the wrong device was opened, or a
different design is loaded at that address. The program stops early with a clear message
instead of producing a list of confusing failures.

Note that this check cannot protect against one case: if *no* design is loaded in the PL,
there is nothing on the bus to answer at that address, and on Zynq UltraScale+ such an access
can stall the processor or crash Linux instead of returning a value. Always load the HSM
bitstream (section 7) before running the test.

```c
    if (HSM_ST_STATE(hsm_status(&h)) == HSM_S_ZEROIZED) {
        printf("HSM is zeroized; reload the bitstream first.\n");
        hsm_close(&h);
        return 1;
    }
```

If a previous run used `-z`, the device is still zeroized and every command would fail.

```c
    printf("T2 GET_INFO\n");
    hsm_info_t info;
    rc = hsm_get_info(&h, &info);
    check(rc == 0, hsm_strerror(rc));
    printf("       features = 0x%08x (LAB_BUILD=%u), slot mask = 0x%02x\n",
           info.features, info.features >> 31, info.slot_mask);
```

`info.features >> 31` moves bit 31 down to bit 0, giving 1 for a lab build and 0 for a
production build.

```c
    printf("T3 FIPS-197 C.1 encrypt\n");
    rc = hsm_encrypt(&h, 0, PT, out);
    hex("output:", out);
    check(rc == 0 && memcmp(out, CT, 16) == 0, "ciphertext == 69c4e0d86a7b0430d8cdb78070b4c55a");
    printf("       LAB_CYCLES = %u\n", hsm_lab_cycles(&h));
```

Encrypt the official plaintext with slot 0 and compare all 16 bytes with the official
ciphertext. `memcmp` returns 0 when two memory areas are identical. T4 does the reverse.

```c
    printf("T5 %ld random round trips\n", n);
    srand((unsigned)time(NULL));
    long bad = 0;
    double t0 = now_s();
    for (long i = 0; i < n; i++) {
        uint8_t pt[16];
        for (int j = 0; j < 16; j++) pt[j] = (uint8_t)rand();
        if (hsm_encrypt(&h, 0, pt, out) || hsm_decrypt(&h, 0, out, back) ||
            memcmp(pt, back, 16) != 0 || memcmp(pt, out, 16) == 0)
            bad++;
    }
    double dt = now_s() - t0;
    check(bad == 0, "DECRYPT(ENCRYPT(x)) == x for all blocks");
    if (n > 0)
        printf("       %.1f us per encrypt+decrypt, ~%.2f MB/s (including AXI-Lite polling)\n",
               dt * 1e6 / n, (2.0 * 16 * n) / dt / 1e6);
```

- `srand(time(NULL))` seeds the random generator with the current time, so each run tests
  different data. (`rand()` is not suitable for cryptographic keys, but it is fine for test
  data.)
- A block counts as bad if either call fails, if decryption does not return the original, or if
  the ciphertext equals the plaintext. The `||` operator stops at the first true condition.
- The timing line reports two numbers. Each iteration encrypts and decrypts one block, so the
  time per round trip is

$$
t_{\text{pair}} = \frac{\Delta t}{n}
$$

  and, since each round trip moves $2 \times 16$ bytes through the HSM, the throughput is

$$
\text{throughput} = \frac{2 \cdot 16 \cdot n}{\Delta t}\ \text{bytes/s}
$$

  divided by $10^6$ to print MB/s. This number is dominated by bus transfers (about ten
  register accesses per operation), not by AES itself, which is why the message says
  "including AXI-Lite polling". It becomes part of the week 1 baseline.

```c
    printf("T6 error codes\n");
    rc = hsm_encrypt(&h, 3, PT, out);
    check(rc == HSM_ERR_SLOT_EMPTY, "empty slot -> ERR_SLOT_EMPTY");
```

Slot 3 has no key, so the hardware must refuse.

```c
    if (do_zeroize) {
        printf("T8 ZEROIZE (destructive)\n");
        rc = hsm_zeroize(&h);
        check(rc == 0 && HSM_ST_STATE(hsm_status(&h)) == HSM_S_ZEROIZED, "state = ZEROIZED");
        rc = hsm_encrypt(&h, 0, PT, out);
        check(rc == HSM_ERR_ZEROIZED, "ENCRYPT -> ERR_ZEROIZED");
        hsm_soft_reset(&h);
        check(HSM_ST_STATE(hsm_status(&h)) == HSM_S_ZEROIZED, "soft reset does not leave ZEROIZED");
        printf("       Reload the bitstream to use the HSM again.\n");
    }
```

Only with `-z`, because it disables the device until the bitstream is reloaded. It checks the
same three things as test T8 in the testbench: the device is zeroized, encryption is refused,
and a soft reset cannot undo it.

```c
    hsm_close(&h);
    printf("\nRESULT: %s\n", errors ? "FAILURES" : "ALL TESTS PASSED");
    return errors ? 1 : 0;
```

Exit status 0 means every check passed, 1 means at least one failed, so the program can be
used in scripts (`./hsm_test && echo ok`).

---

## 6.5 `sw/Makefile`

```make
CC     ?= gcc
CROSS  ?= aarch64-linux-gnu-
CFLAGS ?= -O2 -Wall -Wextra -std=c11 -D_POSIX_C_SOURCE=200809L
SRCS   := hsm_test.c hsm.c
```

- `?=` sets a variable only if it is not already set, so each can be overridden from the
  command line (`make CC=clang`).
- `CROSS` is the prefix of the cross-compiler, which runs on a PC but produces ARM64 programs.
- `-O2`: optimize. `-Wall -Wextra`: enable most warnings. `-std=c11`: use the C11 standard.
- `-D_POSIX_C_SOURCE=200809L` defines a macro that makes the C library expose POSIX functions
  such as `getopt` and `clock_gettime`, which plain `-std=c11` hides.

```make
hsm_test: $(SRCS) hsm.h
	$(CC) $(CFLAGS) -o $@ $(SRCS)

cross: $(SRCS) hsm.h
	$(CROSS)gcc $(CFLAGS) -static -o hsm_test $(SRCS)
```

- `hsm_test` is rebuilt whenever a source file or the header changes. `$@` is the name of the
  target.
- `cross` builds with the ARM64 compiler and `-static`, which puts all library code into the
  program itself. The result does not depend on which version of the C library the board's
  Linux image has.

---

## 6.6 Function reference

| Function | Returns | Purpose |
|---|---|---|
| `hsm_open(h, dev)` | 0 or `HSM_E_IO` | Map the registers through `/dev/uioN` |
| `hsm_open_mem(h, phys)` | 0 or `HSM_E_IO` | Map the registers through `/dev/mem` at a physical address |
| `hsm_close(h)` | — | Unmap and close; safe to call twice |
| `hsm_get_info(h, info)` | error code | Read ID, feature bits and slot mask |
| `hsm_encrypt(h, slot, in, out)` | error code | Encrypt 16 bytes with the key in `slot` |
| `hsm_decrypt(h, slot, in, out)` | error code | Decrypt 16 bytes with the key in `slot` |
| `hsm_zeroize(h)` | error code | Erase all keys; device unusable until reset |
| `hsm_soft_reset(h)` | — | Clear flags and data; does not leave ZEROIZED |
| `hsm_status(h)` | `STATUS` value | Raw status register |
| `hsm_lab_cycles(h)` | cycle count | Cycles of the last command (0 in production builds) |
| `hsm_strerror(code)` | text | Human-readable message for any return code |

Private helpers in `hsm.c`: `wr`, `rd` (single register access), `uio_map_size` (read the window
size from sysfs), `map_regs` (open and map), `put_block`, `get_block` (byte order conversion),
`run_cmd` (write opcode and poll), `crypt` (shared body of encrypt and decrypt).

Private helpers in `hsm_test.c`: `check` (report one test), `hex` (print 16 bytes), `now_s`
(monotonic time in seconds).
