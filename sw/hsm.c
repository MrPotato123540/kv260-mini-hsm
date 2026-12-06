#include "hsm.h"

#include <fcntl.h>
#include <stdio.h>
#include <string.h>
#include <sys/file.h>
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

/* Two processes writing DIN/CMD at the same time would mix their requests. */
static int take_lock(hsm_t *h)
{
    h->lock_fd = open(HSM_LOCK_FILE, O_RDWR | O_CREAT, 0666);
    if (h->lock_fd < 0) { perror(HSM_LOCK_FILE); return HSM_E_IO; }
    if (flock(h->lock_fd, LOCK_EX | LOCK_NB) != 0) {
        close(h->lock_fd); h->lock_fd = -1;
        return HSM_E_IN_USE;
    }
    return 0;
}

static int map_regs(hsm_t *h, const char *path, size_t size, off_t offset)
{
    int rc = take_lock(h);
    if (rc) return rc;
    h->fd = open(path, O_RDWR | O_SYNC);
    if (h->fd < 0) { perror(path); hsm_close(h); return HSM_E_IO; }
    h->map_size = size;
    void *p = mmap(NULL, size, PROT_READ | PROT_WRITE, MAP_SHARED, h->fd, offset);
    if (p == MAP_FAILED) { perror("mmap"); hsm_close(h); return HSM_E_IO; }
    h->regs = (volatile uint32_t *)p;
    return 0;
}

static void handle_init(hsm_t *h)
{
    memset(h, 0, sizeof *h);
    h->fd = -1;
    h->lock_fd = -1;
}

int hsm_open(hsm_t *h, const char *uio_dev)
{
    handle_init(h);
    return map_regs(h, uio_dev, uio_map_size(uio_dev), 0);   /* map0 is at offset 0 */
}

/* Fallback when no UIO driver is bound; needs root. */
int hsm_open_mem(hsm_t *h, unsigned long phys)
{
    handle_init(h);
    return map_regs(h, "/dev/mem", 0x1000, (off_t)phys);
}

void hsm_close(hsm_t *h)
{
    if (h->regs) munmap((void *)h->regs, h->map_size);
    if (h->fd >= 0) close(h->fd);
    if (h->lock_fd >= 0) close(h->lock_fd);    /* closing releases the lock */
    h->regs = NULL;
    h->fd = -1;
    h->lock_fd = -1;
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
        if (st & HSM_ST_REJ)                     /* checked first: DONE may belong to another operation */
            return HSM_ERR_BUSY;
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
    if (rc != HSM_ERR_BUSY) hsm_soft_reset(h);  /* wipe DIN/DOUT once the result has been read */
    return rc;
}

int hsm_encrypt(hsm_t *h, unsigned slot, const uint8_t in[16], uint8_t out[16])
{ return crypt(h, HSM_CMD_ENCRYPT, slot, in, out); }

int hsm_decrypt(hsm_t *h, unsigned slot, const uint8_t in[16], uint8_t out[16])
{ return crypt(h, HSM_CMD_DECRYPT, slot, in, out); }

int  hsm_zeroize(hsm_t *h)    { return run_cmd(h, HSM_CMD_ZEROIZE); }
void hsm_soft_reset(hsm_t *h) { wr(h, HSM_REG_CTRL, 0x1); }

int hsm_chip_id(hsm_t *h, uint8_t id[12])
{
    if (!(rd(h, HSM_REG_METER) & 1)) return HSM_ERR_LOCKED;
    for (int i = 0; i < 3; i++) {
        uint32_t w = rd(h, HSM_REG_CHIP_ID0 + 4*i);
        id[4*i] = w >> 24; id[4*i+1] = w >> 16; id[4*i+2] = w >> 8; id[4*i+3] = w;
    }
    return 0;
}

int hsm_unlock(hsm_t *h, const uint8_t code[16])
{
    put_block(h, code);
    int rc = run_cmd(h, HSM_CMD_UNLOCK);
    if (rc != HSM_ERR_BUSY) hsm_soft_reset(h);   /* clears flags; LOCKED stays LOCKED */
    return rc;
}

const char *hsm_strerror(int code)
{
    switch (code) {
    case HSM_ERR_NONE:       return "success";
    case HSM_ERR_UNKNOWN:    return "unknown command";
    case HSM_ERR_BUSY:       return "HSM busy";
    case HSM_ERR_SLOT_EMPTY: return "key slot empty";
    case HSM_ERR_ZEROIZED:   return "HSM zeroized; hardware reset required";
    case HSM_ERR_NOT_IMPL:   return "command not implemented yet";
    case HSM_ERR_FAULT:      return "fault detected (illegal state or stuck core); HSM zeroized";
    case HSM_ERR_LOCKED:     return "HSM locked; send UNLOCK with this chip's code first";
    case HSM_ERR_BAD_CODE:   return "wrong unlock code (3 failures zeroize the HSM)";
    case HSM_E_IO:           return "open/mmap failed";
    case HSM_E_TIMEOUT:      return "timeout waiting for DONE";
    case HSM_E_IN_USE:       return "HSM already in use by another process";
    default:                 return "undefined error";
    }
}
