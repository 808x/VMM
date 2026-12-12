#include "qemu/osdep.h"
#include "qemu/timer.h"
#include "qapi/error.h"
#include "hw/input/hid-trackpad.h"

bool hid_trackpad_apple_guest;

/* Microsoft's published sample PTPHQA blob (any 256 bytes on Windows 10). */
static const uint8_t hid_trackpad_cert_blob[HID_TP_CERT_SIZE] = {
    0xfc, 0x28, 0xfe, 0x84, 0x40, 0xcb, 0x9a, 0x87, 0x0d, 0xbe, 0x57, 0x3c,
    0xb6, 0x70, 0x09, 0x88, 0x07, 0x97, 0x2d, 0x2b, 0xe3, 0x38, 0x34, 0xb6,
    0x6c, 0xed, 0xb0, 0xf7, 0xe5, 0x9c, 0xf6, 0xc2, 0x2e, 0x84, 0x1b, 0xe8,
    0xb4, 0x51, 0x78, 0x43, 0x1f, 0x28, 0x4b, 0x7c, 0x2d, 0x53, 0xaf, 0xfc,
    0x47, 0x70, 0x1b, 0x59, 0x6f, 0x74, 0x43, 0xc4, 0xf3, 0x47, 0x18, 0x53,
    0x1a, 0xa2, 0xa1, 0x71, 0xc7, 0x95, 0x0e, 0x31, 0x55, 0x21, 0xd3, 0xb5,
    0x1e, 0xe9, 0x0c, 0xba, 0xec, 0xb8, 0x89, 0x19, 0x3e, 0xb3, 0xaf, 0x75,
    0x81, 0x9d, 0x53, 0xb9, 0x41, 0x57, 0xf4, 0x6d, 0x39, 0x25, 0x29, 0x7c,
    0x87, 0xd9, 0xb4, 0x98, 0x45, 0x7d, 0xa7, 0x26, 0x9c, 0x65, 0x3b, 0x85,
    0x68, 0x89, 0xd7, 0x3b, 0xbd, 0xff, 0x14, 0x67, 0xf2, 0x2b, 0xf0, 0x2a,
    0x41, 0x54, 0xf0, 0xfd, 0x2c, 0x66, 0x7c, 0xf8, 0xc0, 0x8f, 0x33, 0x13,
    0x03, 0xf1, 0xd3, 0xc1, 0x0b, 0x89, 0xd9, 0x1b, 0x62, 0xcd, 0x51, 0xb7,
    0x80, 0xb8, 0xaf, 0x3a, 0x10, 0xc1, 0x8a, 0x5b, 0xe8, 0x8a, 0x56, 0xf0,
    0x8c, 0xaa, 0xfa, 0x35, 0xe9, 0x42, 0xc4, 0xd8, 0x55, 0xc3, 0x38, 0xcc,
    0x2b, 0x53, 0x5c, 0x69, 0x52, 0xd5, 0xc8, 0x73, 0x02, 0x38, 0x7c, 0x73,
    0xb6, 0x41, 0xe7, 0xff, 0x05, 0xd8, 0x2b, 0x79, 0x9a, 0xe2, 0x34, 0x60,
    0x8f, 0xa3, 0x32, 0x1f, 0x09, 0x78, 0x62, 0xbc, 0x80, 0xe3, 0x0f, 0xbd,
    0x65, 0x20, 0x08, 0x13, 0xc1, 0xe2, 0xee, 0x53, 0x2d, 0x86, 0x7e, 0xa7,
    0x5a, 0xc5, 0xd3, 0x7d, 0x98, 0xbe, 0x31, 0x48, 0x1f, 0xfb, 0xda, 0xaf,
    0xa2, 0xa8, 0x6a, 0x89, 0xd6, 0xbf, 0xf2, 0xd3, 0x32, 0x2a, 0x9a, 0xe4,
    0xcf, 0x17, 0xb7, 0xb8, 0xf4, 0xe1, 0x33, 0x08, 0x24, 0x8b, 0xc4, 0x43,
    0xa5, 0xe5, 0x24, 0xc2
};

/* One contact, byte-for-byte the layout from Microsoft's mandatory PTP
 * sample: confidence=bit0, tip=bit1, 4-bit contact id, 2 bits padding,
 * 16-bit X/Y scaled 0..4095.  5 bytes per contact. */
#define HID_TP_FINGER_BLOCK                                                   \
    0x05, 0x0d,                                /* Usage Page (Digitizer) */    \
    0x09, 0x22, 0xa1, 0x02,                    /* Finger, Logical collection */ \
    0x15, 0x00, 0x25, 0x01,                    /* Logical min 0, max 1 */      \
    0x09, 0x47, 0x09, 0x42,                    /* Confidence, Tip Switch */    \
    0x95, 0x02, 0x75, 0x01, 0x81, 0x02,        /* 2 bits input */              \
    0x95, 0x01, 0x75, 0x04, 0x25, 0x04,        /* 1 x 4 bits, max 4 */         \
    0x09, 0x51, 0x81, 0x02,                    /* Contact Identifier */        \
    0x75, 0x01, 0x95, 0x02, 0x81, 0x03,        /* 2 bits padding */            \
    0x05, 0x01, 0x15, 0x00, 0x26, 0xff, 0x0f,  /* GD, logical 0..4095 */       \
    0x75, 0x10, 0x55, 0x0e, 0x65, 0x13,        /* 16 bits, -2 exp, inch */     \
    0x09, 0x30, 0x35, 0x00, 0x46, 0x9d, 0x01,  /* X physical 413 (105mm, generic fallback; runtime patch overrides) */ \
    0x95, 0x01, 0x81, 0x02,                    /* X input */                   \
    0x46, 0x14, 0x01, 0x09, 0x31, 0x81, 0x02,  /* Y physical 276 (70mm, generic fallback) */ \
    0xc0

/* Microsoft Precision Touchpad report descriptor: PTP collection,
 * configuration collection, and a basic mouse fallback collection. */
