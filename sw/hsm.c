#include "hsm.h"

#include <fcntl.h>
#include <stdio.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>

#define POLL_LIMIT 1000000

static inline void wr(hsm_t *h, uint32_t off, uint32_t v) { h->regs[off / 4] = v; }
static inline uint32_t rd(hsm_t *h, uint32_t off)         { return h->regs[off / 4]; }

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

void hsm_close(hsm_t *h)
{
    if (h->regs) munmap((void *)h->regs, h->map_size);
    if (h->fd >= 0) close(h->fd);
    h->regs = NULL;
    h->fd = -1;
}

uint32_t hsm_status(hsm_t *h)     { return rd(h, HSM_REG_STATUS); }
uint32_t hsm_lab_cycles(hsm_t *h) { return rd(h, HSM_REG_LAB_CYCLES); }

/* Bytes 0..3 go to DIN0 (most significant word), matching FIPS-197 byte order. */
static void put_block(hsm_t *h, const uint8_t b[16])
{
    for (int i = 0; i < 4; i++) {
        uint32_t w = ((uint32_t)b[4*i] << 24) | ((uint32_t)b[4*i+1] << 16) |
                     ((uint32_t)b[4*i+2] << 8) | b[4*i+3];
        wr(h, HSM_REG_DIN0 + 4*i, w);
    }
}

static void get_block(hsm_t *h, uint8_t b[16])
{
    for (int i = 0; i < 4; i++) {
        uint32_t w = rd(h, HSM_REG_DOUT0 + 4*i);
        b[4*i] = w >> 24; b[4*i+1] = w >> 16; b[4*i+2] = w >> 8; b[4*i+3] = w;
    }
}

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

int hsm_get_info(hsm_t *h, hsm_info_t *info)
{
    int rc = run_cmd(h, HSM_CMD_GET_INFO);
    if (rc) return rc;
    info->id        = rd(h, HSM_REG_DOUT0 + 0);
    info->features  = rd(h, HSM_REG_DOUT0 + 4);
    info->slot_mask = rd(h, HSM_REG_DOUT0 + 8);
    return 0;
}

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

int  hsm_zeroize(hsm_t *h)    { return run_cmd(h, HSM_CMD_ZEROIZE); }
void hsm_soft_reset(hsm_t *h) { wr(h, HSM_REG_CTRL, 0x1); }

const char *hsm_strerror(int code)
{
    switch (code) {
    case HSM_ERR_NONE:       return "success";
    case HSM_ERR_UNKNOWN:    return "unknown command";
    case HSM_ERR_BUSY:       return "HSM busy";
    case HSM_ERR_SLOT_EMPTY: return "key slot empty";
    case HSM_ERR_ZEROIZED:   return "HSM zeroized; hardware reset required";
    case HSM_ERR_NOT_IMPL:   return "command not implemented yet";
    case HSM_E_IO:           return "open/mmap failed";
    case HSM_E_TIMEOUT:      return "timeout waiting for DONE";
    default:                 return "undefined error";
    }
}
