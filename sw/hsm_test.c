/*
 * On-board test for the Mini HSM.
 *
 * usage: hsm_test [-d /dev/uio0 | -m 0xA0000000] [-n 10000] [-z]
 *   -d  UIO device (default /dev/uio0)
 *   -m  use /dev/mem at this physical address instead of UIO
 *   -n  number of random round-trip blocks
 *   -z  also run the zeroize test (destructive: reload the bitstream afterwards)
 */
#include "hsm.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

static int errors;

static void check(int cond, const char *msg)
{
    printf("  %s %s\n", cond ? "OK  " : "FAIL", msg);
    if (!cond) errors++;
}

static void hex(const char *label, const uint8_t *b)
{
    printf("       %s ", label);
    for (int i = 0; i < 16; i++) printf("%02x", b[i]);
    printf("\n");
}

/* Raw command write, for inputs the library never produces */
static int raw_cmd(hsm_t *h, uint32_t value)
{
    h->regs[HSM_REG_CMD / 4] = value;
    for (int i = 0; i < 1000000; i++) {
        uint32_t st = hsm_status(h);
        if (st & HSM_ST_DONE)
            return (st & HSM_ST_ERR) ? (int)(h->regs[HSM_REG_ERRCODE / 4] & 0xFF) : HSM_ERR_NONE;
    }
    return HSM_E_TIMEOUT;
}

static double now_s(void)
{
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return t.tv_sec + t.tv_nsec * 1e-9;
}

int main(int argc, char **argv)
{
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

    hsm_t h;
    int rc = phys ? hsm_open_mem(&h, phys) : hsm_open(&h, dev);
    if (rc) { fprintf(stderr, "open failed: %s\n", hsm_strerror(rc)); return 1; }

    /* FIPS-197 Appendix C.1 (key fixed in hardware: 000102..0f) */
    static const uint8_t PT[16] = {0x00,0x11,0x22,0x33,0x44,0x55,0x66,0x77,
                                   0x88,0x99,0xaa,0xbb,0xcc,0xdd,0xee,0xff};
    static const uint8_t CT[16] = {0x69,0xc4,0xe0,0xd8,0x6a,0x7b,0x04,0x30,
                                   0xd8,0xcd,0xb7,0x80,0x70,0xb4,0xc5,0x5a};
    uint8_t out[16], back[16];

    printf("T1 ID register\n");
    uint32_t id = h.regs[HSM_REG_ID / 4];
    printf("       ID = 0x%08x\n", id);
    check(id == 0x48534D01, "ID == 0x48534D01 (otherwise: wrong device or bitstream not loaded)");
    if (id != 0x48534D01) { hsm_close(&h); return 1; }

    if (HSM_ST_STATE(hsm_status(&h)) == HSM_S_ZEROIZED) {
        printf("HSM is zeroized; reload the bitstream first.\n");
        hsm_close(&h);
        return 1;
    }

    printf("T2 GET_INFO\n");
    hsm_info_t info;
    rc = hsm_get_info(&h, &info);
    check(rc == 0, hsm_strerror(rc));
    printf("       features = 0x%08x (LAB_BUILD=%u), slot mask = 0x%02x\n",
           info.features, info.features >> 31, info.slot_mask);

    printf("T3 FIPS-197 C.1 encrypt\n");
    rc = hsm_encrypt(&h, 0, PT, out);
    hex("output:", out);
    check(rc == 0 && memcmp(out, CT, 16) == 0, "ciphertext == 69c4e0d86a7b0430d8cdb78070b4c55a");
    printf("       LAB_CYCLES = %u\n", hsm_lab_cycles(&h));

    printf("T4 FIPS-197 C.1 decrypt\n");
    rc = hsm_decrypt(&h, 0, CT, out);
    check(rc == 0 && memcmp(out, PT, 16) == 0, "plaintext == 00112233445566778899aabbccddeeff");
    printf("       LAB_CYCLES = %u\n", hsm_lab_cycles(&h));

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

    printf("T6 error codes\n");
    rc = hsm_encrypt(&h, 3, PT, out);
    check(rc == HSM_ERR_SLOT_EMPTY, "empty slot -> ERR_SLOT_EMPTY");

    printf("T7 opcode upper bits must be zero\n");
    rc = raw_cmd(&h, 0x00000102);
    check(rc == HSM_ERR_UNKNOWN, "CMD = 0x00000102 -> ERR_UNKNOWN, not ENCRYPT");

    printf("T8 data hygiene\n");
    rc = hsm_encrypt(&h, 0, PT, out);
    int wiped = 1;
    for (int i = 0; i < 4; i++)
        if (h.regs[HSM_REG_DOUT0 / 4 + i] != 0 || h.regs[HSM_REG_DIN0 / 4 + i] != 0) wiped = 0;
    check(rc == 0 && wiped, "after an operation DIN reads 0 and DOUT has been wiped");

    printf("T9 one process at a time\n");
    hsm_t h2;
    rc = phys ? hsm_open_mem(&h2, phys) : hsm_open(&h2, dev);
    check(rc == HSM_E_IN_USE, "second open is refused while the HSM is open");
    if (rc == 0) hsm_close(&h2);

    if (do_zeroize) {
        printf("T10 ZEROIZE (destructive)\n");
        rc = hsm_zeroize(&h);
        check(rc == 0 && HSM_ST_STATE(hsm_status(&h)) == HSM_S_ZEROIZED, "state = ZEROIZED");
        rc = hsm_encrypt(&h, 0, PT, out);
        check(rc == HSM_ERR_ZEROIZED, "ENCRYPT -> ERR_ZEROIZED");
        hsm_soft_reset(&h);
        check(HSM_ST_STATE(hsm_status(&h)) == HSM_S_ZEROIZED, "soft reset does not leave ZEROIZED");
        printf("       Reload the bitstream to use the HSM again.\n");
    }

    hsm_close(&h);
    printf("\nRESULT: %s\n", errors ? "FAILURES" : "ALL TESTS PASSED");
    return errors ? 1 : 0;
}