static const uint8_t hid_trackpad_report_desc[] = {
    /* Windows Precision Touchpad collection */
    0x05, 0x0d, 0x09, 0x05, 0xa1, 0x01, 0x85, HID_TP_REPORT_TOUCHPAD,
    HID_TP_FINGER_BLOCK, HID_TP_FINGER_BLOCK, HID_TP_FINGER_BLOCK,
    HID_TP_FINGER_BLOCK, HID_TP_FINGER_BLOCK,
    /* Scan Time */
    0x55, 0x0c, 0x66, 0x01, 0x10,
    0x47, 0xff, 0xff, 0x00, 0x00,
    0x27, 0xff, 0xff, 0x00, 0x00,
    0x75, 0x10, 0x95, 0x01, 0x05, 0x0d, 0x09, 0x56, 0x81, 0x02,
    /* Contact Count */
    0x09, 0x54, 0x25, 0x7f, 0x95, 0x01, 0x75, 0x08, 0x81, 0x02,
    /* Buttons 1..3 */
    0x05, 0x09, 0x09, 0x01, 0x09, 0x02, 0x09, 0x03, 0x25, 0x01,
    0x75, 0x01, 0x95, 0x03, 0x81, 0x02, 0x95, 0x05, 0x81, 0x03,
    /* Contact Count Maximum + Pad Type */
    0x05, 0x0d, 0x85, HID_TP_REPORT_CONTACT_MAX,
    0x09, 0x55, 0x09, 0x59, 0x75, 0x04, 0x95, 0x02, 0x25, 0x0f, 0xb1, 0x02,
    /* PTPHQA certification blob */
    0x06, 0x00, 0xff, 0x85, HID_TP_REPORT_CERT, 0x09, 0xc5,
    0x15, 0x00, 0x26, 0xff, 0x00, 0x75, 0x08, 0x96, 0x00, 0x01, 0xb1, 0x02,
    /* Latency Mode (optional) */
    0x05, 0x0d, 0x85, HID_TP_REPORT_LATENCY, 0x09, 0x60,
    0x75, 0x01, 0x95, 0x01, 0x15, 0x00, 0x25, 0x01, 0xb1, 0x02,
    0x95, 0x07, 0xb1, 0x03,
    0xc0,
    /* Device configuration collection */
    0x05, 0x0d, 0x09, 0x0e, 0xa1, 0x01, 0x85, HID_TP_REPORT_CONFIG,
    0x09, 0x22, 0xa1, 0x02,                    /* Finger logical */
    0x09, 0x52, 0x15, 0x00, 0x25, 0x0a, 0x75, 0x08, 0x95, 0x01, 0xb1, 0x02,
    0xc0,
    0x09, 0x22, 0xa1, 0x00,                    /* Finger physical */
    0x85, HID_TP_REPORT_SELECTIVE,
    0x09, 0x57, 0x09, 0x58, 0x75, 0x01, 0x95, 0x02, 0x25, 0x01, 0xb1, 0x02,
    0x95, 0x06, 0xb1, 0x03,
    0xc0,
    0xc0,
    /* Basic mouse fallback */
    0x05, 0x01, 0x09, 0x02, 0xa1, 0x01, 0x85, HID_TP_REPORT_MOUSE,
    0x09, 0x01, 0xa1, 0x00,
    0x05, 0x09, 0x19, 0x01, 0x29, 0x02, 0x25, 0x01, 0x75, 0x01, 0x95, 0x02,
    0x81, 0x02,
    0x95, 0x06, 0x81, 0x03,
    0x05, 0x01, 0x09, 0x30, 0x09, 0x31, 0x75, 0x10, 0x95, 0x02, 0x25, 0x0a,
    0x81, 0x06,
    0xc0,
    0xc0,
};

QEMU_BUILD_BUG_ON(sizeof(hid_trackpad_report_desc) != HID_TP_DESC_SIZE);

static uint8_t hid_trackpad_report_desc_rw[HID_TP_DESC_SIZE];

const uint8_t *hid_trackpad_report_descriptor(size_t *len)
{
    *len = sizeof(hid_trackpad_report_desc_rw);
    return hid_trackpad_report_desc_rw;
}

static bool hid_trackpad_trace(void)
{
    static int trace_en = -1;
    if (trace_en < 0) {
        const char *log = g_getenv("VMM_TOUCH_LOG");
        if (log) {
            int fd = open(log, O_WRONLY | O_CREAT | O_APPEND, 0644);
            if (fd >= 0) {
                dup2(fd, STDERR_FILENO);
                if (fd > STDERR_FILENO) {
                    close(fd);
                }
            }
        }
        trace_en = g_getenv("VMM_TOUCH_TRACE") != NULL || log != NULL;
    }
    return trace_en;
}

static HIDTrackpadState *hid_trackpad_state(HIDState *hs)
{
    return hs->tp;
}

void hid_trackpad_apple_abort_postlift(HIDTrackpadState *tp)
{
    if (!tp) {
        return;
    }
    tp->apple_post_stage = 0;
    tp->apple_post_len = 0;
    if (tp->apple_frame_post) {
        tp->apple_frame_len = 0;
        tp->apple_frame_off = 0;
        tp->apple_frame_post = false;
    }
}

void hid_trackpad_retire_lifted(HIDTrackpadState *tp)
{
    int i;

    for (i = 0; i < HID_TRACKPAD_SLOTS; i++) {
        if (tp->slot[i].just_lifted) {
            tp->slot[i].active = false;
            tp->slot[i].just_lifted = false;
        }
    }
}

static void hid_trackpad_keepalive_cb(void *opaque);

void hid_trackpad_init(HIDState *hs)
{
    HIDTrackpadState *tp = g_new0(HIDTrackpadState, 1);

    memcpy(hid_trackpad_report_desc_rw, hid_trackpad_report_desc,
           sizeof(hid_trackpad_report_desc_rw));
    tp->input_mode = 0x03; /* model=ptp: start in Precision Touchpad mode */
    tp->selective_reporting = 0x03; /* spec default: contacts + buttons */
    tp->keepalive_timer = timer_new_ns(QEMU_CLOCK_VIRTUAL,
                                       hid_trackpad_keepalive_cb, hs);
    hs->tp = tp;
}

void hid_trackpad_reset(HIDState *hs)
{
    HIDTrackpadState *tp = hid_trackpad_state(hs);
    int i;

    if (!tp) {
        return;
    }
    for (i = 0; i < HID_TRACKPAD_SLOTS; i++) {
        tp->slot[i].x = 0;
        tp->slot[i].y = 0;
        tp->slot[i].tool_type = 0;
        tp->slot[i].active = false;
        tp->slot[i].just_lifted = false;
        tp->slot[i].apple_last_valid = false;
        tp->slot[i].ptp_valid = false;
        tp->slot[i].ptp_x = 0;
        tp->slot[i].ptp_y = 0;
    }
    hid_trackpad_evdev_reset(hs);
    if (tp->keepalive_timer) {
        timer_del(tp->keepalive_timer);
    }
    tp->ptp_zero_pending = false;
    tp->ptp_session = false;
    tp->ptp_last_count = 0;
    tp->ptp_settle_until = 0;
    tp->ptp_seq_start = 0;
    tp->settle_c_valid = false;
    tp->input_mode = 0x03; /* experiment: keep PTP mode across USB reset */
    tp->button_type = 0; /* clickpad */
    tp->selective_reporting = 0x03; /* spec default after power reset */
    tp->latency_mode = 0;
    tp->last_scan = 0;
    tp->button_left = false;
    tp->apple_mt_enabled = false;
    tp->apple_info_id = 0;
    tp->pending = false;
    tp->report_len = 0;
    memset(tp->fallback, 0, sizeof(tp->fallback));
    tp->fallback_dx = tp->fallback_dy = 0;
    tp->apple_frame_len = 0;
    tp->apple_frame_off = 0;
    tp->apple_frame_post = false;
    tp->apple_y_3plus = false;
    tp->apple_ts = 0;
    tp->frame_us = 0;
    tp->report_us = 0;
    tp->apple_post_len = 0;
    tp->apple_post_stage = 0;
    tp->apple_post_ts = 0;
    tp->scan_base_us = 0;
}

void hid_trackpad_free(HIDState *hs)
{
    hid_trackpad_evdev_close(hs);
    if (hs->tp && hs->tp->keepalive_timer) {
        timer_free(hs->tp->keepalive_timer);
    }
    g_free(hs->tp);
    hs->tp = NULL;
}

/* Event time of the last contributing frame; keep-alive interpolates. */
static uint64_t hid_trackpad_report_us(HIDTrackpadState *tp)
{
    int64_t t = tp->frame_us;

    if (t <= 0) {
        t = tp->report_us + 8000;
    } else if (t <= tp->report_us) {
        t = tp->report_us + 100;
    } else if (tp->report_us > 0 && t - tp->report_us > 50000) {
        /* Clamp an idle gap: the guest clears its timestamp offset when
         * a contact arrives with a jumped device timestamp, which gates
         * the next gesture. */
        t = tp->report_us + 8000;
    }
    tp->report_us = t;
    tp->frame_us = 0;
    return t;
}

