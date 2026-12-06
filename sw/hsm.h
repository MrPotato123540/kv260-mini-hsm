/* Mini HSM user-space library. Register map matches hw/rtl/hsm_top.v. */
#ifndef HSM_H
#define HSM_H

#include <stdint.h>
#include <stddef.h>

#define HSM_REG_ID         0x00
#define HSM_REG_CMD        0x04
#define HSM_REG_STATUS     0x08
#define HSM_REG_ERRCODE    0x0C
#define HSM_REG_SLOT       0x10
#define HSM_REG_DIN0       0x20
#define HSM_REG_DOUT0      0x30
#define HSM_REG_CTRL       0x40
#define HSM_REG_LAB_CYCLES 0x80
#define HSM_REG_CHIP_ID0   0x90        /* 96-bit DNA, 0x90..0x98, most significant word first */
#define HSM_REG_METER      0x9C        /* [0] CHIP_ID valid, [2:1] failed unlock attempts */
#define HSM_WM_BASE        0x400       /* watermark region 0x400..0x7FC */
#define HSM_WM_END         0x800

#define HSM_ST_BUSY        (1u << 0)
#define HSM_ST_DONE        (1u << 1)
#define HSM_ST_ERR         (1u << 2)
#define HSM_ST_REJ         (1u << 3)   /* last CMD write was rejected because the HSM was busy */
#define HSM_ST_STATE(s)    (((s) >> 4) & 0xF)

enum { HSM_S_RESET = 0, HSM_S_LOCKED = 1, HSM_S_READY = 2, HSM_S_BUSY = 3, HSM_S_ZEROIZED = 4,
       HSM_S_UNLOCK = 5 };

enum {
    HSM_CMD_GET_INFO = 0x01,
    HSM_CMD_ENCRYPT  = 0x02,
    HSM_CMD_DECRYPT  = 0x03,
    HSM_CMD_UNLOCK   = 0x10,
    HSM_CMD_ZEROIZE  = 0xFF,
};

enum {
    HSM_ERR_NONE       = 0x00,
    HSM_ERR_UNKNOWN    = 0x01,
    HSM_ERR_BUSY       = 0x02,
    HSM_ERR_SLOT_EMPTY = 0x03,
    HSM_ERR_ZEROIZED   = 0x04,
    HSM_ERR_NOT_IMPL   = 0x05,
    HSM_ERR_FAULT      = 0x06,
    HSM_ERR_LOCKED     = 0x07,
    HSM_ERR_BAD_CODE   = 0x08,
};

/* Return codes: >= 0 hardware ERRCODE (HSM_ERR_BUSY comes from STATUS.REJ), < 0 library error */
#define HSM_E_IO       (-1)
#define HSM_E_TIMEOUT  (-2)
#define HSM_E_IN_USE   (-3)

/* One process at a time: hsm_open takes an exclusive lock on this file */
#define HSM_LOCK_FILE  "/tmp/kv260-mini-hsm.lock"

typedef struct {
    int                fd;
    int                lock_fd;
    volatile uint32_t *regs;
    size_t             map_size;
} hsm_t;

typedef struct {
    uint32_t id;
    uint32_t features;    /* bit0 ENC, bit1 DEC, bit2 METER, bit31 LAB_BUILD */
    uint32_t slot_mask;
} hsm_info_t;

int  hsm_open(hsm_t *h, const char *uio_dev);        /* e.g. "/dev/uio0" */
int  hsm_open_mem(hsm_t *h, unsigned long phys);     /* via /dev/mem, e.g. 0xA0000000 */
void hsm_close(hsm_t *h);

int  hsm_get_info(hsm_t *h, hsm_info_t *info);
int  hsm_encrypt(hsm_t *h, unsigned slot, const uint8_t in[16], uint8_t out[16]);
int  hsm_decrypt(hsm_t *h, unsigned slot, const uint8_t in[16], uint8_t out[16]);
int  hsm_zeroize(hsm_t *h);
void hsm_soft_reset(hsm_t *h);                       /* also wipes DIN and DOUT */

/* Week 2 metering: read the chip ID, send it to the designer, unlock with the reply */
int  hsm_chip_id(hsm_t *h, uint8_t id[12]);          /* 0, or HSM_ERR_LOCKED if not read yet */
int  hsm_unlock(hsm_t *h, const uint8_t code[16]);

uint32_t    hsm_status(hsm_t *h);
uint32_t    hsm_lab_cycles(hsm_t *h);
const char *hsm_strerror(int code);

#endif