static uint16_t hid_trackpad_scale(int v)
{
    /* QEMU normalises absolute input to 0..0x7fff; PTP wants 0..4095. */
    if (v <= 0) {
        return 0;
    }
    if (v >= 0x7fff) {
        return 4095;
    }
    return (uint16_t)((v * 4095) / 0x7fff);
}

static int hid_trackpad_build_report(HIDState *hs)
{
    HIDTrackpadState *tp = hid_trackpad_state(hs);
    uint8_t *b = tp->report;
    int i, k, p = 0, count = 0;
    int cur_cx = 0, cur_cy = 0;
    int order[HID_TRACKPAD_SLOTS], no = 0;
    static int settle_ticks = -1;
    uint64_t now_tick, scan;

    if (settle_ticks < 0) {
        const char *v = g_getenv("VMM_TOUCH_SETTLE_MS");
        settle_ticks = v ? MAX(0, atoi(v)) * 10 : 500;
    }

    now_tick = hid_trackpad_report_us(tp) / 100;
    if (tp->scan_base_us == 0) {
        tp->scan_base_us = now_tick;
    }
    scan = now_tick - tp->scan_base_us;

    bool surface_on = (tp->selective_reporting & 0x01) != 0;
    bool button_on = (tp->selective_reporting & 0x02) != 0;
    bool frozen = false;
    {
        int tipon = 0, i2;

        for (i2 = 0; i2 < HID_TRACKPAD_SLOTS; i2++) {
            if (tp->slot[i2].active && !tp->slot[i2].just_lifted &&
                tp->slot[i2].tool_type != 2) {
                tipon++;
            }
        }
        if (tipon == 0) {
            tp->ptp_settle_until = 0;
            tp->ptp_seq_start = 0;
        } else {
            if (tp->ptp_last_count == 0) {
                tp->ptp_seq_start = now_tick;
            }
            if (tipon > tp->ptp_last_count &&
                tp->ptp_seq_start != 0 &&
                now_tick - tp->ptp_seq_start < 2500) {
                /* Hold placement after landings; 250ms cap per sequence. */
                uint64_t until = now_tick + settle_ticks;
                uint64_t cap = tp->ptp_seq_start + 2500;

                tp->ptp_settle_until = until < cap ? until : cap;
                tp->settle_c_valid = false;
            }
            frozen = now_tick < tp->ptp_settle_until;
        }
        tp->ptp_last_count = tipon;
    }
    if (frozen) {
        int cn = 0;

        for (i = 0; i < HID_TRACKPAD_SLOTS; i++) {
            if (tp->slot[i].active && !tp->slot[i].just_lifted &&
                tp->slot[i].tool_type != 2) {
                cur_cx += MAX(0, MIN(0x7fff, tp->slot[i].x));
                cur_cy += MAX(0, MIN(0x7fff, tp->slot[i].y));
                cn++;
            }
        }
        if (cn == 0) {
            frozen = false;
            tp->settle_c_valid = false;
        } else {
            cur_cx /= cn;
            cur_cy /= cn;
            if (!tp->settle_c_valid) {
                tp->settle_cx = cur_cx;
                tp->settle_cy = cur_cy;
                tp->settle_c_valid = true;
            }
        }
    } else {
        tp->settle_c_valid = false;
    }

    /* Active contacts first: Contact Count may be read positionally. */
    for (i = 0; i < HID_TRACKPAD_SLOTS; i++) {
        if (tp->slot[i].active && surface_on) {
            order[no++] = i;
        }
    }
    for (i = 0; i < HID_TRACKPAD_SLOTS; i++) {
        if (!(tp->slot[i].active && surface_on)) {
            order[no++] = i;
        }
    }
    b[p++] = HID_TP_REPORT_TOUCHPAD;
    for (k = 0; k < HID_TRACKPAD_SLOTS; k++) {
        HIDTrackpadSlot *slot;

        i = order[k];
        slot = &tp->slot[i];
        uint8_t flags = 0;
        uint16_t x = 0, y = 0;

        /* Never hide contacts; Confidence marks accidents. */
        if (slot->active && surface_on) {
            int tx = MAX(0, MIN(0x7fff, slot->x));
            int ty = MAX(0, MIN(0x7fff, slot->y));

            /* Count includes tip-clear contacts; one-shot count=0 ends. */
            if (slot->tool_type != 2) {
                flags |= 0x01; /* confidence */
            }
            if (!slot->just_lifted) {
                flags |= 0x02; /* tip switch */
            }
            flags |= (uint8_t)(i << 2); /* slot index is unique per frame */
            count++;

            if (!slot->ptp_valid) {
                slot->ptp_x = tx;
                slot->ptp_y = ty;
                slot->ptp_valid = true;
            } else if (slot->just_lifted) {
                /* tip-clearing frame repeats the last reported
                 * position, per spec */
            } else if (!frozen) {
                slot->ptp_x = tx;
                slot->ptp_y = ty;
            } else {
                /* Freeze the centroid, keep the contact offsets: a fresh
                 * pinch must not have its separation frozen. */
                slot->ptp_x = tp->settle_cx + (tx - cur_cx);
                slot->ptp_y = tp->settle_cy + (ty - cur_cy);
            }
            x = hid_trackpad_scale(slot->ptp_x);
            y = hid_trackpad_scale(slot->ptp_y);
            if (hid_trackpad_trace()) {
                fprintf(stderr, "VMVGA-TOUCH ptp slot=%d x=%u y=%u count=%d scan=%u\n",
                        i, x, y, count, (unsigned)(scan & 0xffff));
            }
        } else {
            slot->ptp_valid = false;
        }
        b[p++] = flags;
        b[p++] = x & 0xff;
        b[p++] = (x >> 8) & 0xff;
        b[p++] = y & 0xff;
        b[p++] = (y >> 8) & 0xff;
    }
    /* Keep Scan Time strictly advancing, including lift frames. */
    if (scan <= tp->last_scan) {
        scan = tp->last_scan + 1;
    }
    tp->last_scan = scan;
    b[p++] = scan & 0xff;
    b[p++] = (scan >> 8) & 0xff;
    b[p++] = count;
    b[p++] = (button_on && tp->button_left) ? 1 : 0;
    tp->report_len = p;
    return p;
}

/* 8ms keep-alive while contacts are down or count=0 is owed. */
static void hid_trackpad_arm_keepalive(HIDState *hs)
{
    HIDTrackpadState *tp = hid_trackpad_state(hs);
    bool any = false;
    int i;

    if (!tp || !tp->keepalive_timer) {
        return;
    }
    for (i = 0; i < HID_TRACKPAD_SLOTS; i++) {
        if (tp->slot[i].active) {
            any = true;
        }
    }
    if (any || tp->ptp_zero_pending) {
        timer_mod(tp->keepalive_timer,
                  qemu_clock_get_ns(QEMU_CLOCK_VIRTUAL) + 8 * 1000 * 1000);
    } else {
        timer_del(tp->keepalive_timer);
    }
}

static void hid_trackpad_flush(DeviceState *dev)
{
    HIDState *hs = (HIDState *)dev;
    HIDTrackpadState *tp = hid_trackpad_state(hs);
    bool had_lift = false;
    int i;

    if (!tp || !tp->pending) {
        return;
    }
    if (!tp->apple_mode && tp->input_mode == 0x03 &&
        (tp->selective_reporting & 0x03) == 0) {
        tp->pending = false; /* host selected no input at all */
        return;
    }
    for (i = 0; i < HID_TRACKPAD_SLOTS; i++) {
        if (tp->slot[i].just_lifted) {
            had_lift = true;
        }
    }
    if (hid_trackpad_trace()) {
        fprintf(stderr, "VMVGA-TOUCH sync mode=%d pending=%d\n",
                tp->input_mode, tp->pending);
    }
    if (tp->input_mode == 0x03) {
        /* The Apple serializer owns its own clock.  Running the PTP
         * builder here would consume the event time and then add the
         * 8 ms interpolation again, making the device clock run fast. */
        if (!tp->apple_mode) {
            hid_trackpad_build_report(hs);
        }
        if (!tp->apple_mode || tp->apple_mt_enabled) {
            tp->fallback_dx = tp->fallback_dy = 0;
        }
    } else {
        int dx = MAX(-10, MIN(10, tp->fallback_dx / 4));
        int dy = MAX(-10, MIN(10, -tp->fallback_dy / 4));
        tp->fallback[0] = HID_TP_REPORT_MOUSE;
        tp->fallback[1] = tp->button_left ? 1 : 0;
        tp->fallback[2] = dx & 0xff;
        tp->fallback[3] = (dx >> 8) & 0xff;
        tp->fallback[4] = dy & 0xff;
        tp->fallback[5] = (dy >> 8) & 0xff;
        tp->fallback_dx = tp->fallback_dy = 0;
        tp->report_len = 0;
    }

    /* PTP reports the lift here; Apple retains it for its endpoint poll. */
    if (!tp->apple_mode) {
        int tipon = 0;
        bool any_active = false;

        hid_trackpad_retire_lifted(tp);
        for (i = 0; i < HID_TRACKPAD_SLOTS; i++) {
            if (tp->slot[i].active) {
                any_active = true;
                if (!tp->slot[i].just_lifted &&
                    tp->slot[i].tool_type != 2) {
                    tipon++;
                }
            }
        }
        if (tipon >= 2) {
            tp->ptp_session = true;
        }
        if (any_active) {
            tp->ptp_zero_pending = false;
        } else if (had_lift) {
            /* one follow-up count=0 report ends the touch sequence */
            tp->ptp_zero_pending = true;
        } else {
            tp->ptp_session = false; /* the count=0 report was built */
        }
    }
    /* keep tp->pending set: hid_has_events() gates the interrupt IN on it,
     * so it must stay set until the host actually fetches the report. */
    hs->event(hs);
    hid_trackpad_arm_keepalive(hs);
}

static void hid_trackpad_keepalive_cb(void *opaque)
{
    HIDState *hs = opaque;
    HIDTrackpadState *tp = hid_trackpad_state(hs);
    bool any = false;
    bool expired;
    int tipon = 0, i;

    if (!tp) {
        return;
    }
    expired = hid_trackpad_evdev_expire_lifts(hs);
    for (i = 0; i < HID_TRACKPAD_SLOTS; i++) {
        if (!tp->slot[i].active) {
            continue;
        }
        any = true;
        if (!tp->slot[i].just_lifted && tp->slot[i].tool_type != 2) {
            tipon++;
        }
    }
    if (!expired) {
        if (tp->apple_mode) {
            if (!any) {
                return;
            }
        } else if (tp->ptp_zero_pending) {
            tp->ptp_zero_pending = false; /* flush below builds the 0 report */
        } else if (!(tipon >= 2 || (tipon == 1 && tp->ptp_session))) {
            /*
             * One finger before any gesture: the usb-tablet owns the
             * pointer (evdev session logic), so stay silent.
             */
            return;
        }
    }
    tp->pending = true;
    hid_trackpad_flush((DeviceState *)hs);
}

void hid_trackpad_commit(HIDState *hs)
{
    if (hs->tp && hs->tp->pending) {
        hid_trackpad_flush((DeviceState *)hs);
    }
}

int hid_trackpad_poll(HIDState *hs, uint8_t *buf, int len)
{
    HIDTrackpadState *tp = hid_trackpad_state(hs);
    const uint8_t *src;
    int n;

    if (!tp) {
        return 0;
    }
    if (tp->input_mode == 0x03 || tp->report_len > 0) {
        if (tp->report_len == 0) {
            hid_trackpad_build_report(hs);
        }
        src = tp->report;
        n = tp->report_len;
    } else {
        src = tp->fallback;
        n = sizeof(tp->fallback);
    }
    n = MIN(n, len);
    if (n <= 0) {
        tp->pending = false;
        return 0;
    }
    if (hid_trackpad_trace() && src == tp->report &&
        n > 0 && tp->report[28] > 0) {
        fprintf(stderr, "VMVGA-TOUCH poll n=%d contacts=%d\n", n,
                tp->report[28]);
    }
    memcpy(buf, src, n);
    if (src == tp->report) {
        tp->report_len = 0;
    }
    tp->pending = false;
    hs->idle_pending = false;
    return n;
}


/* ---- Apple Magic Trackpad 2 personality (model=apple) ------------------ */

static const uint8_t hid_trackpad_apple_dm_desc[] = {
    0x06, 0x00, 0xff, 0x09, 0x0b, 0xa1, 0x01, 0x06, 0x00, 0xff, 0x09, 0x0b,
    0x15, 0x00, 0x26, 0xff, 0x00, 0x75, 0x08, 0x96, 0x04, 0x00, 0x85, 0xe0,
    0x81, 0x22, 0x09, 0x0b, 0x96, 0x01, 0x00, 0x85, 0x9a, 0x81, 0x22, 0xc0,
    0x06, 0x00, 0xff, 0x09, 0x14, 0xa1, 0x01, 0x85, 0x90, 0x05, 0x84, 0x75,
    0x01, 0x95, 0x03, 0x15, 0x00, 0x25, 0x01, 0x09, 0x61, 0x05, 0x85, 0x09,
    0x44, 0x09, 0x46, 0x81, 0x02, 0x95, 0x05, 0x81, 0x01, 0x75, 0x08, 0x95,
    0x01, 0x15, 0x00, 0x26, 0xff, 0x00, 0x09, 0x65, 0x81, 0x02, 0xc0,
};

static const uint8_t hid_trackpad_apple_trackpad_desc[] = {
    0x05, 0x01, 0x09, 0x02, 0xa1, 0x01, 0x09, 0x01, 0xa1, 0x00, 0x05, 0x09,
    0x19, 0x01, 0x29, 0x03, 0x15, 0x00, 0x25, 0x01, 0x85, 0x02, 0x95, 0x03,
    0x75, 0x01, 0x81, 0x02, 0x95, 0x01, 0x75, 0x05, 0x81, 0x01, 0x05, 0x01,
    0x09, 0x30, 0x09, 0x31, 0x15, 0x81, 0x25, 0x7f, 0x75, 0x08, 0x95, 0x02,
    0x81, 0x06, 0x95, 0x04, 0x75, 0x08, 0x81, 0x01, 0xc0, 0xc0, 0x05, 0x0d,
    0x09, 0x05, 0xa1, 0x01, 0x06, 0x00, 0xff, 0x09, 0x0c, 0x15, 0x00, 0x26,
    0xff, 0x00, 0x75, 0x08, 0x95, 0x10, 0x85, 0x3f, 0x81, 0x22, 0xc0, 0x06,
    0x00, 0xff, 0x09, 0x0c, 0xa1, 0x01, 0x06, 0x00, 0xff, 0x09, 0x0c, 0x15,
    0x00, 0x26, 0xff, 0x00, 0x85, 0x44, 0x75, 0x08, 0x96, 0x6b, 0x05, 0x81,
    0x00, 0xc0, 0x06, 0x00, 0xff, 0x09, 0x0c, 0xa1, 0x01, 0x06, 0x00, 0xff,
    0x09, 0x0c, 0x15, 0x00, 0x26, 0xff, 0x00, 0x85, 0xd9, 0x75, 0x08, 0x95,
    0x10, 0xb1, 0x02, 0xc0,
};



static const uint8_t hid_trackpad_apple_actuator_desc[] = {
    0x06, 0x00, 0xff, 0x09, 0x0d, 0xa1, 0x01, 0x06, 0x00, 0xff, 0x09, 0x0d,
    0x15, 0x00, 0x26, 0xff, 0x00, 0x75, 0x08, 0x85, 0x3f, 0x96, 0x0f, 0x00,
    0x81, 0x02, 0x09, 0x0d, 0x85, 0x53, 0x96, 0x3f, 0x00, 0x91, 0x02, 0xc0,
};

static const uint8_t hid_trackpad_apple_accel_desc[] = {
    0x06, 0x00, 0xff, 0x09, 0x03, 0xa1, 0x01, 0x06, 0x00, 0xff, 0x09, 0x03,
    0x15, 0x00, 0x26, 0xff, 0x00, 0x85, 0xc0, 0x96, 0x6b, 0x00, 0x75, 0x08,
    0x81, 0x02, 0xc0,
};

QEMU_BUILD_BUG_ON(sizeof(hid_trackpad_apple_dm_desc) !=
                  HID_TP_APPLE_DM_DESC_SIZE);
QEMU_BUILD_BUG_ON(sizeof(hid_trackpad_apple_trackpad_desc) !=
                  HID_TP_APPLE_TRACKPAD_DESC_SIZE);
QEMU_BUILD_BUG_ON(sizeof(hid_trackpad_apple_actuator_desc) !=
                  HID_TP_APPLE_ACTUATOR_DESC_SIZE);
QEMU_BUILD_BUG_ON(sizeof(hid_trackpad_apple_accel_desc) !=
                  HID_TP_APPLE_ACCEL_DESC_SIZE);

const uint8_t *hid_trackpad_apple_report_descriptor(int iface, size_t *len)
{
    switch (iface) {
    case 1:
        *len = sizeof(hid_trackpad_apple_trackpad_desc);
        return hid_trackpad_apple_trackpad_desc;
    case 2:
        *len = sizeof(hid_trackpad_apple_actuator_desc);
        return hid_trackpad_apple_actuator_desc;
    case 3:
        *len = sizeof(hid_trackpad_apple_accel_desc);
        return hid_trackpad_apple_accel_desc;
    default:
        *len = sizeof(hid_trackpad_apple_dm_desc);
        return hid_trackpad_apple_dm_desc;
    }
}

static void hid_trackpad_apple_put_le16(uint8_t *p, uint16_t v)
{
    p[0] = v;
    p[1] = v >> 8;
}

/*
 * Host surface size: from the evdev ABS ranges and resolution when
 * available, overridable for experiments.  Never a fixed pad model.
 */
void hid_trackpad_set_surface(HIDTrackpadState *tp, int mm_x, int mm_y)
{
    uint8_t *d = hid_trackpad_report_desc_rw;
    bool do_x = tp && mm_x > 0, do_y = tp && mm_y > 0;
    uint16_t px = 0, py = 0;
    int i;

    if (!do_x && !do_y) {
        return;
    }
    if (do_x) {
        tp->surface_mm_x = mm_x;
        px = (uint16_t)((int64_t)mm_x * 10 / 254); /* 0.01 inch */
    }
    if (do_y) {
        tp->surface_mm_y = mm_y;
        py = (uint16_t)((int64_t)mm_y * 10 / 254);
    }
    for (i = 0; i + 6 < HID_TP_DESC_SIZE; i++) {
        if (do_x && d[i] == 0x09 && d[i + 1] == 0x30 && d[i + 2] == 0x35 &&
            d[i + 3] == 0x00 && d[i + 4] == 0x46) {
            d[i + 5] = px & 0xff;
            d[i + 6] = px >> 8;
        }
        if (do_y && d[i] == 0x46 && d[i + 3] == 0x09 && d[i + 4] == 0x31) {
            d[i + 1] = py & 0xff;
            d[i + 2] = py >> 8;
        }
    }
}

static void hid_trackpad_apple_set_ts(uint8_t *b, uint32_t ts)
{
    b[9] = ((ts & 0x1f) << 3) | 0x04;
    b[10] = (ts >> 5) & 0xff;
    b[11] = (ts >> 13) & 0xff;
}

static void hid_trackpad_apple_surface(HIDTrackpadState *tp, uint8_t *d9)
{
    const char *e = g_getenv("VMM_APPLE_SURFACE_MM_X");
    int w = e ? atoi(e) : tp->surface_mm_x;
    int h;

    e = g_getenv("VMM_APPLE_SURFACE_MM_Y");
    h = e ? atoi(e) : tp->surface_mm_y;
    if (w <= 0) {
        w = 15600; /* Magic Trackpad 2 reference fallback */
    }
    if (h <= 0) {
        h = 11040;
    }
    hid_trackpad_apple_put_le16(d9 + 1, w);
    hid_trackpad_apple_put_le16(d9 + 5, h);
}

int hid_trackpad_apple_get_feature(HIDState *hs, uint8_t report_id,
                                   uint8_t *buf, int len)
{
    HIDTrackpadState *tp = hid_trackpad_state(hs);
    /* Feature payloads mirror the public VoodooInput simulator. */
    static const uint8_t feat_d1[] = { 0xd1, 0x81 };
    static const uint8_t feat_d3[] = {
        0xd3, 0x01, 0x16, 0x1e, 0x03, 0x95, 0x00, 0x14, 0x1e, 0x62, 0x05,
        0x00, 0x00
    };
    static const uint8_t feat_d0[] = {
        0xd0, 0x02, 0x01, 0x00, 0x14, 0x01, 0x00, 0x1e, 0x00, 0x02, 0x14,
        0x02, 0x01, 0x0e, 0x02, 0x00
    };
    static const uint8_t feat_a1[] = { 0xa1, 0x00, 0x00, 0x05, 0x00, 0xfc, 0x01 };
    static const uint8_t feat_d9[] = {
        0xd9, 0xf0, 0x3c, 0x00, 0x00, 0x20, 0x2b, 0x00, 0x00, 0x44, 0xe3,
        0x52, 0xff, 0xbd, 0x1e, 0xe4, 0x26
    };
    static const uint8_t feat_7f[] = { 0x7f, 0x00, 0x00, 0x00, 0x00 };
    static const uint8_t feat_c8[] = { 0xc8, 0x08 };
    static const uint8_t feat_db[] = {
        0xdb, 0x01, 0x02, 0x00,
        0xd1, 0x81, 0x0d, 0x00,
        0xd3, 0x01, 0x16, 0x1e, 0x03, 0x95, 0x00, 0x14, 0x1e, 0x62, 0x05,
        0x00, 0x00, 0x10, 0x00,
        0xd0, 0x02, 0x01, 0x00, 0x14, 0x01, 0x00, 0x1e, 0x00, 0x02, 0x14,
        0x02, 0x01, 0x0e, 0x02, 0x00, 0x07, 0x00,
        0xa1, 0x00, 0x00, 0x05, 0x00, 0xfc, 0x01, 0x11, 0x00,
        0xd9, 0xf0, 0x3c, 0x00, 0x00, 0x20, 0x2b, 0x00, 0x00, 0x44, 0xe3,
        0x52, 0xff, 0xbd, 0x1e, 0xe4, 0x26,
        0x7f, 0x00, 0x00, 0x00, 0x00
    };
    const uint8_t *src = NULL;
    int srclen = 0;

    if (!tp || len < 1) {
        return 0;
    }
    if (hid_trackpad_trace()) {
        fprintf(stderr, "VMVGA-TOUCH apple get_feature id=%d len=%d\n",
                report_id, len);
    }
    buf[0] = report_id;
    if (len > 1) {
        memset(buf + 1, 0, len - 1);
    }
    switch (report_id) {
    case 0x00:
    case 0x02:
        if (len >= 2) {
            buf[1] = 0x01;
        }
        return len;
    case 0x01:
        /* Report-info mailbox: SET_FEATURE 1 {0x01, target} was written
         * first; the 5-byte reply is {0x01, target, status, len16}.  The
         * lengths are payload lengths excluding the report-id byte. */
        if (len >= 5) {
            uint16_t rlen = 1;
            buf[1] = tp->apple_info_id;
            buf[2] = 0;
            switch (tp->apple_info_id) {
            case 0xdb: rlen = 0x49; break;
            case 0xd9: rlen = 0x11; break;
            case 0xd3: rlen = 0x0c; break;
            case 0xd1: rlen = 1; break;
            case 0xd0: rlen = 0x0f; break;
            case 0xa1: rlen = 6; break;
            case 0x7f: rlen = 4; break;
            case 0xc8: rlen = 1; break;
            default: rlen = 1; break;
            }
            hid_trackpad_apple_put_le16(buf + 3, rlen);
        }
        return len;
    case 0xd1:
        src = feat_d1; srclen = sizeof(feat_d1); break;
    case 0xd3:
        src = feat_d3; srclen = sizeof(feat_d3); break;
    case 0xd0:
        src = feat_d0; srclen = sizeof(feat_d0); break;
    case 0xa1:
        src = feat_a1; srclen = sizeof(feat_a1); break;
    case 0xd9: {
        static uint8_t d9[sizeof(feat_d9)];
        memcpy(d9, feat_d9, sizeof(d9));
        hid_trackpad_apple_surface(tp, d9);
        src = d9; srclen = sizeof(d9); break;
    }
    case 0x7f:
        src = feat_7f; srclen = sizeof(feat_7f); break;
    case 0xc8:
        src = feat_c8; srclen = sizeof(feat_c8); break;
    case 0xdb: {
        static uint8_t db[sizeof(feat_db)];
        memcpy(db, feat_db, sizeof(db));
        hid_trackpad_apple_surface(tp, db + 0x32);
        src = db; srclen = sizeof(db); break;
    }
    default:
        break;
    }
    if (src) {
        memcpy(buf, src, MIN(len, srclen));
    }
    return len;
}

int hid_trackpad_apple_set_feature(HIDState *hs, uint8_t report_id,
                                   const uint8_t *buf, int len)
{
    HIDTrackpadState *tp = hid_trackpad_state(hs);

    if (!tp) {
        return 0;
    }
    if (hid_trackpad_trace()) {
        int i;
        fprintf(stderr, "VMVGA-TOUCH apple set_feature id=%d len=%d data=",
                report_id, len);
        for (i = 0; i < len && i < 24; i++) {
            fprintf(stderr, "%02x", buf[i]);
        }
        fprintf(stderr, "\n");
    }
    if (report_id == 0x01 && len >= 2) {
        tp->apple_info_id = buf[1];
    }
    /* Magic Trackpad 2 USB: report 0x02 with payload 0x01. */
    if (report_id == 0x02 && len >= 2 && buf[1] == 0x01) {
        tp->apple_mt_enabled = true;
    /* Fallback handshake used by some drivers: 0xF1 0x02 0x01. */
    } else if (report_id == 0xf1 && len >= 3 && buf[1] == 0x02 &&
               buf[2] == 0x01) {
        tp->apple_mt_enabled = true;
    }
    return len;
}

/*
 * Finger types by position: thumb at the bottom for 4+ contacts, then
 * index, middle, ring, little by distance; rightmost is index below 4.
 */
static void hid_trackpad_apple_finger_types(HIDTrackpadState *tp,
                                            int ftype[HID_TRACKPAD_SLOTS])
{
    int act[HID_TRACKPAD_SLOTS];
    int na = 0, i, j, thumb = -1, next = 2;

    for (i = 0; i < HID_TRACKPAD_SLOTS; i++) {
        /* MT2FingerType 6 = palm; not part of finger ordering. */
        ftype[i] = tp->slot[i].tool_type == 2 ? 6 : 2;
        if (tp->slot[i].active && !tp->slot[i].just_lifted &&
            tp->slot[i].tool_type != 2) {
            act[na++] = i;
        }
    }
    if (na >= 4) {
        int best = 0, second = -1;
        const char *v = g_getenv("VMM_APPLE_THUMB_MM");
        int thumb_mm = v ? MAX(0, atoi(v)) : 10;
        int thumb_units = tp->surface_mm_y > 0
            ? (int)((int64_t)thumb_mm * 0x7fff * 100 / tp->surface_mm_y)
            : thumb_mm * 370;
        for (i = 1; i < na; i++) {
            if (tp->slot[act[i]].y > tp->slot[act[best]].y) {
                second = best;
                best = i;
            } else if (second < 0 ||
                       tp->slot[act[i]].y > tp->slot[act[second]].y) {
                second = i;
            }
        }
        if (second < 0 ||
            tp->slot[act[best]].y - tp->slot[act[second]].y > thumb_units) {
            thumb = act[best];
            ftype[thumb] = 1;
        }
    }
    /* Nearest to the thumb is index, then middle, ring, little. */
    for (i = 0; i < na; i++) {
        int best = -1, bestd = 0;
        for (j = 0; j < na; j++) {
            int d;
            if (act[j] == thumb || ftype[act[j]] != 2) {
                continue;
            }
            if (thumb >= 0) {
                d = abs(tp->slot[act[j]].x - tp->slot[thumb].x);
            } else {
                d = tp->slot[act[j]].x;
            }
            if (best < 0 || d < bestd) {
                best = j;
                bestd = d;
            }
        }
        if (best < 0) {
            break;
        }
        ftype[act[best]] = next;
        next = 2 + (next - 1) % 4;
    }
}

static int hid_trackpad_apple_build_type5(HIDState *hs, uint8_t *buf, int len)
{
    HIDTrackpadState *tp = hid_trackpad_state(hs);
    int i, p = 12;
    uint32_t ts = (uint32_t)(hid_trackpad_report_us(tp) / 1000);

    if (ts <= tp->apple_ts) {
        ts = tp->apple_ts + 1;
    }
    tp->apple_ts = ts;
    static int yscale = -1;
    static int inv_x = -1;
    static int inv_y = -1;

    if (yscale < 0) {
        const char *v = g_getenv("VMM_APPLE_Y_SCALE");
        yscale = v ? atoi(v) : 100;
    }
    if (inv_x < 0) {
        const char *v = g_getenv("VMM_APPLE_INVERT_X");
        inv_x = v ? atoi(v) != 0 : 1;
    }
    if (inv_y < 0) {
        const char *v = g_getenv("VMM_APPLE_INVERT_Y");
        inv_y = v ? atoi(v) != 0 : 1;
    }

    if (len < p) {
        return 0;
    }
    memset(buf, 0, p);
    buf[0] = 0x02;                 /* mouse report ID */
    buf[1] = tp->button_left ? 1 : 0;
    buf[8] = 0x31;                 /* combined MT report ID */
    hid_trackpad_apple_set_ts(buf, ts);

    int ftype[HID_TRACKPAD_SLOTS];
    int live_count = 0;
    hid_trackpad_apple_finger_types(tp, ftype);
    for (i = 0; i < HID_TRACKPAD_SLOTS; i++) {
        if (tp->slot[i].active && !tp->slot[i].just_lifted) {
            live_count++;
        }
    }
    if (live_count >= 3) {
        tp->apple_y_3plus = true;
    } else if (live_count == 0) {
        tp->apple_y_3plus = false;
    }
    for (i = 0; i < HID_TRACKPAD_SLOTS; i++) {
        HIDTrackpadSlot *slot = &tp->slot[i];
        uint16_t xv, yv;
        int state, f;

        if (!slot->active) {
            continue;
        }
        if (p + 9 > len) {
            break;
        }
        /* VoodooInput packing: X/Y SInt13; state and finger in byte 3. */
        state = slot->just_lifted ? 7 : (slot->apple_last_valid ? 4 : 3);
        f = slot->just_lifted ? 0 : ftype[i];
        {
            int sx = (int)(((int64_t)MAX(0, MIN(slot->x, 0x7fff)) * 8134) / 0x7fff);
            xv = (uint16_t)((inv_x ? sx - 4067 : 4067 - sx)) & 0x1fff;
        }
        {
            int ys = (int)(((int64_t)MAX(0, MIN(slot->y, 0x7fff)) * 5206) / 0x7fff) - 2603;

            if (inv_y && !tp->apple_y_3plus) {
                ys = -ys;
            }
            yv = (uint16_t)((ys * yscale) / 100) & 0x1fff;
        }
        buf[p + 0] = xv & 0xff;
        buf[p + 1] = ((xv >> 8) & 0x1f) | ((yv & 0x07) << 5);
        buf[p + 2] = (yv >> 3) & 0xff;
        buf[p + 3] = ((yv >> 11) & 0x03) |
                     ((f & 0x07) << 2) |
                     ((state & 0x07) << 5);
        if (slot->just_lifted) {
            buf[p + 4] = 0;
            buf[p + 5] = 0;
            buf[p + 6] = 0;
            buf[p + 7] = 0;
        } else {
            buf[p + 4] = 20;
            buf[p + 5] = 20;
            buf[p + 6] = 10;
            buf[p + 7] = tp->button_left ? 120 : 5;
        }
        buf[p + 8] = ((i + 1) & 0x0f) | (4 << 5);
        slot->apple_last_valid = !slot->just_lifted;
        p += 9;
    }
    buf[7] = (tp->button_left || live_count) ? 0x03 : 0x02; /* TouchActive */
    return p;
}

int hid_trackpad_apple_mouse_poll(HIDState *hs, uint8_t *buf, int len)
{
    HIDTrackpadState *tp = hid_trackpad_state(hs);
    int dx, dy;

    if (!tp || tp->apple_mt_enabled || !tp->pending || len < 4) {
        return 0;
    }
    dx = MAX(-127, MIN(127, tp->fallback_dx / 8));
    dy = MAX(-127, MIN(127, -tp->fallback_dy / 8));
    buf[0] = 0x02;                 /* boot mouse report ID */
    buf[1] = tp->button_left ? 1 : 0;
    buf[2] = (uint8_t)(int8_t)dx;
    buf[3] = (uint8_t)(int8_t)dy;
    tp->fallback_dx = tp->fallback_dy = 0;
    tp->pending = false;
    hid_trackpad_retire_lifted(tp);
    hs->idle_pending = false;
    return 4;
}

/*
 * Post-lift sequence from the VoodooInput reference: after the Stop
 * frame, repeat it with the first finger zeroed, then inactive, then a
 * bare header, 10 ms apart.
 */
static int hid_trackpad_apple_build_post(HIDTrackpadState *tp)
{
    uint8_t *f = tp->apple_frame;
    int stage = tp->apple_post_stage;
    uint32_t ts;

    if (stage < 1 || stage > 3 || tp->apple_post_len < 12) {
        return 0;
    }
    memcpy(f, tp->apple_post, tp->apple_post_len);
    ts = tp->apple_post_ts + (stage == 3 ? 20 : 10);
    hid_trackpad_apple_set_ts(f, ts);
    /* The next real frame can be stamped behind the tail; teach the
     * monotonic guard in build_type5 the tail's full-domain stamp. */
    if (ts > tp->apple_ts) {
        tp->apple_ts = ts;
    }
    if (tp->apple_post_len >= 21) {
        if (stage == 1) {
            memset(f + 16, 0, 4);
        } else if (stage == 2) {
            memset(f + 16, 0, 4);
            f[15] &= 0x03;
        }
    }
    tp->apple_frame_len = stage == 3 ? 12 : tp->apple_post_len;
    tp->apple_frame_off = 0;
    tp->apple_frame_post = true;
    tp->apple_post_stage = stage == 3 ? 0 : stage + 1;
    return tp->apple_frame_len;
}

int hid_trackpad_apple_mt_poll(HIDState *hs, uint8_t *buf, int len)
{
    HIDTrackpadState *tp = hid_trackpad_state(hs);
    int n;

    if (!tp || !tp->apple_mt_enabled) {
        return 0;
    }

    /* 0x44 frame: 1387 data bytes + ID, drained 64 bytes at a time. */
    if (tp->apple_frame_len == 0) {
        if (tp->apple_post_stage > 0) {
            if (hid_trackpad_apple_build_post(tp) <= 0) {
                tp->apple_post_stage = 0;
                return 0;
            }
        } else if (tp->pending) {
        n = hid_trackpad_apple_build_type5(hs, tp->apple_frame,
                                           sizeof(tp->apple_frame));
        if (n <= 0) {
            tp->pending = false;
            return 0;
        }
        tp->apple_frame_len = n;
        tp->apple_frame_off = 0;
        tp->apple_frame_post = false;
        tp->pending = false;
        {
            int i, live = 0;

            for (i = 0; i < HID_TRACKPAD_SLOTS; i++) {
                if (tp->slot[i].active && !tp->slot[i].just_lifted) {
                    live++;
                }
            }
            if (live == 0 && n <= (int)sizeof(tp->apple_post)) {
                memcpy(tp->apple_post, tp->apple_frame, n);
                tp->apple_post_len = n;
                tp->apple_post_stage = 1;
                tp->apple_post_ts = tp->apple_ts;
            }
        }
        if (hid_trackpad_trace() && n >= 0x30) {
            int k;
            fprintf(stderr, "VMVGA-TOUCH apple hdr n=%d fingers=%d:", n,
                    (n - 12) / 9);
            for (k = 0; k < 0x30; k++) {
                fprintf(stderr, "%02x", tp->apple_frame[k]);
            }
            fprintf(stderr, "\n");
        }
        hid_trackpad_retire_lifted(tp);
        tp->fallback_dx = tp->fallback_dy = 0;
        } else {
            return 0;
        }
    }

    n = MIN(len, tp->apple_frame_len - tp->apple_frame_off);
    if (n > 0) {
        memcpy(buf, tp->apple_frame + tp->apple_frame_off, n);
        tp->apple_frame_off += n;
    }
    if (tp->apple_frame_off >= tp->apple_frame_len) {
        tp->apple_frame_len = 0;
        tp->apple_frame_off = 0;
        if (tp->apple_post_stage > 0) {
            hid_trackpad_apple_build_post(tp);
        }
    }

    if (hid_trackpad_trace()) {
        fprintf(stderr, "VMVGA-TOUCH apple mt_poll n=%d remaining=%d\n",
                n, tp->apple_frame_len);
    }
    hs->idle_pending = false;
    return n;
}

int hid_trackpad_get_feature(HIDState *hs, uint8_t report_id,
                             uint8_t *buf, int len)
{
    HIDTrackpadState *tp = hid_trackpad_state(hs);
    int n;

    if (!tp) {
        return 0;
    }
    if (hid_trackpad_trace()) {
        fprintf(stderr, "VMVGA-TOUCH get_feature id=%d len=%d\n", report_id,
                len);
    }
    switch (report_id) {
    case HID_TP_REPORT_CONTACT_MAX:
        if (len < 2) {
            return 0;
        }
        buf[0] = HID_TP_REPORT_CONTACT_MAX;
        /* low nibble: contact count maximum, high nibble: pad type */
        buf[1] = (uint8_t)(((tp->button_type & 0x0f) << 4) |
                           HID_TRACKPAD_SLOTS);
        return 2;
    case HID_TP_REPORT_CERT:
        n = MIN(len, HID_TP_CERT_SIZE + 1);
        if (n <= 0) {
            return 0;
        }
        buf[0] = HID_TP_REPORT_CERT;
        memcpy(buf + 1, hid_trackpad_cert_blob, n - 1);
        return n;
    case HID_TP_REPORT_CONFIG:
        if (len < 2) {
            return 0;
        }
        buf[0] = HID_TP_REPORT_CONFIG;
        buf[1] = tp->input_mode;
        return 2;
    case HID_TP_REPORT_SELECTIVE:
        if (len < 2) {
            return 0;
        }
        buf[0] = HID_TP_REPORT_SELECTIVE;
        buf[1] = tp->selective_reporting & 0x03;
        return 2;
    case HID_TP_REPORT_LATENCY:
        if (len < 2) {
            return 0;
        }
        buf[0] = HID_TP_REPORT_LATENCY;
        buf[1] = tp->latency_mode & 0x01;
        return 2;
    default:
        return 0;
    }
}

int hid_trackpad_set_feature(HIDState *hs, uint8_t report_id,
                             const uint8_t *buf, int len)
{
    HIDTrackpadState *tp = hid_trackpad_state(hs);

    if (!tp || len < 2) {
        return 0;
    }
    if (hid_trackpad_trace()) {
        fprintf(stderr, "VMVGA-TOUCH set_feature id=%d value=%d len=%d\n",
                report_id, buf[1], len);
    }
    switch (report_id) {
    case HID_TP_REPORT_CONFIG:
        if (buf[1] != 0x03 && tp->input_mode == 0x03 && !tp->apple_mode) {
            /* Mode switch: report all contacts up first (spec). */
            int i;
            bool any = false;

            for (i = 0; i < HID_TRACKPAD_SLOTS; i++) {
                if (tp->slot[i].active) {
                    tp->slot[i].just_lifted = true;
                    any = true;
                }
            }
            if (any) {
                hid_trackpad_build_report(hs);
                hid_trackpad_retire_lifted(tp);
                tp->pending = true;
                hs->event(hs);
            }
            tp->ptp_zero_pending = false;
            tp->ptp_session = false;
            memset(tp->fallback, 0, sizeof(tp->fallback));
            tp->fallback_dx = tp->fallback_dy = 0;
        }
        tp->input_mode = buf[1];
        if (tp->input_mode == 0x03) {
            memset(tp->fallback, 0, sizeof(tp->fallback));
            tp->fallback_dx = tp->fallback_dy = 0;
            tp->report_len = 0;
        }
        return 2;
    case HID_TP_REPORT_CONTACT_MAX:
        tp->button_type = (buf[1] >> 4) & 0x0f;
        return 2;
    case HID_TP_REPORT_SELECTIVE:
        tp->selective_reporting = buf[1] & 0x03;
        return 2;
    case HID_TP_REPORT_LATENCY:
        tp->latency_mode = buf[1] & 0x01;
        return 2;
    default:
        return 0;
    }
}

static int hid_trackpad_state_post_load(void *opaque, int version_id)
{
    HIDTrackpadState *tp = opaque;
    int i;

    (void)version_id;
    /* Touch input is transient; start the restored device clean.  The
     * host config fields loaded above are kept. */
    for (i = 0; i < HID_TRACKPAD_SLOTS; i++) {
        tp->slot[i].active = false;
        tp->slot[i].just_lifted = false;
        tp->slot[i].apple_last_valid = false;
        tp->slot[i].ptp_valid = false;
    }
    if (tp->keepalive_timer) {
        timer_del(tp->keepalive_timer);
    }
    tp->pending = false;
    tp->report_len = 0;
    tp->button_left = false;
    memset(tp->fallback, 0, sizeof(tp->fallback));
    tp->fallback_dx = tp->fallback_dy = 0;
    tp->apple_frame_len = 0;
    tp->apple_frame_off = 0;
    tp->apple_frame_post = false;
    tp->apple_y_3plus = false;
    tp->apple_ts = 0;
    tp->frame_us = 0;
    tp->report_us = 0;
    tp->apple_post_len = 0;
    tp->apple_post_stage = 0;
    tp->apple_post_ts = 0;
    tp->scan_base_us = 0;
    tp->last_scan = 0;
    tp->ptp_zero_pending = false;
    tp->ptp_session = false;
    tp->ptp_last_count = 0;
    tp->ptp_settle_until = 0;
    tp->ptp_seq_start = 0;
    tp->settle_c_valid = false;
    hid_trackpad_evdev_reset_tp(tp);
    return 0;
}

const VMStateDescription vmstate_hid_trackpad_state = {
    .name = "hid-trackpad-state",
    .version_id = 1,
    .minimum_version_id = 1,
    .post_load = hid_trackpad_state_post_load,
    .fields = (const VMStateField[]) {
        VMSTATE_UINT8(input_mode, HIDTrackpadState),
        VMSTATE_UINT8(button_type, HIDTrackpadState),
        VMSTATE_UINT8(selective_reporting, HIDTrackpadState),
        VMSTATE_UINT8(latency_mode, HIDTrackpadState),
        VMSTATE_UINT32(last_scan, HIDTrackpadState),
        VMSTATE_BOOL(button_left, HIDTrackpadState),
        VMSTATE_END_OF_LIST()
    },
};

const VMStateDescription vmstate_hid_trackpad = {
    .name = "hid-trackpad",
    .version_id = 1,
    .minimum_version_id = 1,
    .fields = (const VMStateField[]) {
        VMSTATE_STRUCT_POINTER(tp, HIDState, vmstate_hid_trackpad_state,
                              HIDTrackpadState),
        VMSTATE_END_OF_LIST()
    },
};

