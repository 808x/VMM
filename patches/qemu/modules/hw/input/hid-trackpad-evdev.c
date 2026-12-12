/* Native Linux evdev source for PTP and Apple serializers. */

#include "qemu/osdep.h"
#include <math.h>
#include "qapi/error.h"
#include "qemu/main-loop.h"
#include "hw/input/hid-trackpad.h"

#ifdef CONFIG_LINUX

#include <linux/input.h>
#include <sys/ioctl.h>
#include <fcntl.h>
#include <unistd.h>
#include <errno.h>

#ifndef MT_TOOL_PALM
#define MT_TOOL_PALM 2
#endif

struct HIDTrackpadEvdev {
    int fd;
    bool grab;
    bool single;
    bool session;
    int x_min, x_max;
    int y_min, y_max;
    int cur_slot;
    bool sync_drop;
    /* Virtual sensor: gained positions. 1F 1:1; 2F gain2/gain2y;
     * 3F+ gain3 (Apple) or gain3p (PTP). */
    int gain3;
    int gain3p;
    int gain2;
    int gain2y; /* 2-finger vertical (scroll) gain, PTP only */
    int gain2a_y; /* 2-finger vertical gain, Apple */
    /* Ramped gains: count changes (finger flap at pad edges) would
     * otherwise step the gain instantly, kicking gesture velocity
     * spikes that hosts read as flicks. */
    int gain_cur_x;
    int gain_cur_y;
    int count_peak;
    int count_hold;
    int rem_x, rem_y;
    int raw_x[HID_TRACKPAD_SLOTS];
    int raw_y[HID_TRACKPAD_SLOTS];
    /* Unclamped virtual positions (gain accumulated); slot->x/y hold
     * the soft-clipped reports derived from these. */
    int virt_x[HID_TRACKPAD_SLOTS];
    int virt_y[HID_TRACKPAD_SLOTS];
    int anchor_x[HID_TRACKPAD_SLOTS];
    int anchor_y[HID_TRACKPAD_SLOTS];
    bool gained_x[HID_TRACKPAD_SLOTS];
    bool gained_y[HID_TRACKPAD_SLOTS];
    /* Shared soft-clip anchor per axis (centroid at second landing). */
    int canchor_x, canchor_y;
    bool canchor_x_valid, canchor_y_valid;
    bool have_raw_x[HID_TRACKPAD_SLOTS];
    bool have_raw_y[HID_TRACKPAD_SLOTS];
};

void hid_trackpad_evdev_set_apple_gain_y(HIDState *hs, int value)
{
    HIDTrackpadEvdev *e = hs && hs->tp ? hs->tp->evdev : NULL;

    if (e) {
        e->gain2a_y = MAX(100, value);
    }
}

static bool evdev_abs_range(int fd, int code, int *lo, int *hi, int *res)
{
    struct input_absinfo ai;

    if (ioctl(fd, EVIOCGABS(code), &ai) < 0) {
        return false;
    }
    *lo = ai.minimum;
    *hi = ai.maximum;
    if (res) {
        *res = ai.resolution;
    }
    return *hi > *lo;
}

static int evdev_abs_value(int fd, int code)
{
    struct input_absinfo ai;

    return ioctl(fd, EVIOCGABS(code), &ai) < 0 ? -1 : ai.value;
}

static bool evdev_mt_slots(int fd, int code, int *out, int n)
{
    uint8_t buf[4 + sizeof(int) * HID_TRACKPAD_SLOTS];
    int *v = (int *)(buf + 4);
    int i;

    *(uint32_t *)buf = code;
    if (ioctl(fd, EVIOCGMTSLOTS(4 + n * sizeof(int)), buf) < 0) {
        return false;
    }
    for (i = 0; i < n; i++) {
        out[i] = v[i];
    }
    return true;
}

static int evdev_map(int value, int lo, int hi, int out_hi)
{
    if (hi <= lo) {
        return 0;
    }
    value = MAX(lo, MIN(value, hi));
    return (int)((((int64_t)value - lo) * out_hi) / (hi - lo));
}

static void evdev_reset_slots(HIDState *hs)
{
    HIDTrackpadState *tp = hs->tp;
    int i;

    if (tp->evdev) {
        memset(tp->evdev->have_raw_x, 0, sizeof(tp->evdev->have_raw_x));
        memset(tp->evdev->have_raw_y, 0, sizeof(tp->evdev->have_raw_y));
    }
    for (i = 0; i < HID_TRACKPAD_SLOTS; i++) {
        tp->slot[i].active = false;
        tp->slot[i].just_lifted = false;
        tp->slot[i].tool_type = 0;
    }
    tp->pending = true;
}

static int evdev_active_slots(HIDTrackpadState *tp)
{
    int i, n = 0;

    for (i = 0; i < HID_TRACKPAD_SLOTS; i++) {
        if (tp->slot[i].active && !tp->slot[i].just_lifted) {
            n++;
        }
    }
    return n;
}

/* Exponential approach to the edge from an anchor; slope 1 at anchor. */
static int evdev_softclip(int u, int anchor)
{
    const int r = 0x7fff;

    if (u >= anchor) {
        if (anchor >= r) {
            return r;
        }
        return r - (int)((r - anchor) *
                         exp(-(double)(u - anchor) / (r - anchor)));
    }
    if (anchor <= 0) {
        return 0;
    }
    return (int)(anchor * exp(-(double)(anchor - u) / anchor));
}

/* Fold one raw axis sample into the gained virtual position. */
static void evdev_apply_axis(HIDTrackpadEvdev *e, HIDTrackpadState *tp,
                             int idx, bool is_x, int raw)
{
    HIDTrackpadSlot *slot = &tp->slot[idx];
    int *prev = is_x ? &e->raw_x[idx] : &e->raw_y[idx];
    int *virt = is_x ? &e->virt_x[idx] : &e->virt_y[idx];
    int *anchor = is_x ? &e->anchor_x[idx] : &e->anchor_y[idx];
    bool *have = is_x ? &e->have_raw_x[idx] : &e->have_raw_y[idx];
    bool *gained = is_x ? &e->gained_x[idx] : &e->gained_y[idx];
    int *vpos = is_x ? &slot->x : &slot->y;
    int nactive = evdev_active_slots(tp);
    int ntarget = MAX(nactive, e->count_peak);
    int target = ntarget >= 3 ? (tp->apple_mode ? e->gain3 : e->gain3p) : 100;
    int *cur = is_x ? &e->gain_cur_x : &e->gain_cur_y;
    static int ramp_div = -1;
    int gain;

    if (ramp_div < 0) {
        const char *v = g_getenv("VMM_TOUCH_GAIN_RAMP");
        ramp_div = v ? MAX(1, MIN(8, atoi(v))) : 2;
    }
    /* Snap up (classify at the new count), ramp down (no speed step). */
    if (!*have || target > *cur) {
        *cur = target;
    } else {
        int diff = target - *cur;

        if (diff < -3) {
            int step = diff / ramp_div;
            *cur += step ? step : -1;
        } else {
            *cur = target;
        }
    }
    gain = *cur;

    if (!*have) {
        *prev = raw;
        *have = true;
        *virt = raw;
        *anchor = raw;
        *gained = false;
        if (is_x) {
            e->rem_x = 0;
        } else {
            e->rem_y = 0;
        }
    } else {
        int d = raw - *prev;

        /* Boot-mouse fallback (before the guest enables MT) follows slot 0. */
        if (idx == 0) {
            if (is_x) {
                tp->fallback_dx += d;
            } else {
                tp->fallback_dy += d;
            }
        }
        {
            int64_t num = (int64_t)d * gain + (is_x ? e->rem_x : e->rem_y);
            int step = (int)(num / 100);

            if (is_x) {
                e->rem_x = (int)(num % 100);
            } else {
                e->rem_y = (int)(num % 100);
            }
            *virt += step;
        }
        *prev = raw;
    }
    if (target != 100) {
        *gained = true;
    }
    /* safety bound only; per-touch travel is inherently bounded */
    *virt = MAX(-0x10000, MIN(0x17fff, *virt));
    {
        bool *cvalid = is_x ? &e->canchor_x_valid : &e->canchor_y_valid;
        int *canchor = is_x ? &e->canchor_x : &e->canchor_y;

        if (nactive == 0) {
            *cvalid = false;
        } else if (!*cvalid) {
            long sum = 0;
            int cnt = 0, i;

            for (i = 0; i < HID_TRACKPAD_SLOTS; i++) {
                bool have_i = is_x ? e->have_raw_x[i] : e->have_raw_y[i];

                if (!tp->slot[i].active || tp->slot[i].just_lifted ||
                    !have_i) {
                    continue;
                }
                sum += is_x ? e->raw_x[i] : e->raw_y[i];
                cnt++;
            }
            if (cnt > 0) {
                *canchor = (int)(sum / cnt);
                *cvalid = true;
            }
        }
    }
    /* Pure 1-finger touches keep the identity mapping; once a touch
     * has been gained (joined a multi-finger gesture), the anchor
     * exponential applies for the rest of that touch, around the
     * common gesture anchor when available. */
    if (!*gained) {
        *vpos = MAX(0, MIN(0x7fff, *virt));
    } else {
        static int softclip = -1;
        int anchor_v = (is_x ? e->canchor_x_valid : e->canchor_y_valid)
                       ? (is_x ? e->canchor_x : e->canchor_y) : *anchor;

        if (softclip < 0) {
            const char *v = g_getenv("VMM_TOUCH_SOFTCLIP");
            softclip = v ? atoi(v) != 0 : 1;
        }
        /* 2F stays linear: the clip suppresses pinch-vs-scroll separation. */
        *vpos = (softclip && ntarget >= 3)
                    ? evdev_softclip(*virt, anchor_v)
                    : MAX(0, MIN(0x7fff, *virt));
    }
}

static void evdev_sync(HIDState *hs)
{
    HIDTrackpadState *tp = hs->tp;
    HIDTrackpadEvdev *e = tp->evdev;
    static int hold_frames = -1;
    int active;

    active = evdev_active_slots(tp);
    if (hold_frames < 0) {
        const char *v = g_getenv("VMM_TOUCH_COUNT_HOLD");
        hold_frames = v ? MAX(0, atoi(v)) : 12;
    }
    if (active >= e->count_peak) {
        e->count_peak = active;
        e->count_hold = hold_frames;
    } else if (e->count_hold > 0) {
        e->count_hold--;
    } else {
        e->count_peak = active;
    }
    if (active == 0) {
        e->count_peak = 0;
        e->count_hold = 0;
    }

    if (e->single) {
        hid_trackpad_commit(hs);
        return;
    }
    if (active >= 2) {
        e->session = true;
        hid_trackpad_commit(hs);
        return;
    }
    if (active == 0 && e->session) {
        e->session = false;
        hid_trackpad_commit(hs);   /* final clear for the gesture */
        return;
    }
    if (!e->session) {
        /* Keep the guest pointer on the usb-tablet until a gesture starts. */
        tp->pending = false;
        hid_trackpad_retire_lifted(tp);
        return;
    }
    hid_trackpad_commit(hs);       /* report the remaining finger */
}

/* Rebuild state after SYN_DROPPED: query the kernel's current MT state. */
static void evdev_resync(HIDState *hs)
{
    HIDTrackpadState *tp = hs->tp;
    HIDTrackpadEvdev *e = tp->evdev;
    int ids[HID_TRACKPAD_SLOTS], xs[HID_TRACKPAD_SLOTS];
    int ys[HID_TRACKPAD_SLOTS], tools[HID_TRACKPAD_SLOTS] = { 0 };
    uint8_t keys[(BTN_LEFT / 8) + 1];
    int i;

    if (!e) {
        return;
    }
    e->cur_slot = evdev_abs_value(e->fd, ABS_MT_SLOT);
    if (e->cur_slot < 0 || e->cur_slot >= HID_TRACKPAD_SLOTS) {
        e->cur_slot = 0;
    }
    if (!evdev_mt_slots(e->fd, ABS_MT_TRACKING_ID, ids, HID_TRACKPAD_SLOTS) ||
        !evdev_mt_slots(e->fd, ABS_MT_POSITION_X, xs, HID_TRACKPAD_SLOTS) ||
        !evdev_mt_slots(e->fd, ABS_MT_POSITION_Y, ys, HID_TRACKPAD_SLOTS)) {
        return;
    }
    evdev_mt_slots(e->fd, ABS_MT_TOOL_TYPE, tools, HID_TRACKPAD_SLOTS);
    e->count_peak = e->count_hold = 0;
    e->gain_cur_x = e->gain_cur_y = 100;
    e->canchor_x_valid = e->canchor_y_valid = false;
    e->session = false;
    e->rem_x = e->rem_y = 0;
    tp->frame_us = 0;
    for (i = 0; i < HID_TRACKPAD_SLOTS; i++) {
        HIDTrackpadSlot *sl = &tp->slot[i];
        int rx = evdev_map(xs[i], e->x_min, e->x_max, 0x7fff);
        int ry = evdev_map(ys[i], e->y_min, e->y_max, 0x7fff);

        sl->active = ids[i] >= 0;
        sl->just_lifted = false;
        sl->tool_type = sl->active && tools[i] == MT_TOOL_PALM ? 2 : 1;
        sl->apple_last_valid = false;
        sl->ptp_valid = false;
        sl->x = sl->active ? rx : 0;
        sl->y = sl->active ? ry : 0;
        e->have_raw_x[i] = e->have_raw_y[i] = sl->active;
        e->gained_x[i] = e->gained_y[i] = false;
        e->raw_x[i] = e->virt_x[i] = e->anchor_x[i] = rx;
        e->raw_y[i] = e->virt_y[i] = e->anchor_y[i] = ry;
    }
    if (ioctl(e->fd, EVIOCGKEY(sizeof(keys)), keys) >= 0) {
        tp->button_left = (keys[BTN_LEFT / 8] >> (BTN_LEFT % 8)) & 1;
    }
    tp->pending = true;
}

static void hid_trackpad_evdev_read(void *opaque)
{
    HIDState *hs = opaque;
    HIDTrackpadState *tp = hs->tp;
    HIDTrackpadEvdev *e = tp ? tp->evdev : NULL;
    struct input_event ev[64];
    ssize_t n;
    int i, count;

    if (!e) {
        return;
    }
    n = read(e->fd, ev, sizeof(ev));
    if (n < 0) {
        if (errno == EAGAIN || errno == EINTR) {
            return;
        }
        hid_trackpad_evdev_close(hs);      /* unplugged or revoked */
        return;
    }
    if (n == 0) {
        hid_trackpad_evdev_close(hs);
        return;
    }
    count = n / sizeof(ev[0]);
    for (i = 0; i < count; i++) {
        HIDTrackpadSlot *slot = NULL;

        if (e->sync_drop) {
            if (ev[i].type == EV_SYN && ev[i].code == SYN_REPORT) {
                e->sync_drop = false;
                evdev_resync(hs);
                evdev_sync(hs);
            }
            continue;
        }
        if (e->cur_slot >= 0 && e->cur_slot < HID_TRACKPAD_SLOTS) {
            slot = &tp->slot[e->cur_slot];
        }

        switch (ev[i].type) {
        case EV_ABS:
            switch (ev[i].code) {
            case ABS_MT_SLOT:
                e->cur_slot = -1;
                if (ev[i].value >= 0 && ev[i].value < HID_TRACKPAD_SLOTS) {
                    e->cur_slot = ev[i].value;
                }
                break;
            case ABS_MT_TRACKING_ID:
                if (!slot) {
                    break;
                }
                if (ev[i].value >= 0) {
                    if (!slot->active || slot->just_lifted) {
                        slot->tool_type = 0;
                        /* fresh touchdown: re-anchor virtual position
                         * and restart the Apple Start lifecycle */
                        slot->apple_last_valid = false;
                        e->have_raw_x[e->cur_slot] = false;
                        e->have_raw_y[e->cur_slot] = false;
                    }
                    slot->active = true;
                    slot->just_lifted = false;
                    tp->pending = true;
                } else if (slot->active && !slot->just_lifted) {
                    /* Immediate tip-off; debounce broke successive gestures. */
                    slot->just_lifted = true;
                    tp->pending = true;
                }
                break;
            case ABS_MT_POSITION_X:
                if (!slot) {
                    break;
                }
                evdev_apply_axis(e, tp, e->cur_slot, true,
                                 evdev_map(ev[i].value, e->x_min, e->x_max,
                                           0x7fff));
                tp->pending = true;
                break;
            case ABS_MT_POSITION_Y:
                if (!slot) {
                    break;
                }
                evdev_apply_axis(e, tp, e->cur_slot, false,
                                 evdev_map(ev[i].value, e->y_min, e->y_max,
                                           0x7fff));
                tp->pending = true;
                break;
            case ABS_MT_TOOL_TYPE:
                if (!slot) {
                    break;
                }
                slot->tool_type = ev[i].value == MT_TOOL_PALM ? 2 : 1;
                tp->pending = true;
                break;
            default:
                break;
            }
            break;
        case EV_KEY:
            if (ev[i].code == BTN_LEFT) {
                tp->button_left = ev[i].value != 0;
                tp->pending = true;
            }
            break;
        case EV_SYN:
            if (ev[i].code == SYN_REPORT) {
                tp->frame_us = (int64_t)ev[i].input_event_sec * 1000000 +
                               ev[i].input_event_usec;
                evdev_sync(hs);
            } else if (ev[i].code == SYN_DROPPED) {
                e->sync_drop = true;
            }
            break;
        default:
            break;
        }
    }
}

int hid_trackpad_evdev_open(HIDState *hs, const char *path, bool grab,
                            Error **errp)
{
    HIDTrackpadState *tp = hs->tp;
    HIDTrackpadEvdev *e;
    struct input_event ev[64];
    const char *single = g_getenv("VMM_TOUCH_SINGLE");
    const char *gain3 = g_getenv("VMM_TOUCH_GAIN3");
    const char *gain2 = g_getenv("VMM_TOUCH_GAIN2");
    const char *gain3p = g_getenv("VMM_TOUCH_GAIN3_PTP");
    const char *gain2y = g_getenv("VMM_TOUCH_GAIN2_Y");
    const char *gain2a_y = g_getenv("VMM_APPLE_GAIN2_Y");
    int fd, xres = 0, yres = 0;

    if (!tp) {
        error_setg(errp, "trackpad evdev: device is not initialized");
        return -1;
    }
    if (tp->evdev) {
        error_setg(errp, "trackpad evdev: device already open");
        return -1;
    }
    fd = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC);
    if (fd < 0) {
        error_setg_errno(errp, errno, "trackpad evdev: cannot open %s", path);
        return -1;
    }
    e = g_new0(HIDTrackpadEvdev, 1);
    e->fd = fd;
    {
        int clk = CLOCK_MONOTONIC;

        ioctl(fd, EVIOCSCLOCKID, &clk);
    }
    e->grab = grab;
    e->single = single ? atoi(single) != 0 : grab;
    /* Percent gain for 3+ finger motion; default 2.50x, minimum 1.00x. */
    e->gain3 = gain3 ? MAX(100, atoi(gain3)) : 250;
    /* PTP 2F gains; horizontal follows vertical unless overridden. */
    e->gain2y = gain2y ? MAX(100, atoi(gain2y)) : 100;
    e->gain2a_y = gain2a_y ? MAX(100, atoi(gain2a_y)) : 100;
    e->gain2 = gain2 ? MAX(100, atoi(gain2)) : e->gain2y;
    /* Percent gain for 3+ finger PTP motion; default 2.20x. */
    e->gain3p = gain3p ? MAX(100, atoi(gain3p)) : 220;
    e->cur_slot = evdev_abs_value(fd, ABS_MT_SLOT);
    if (e->cur_slot < 0 || e->cur_slot >= HID_TRACKPAD_SLOTS) {
        e->cur_slot = 0;
    }
    if (!evdev_abs_range(fd, ABS_MT_POSITION_X, &e->x_min, &e->x_max,
                         &xres) ||
        !evdev_abs_range(fd, ABS_MT_POSITION_Y, &e->y_min, &e->y_max,
                         &yres)) {
        error_setg(errp, "trackpad evdev: %s has no multitouch axes", path);
        goto fail;
    }
    hid_trackpad_set_surface(tp,
        xres > 0 ? (int)((int64_t)(e->x_max - e->x_min) * 100 / xres) : 0,
        yres > 0 ? (int)((int64_t)(e->y_max - e->y_min) * 100 / yres) : 0);
    if (grab && ioctl(fd, EVIOCGRAB, 1) < 0) {
        error_setg_errno(errp, errno, "trackpad evdev: cannot grab %s", path);
        goto fail;
    }
    /* Discard state accumulated before we started listening. */
    while (read(fd, ev, sizeof(ev)) > 0) {
    }
    qemu_set_fd_handler(fd, hid_trackpad_evdev_read, NULL, hs);
    tp->evdev = e;
    return 0;

fail:
    close(fd);
    g_free(e);
    return -1;
}

void hid_trackpad_evdev_close(HIDState *hs)
{
    HIDTrackpadState *tp = hs ? hs->tp : NULL;
    HIDTrackpadEvdev *e = tp ? tp->evdev : NULL;
    bool needs_clear = false;
    int i;

    if (!e) {
        return;
    }
    for (i = 0; i < HID_TRACKPAD_SLOTS; i++) {
        if (tp->slot[i].active) {
            needs_clear = true;
            break;
        }
    }
    if (tp->button_left) {
        needs_clear = true;
    }
    qemu_set_fd_handler(e->fd, NULL, NULL, NULL);
    if (e->grab) {
        ioctl(e->fd, EVIOCGRAB, 0);
    }
    close(e->fd);
    g_free(e);
    tp->evdev = NULL;
    if (needs_clear) {
        evdev_reset_slots(hs);
    }
    tp->button_left = false;
    if (tp->pending) {
        hid_trackpad_commit(hs);
    }
}

#else /* !CONFIG_LINUX */

void hid_trackpad_evdev_set_apple_gain_y(HIDState *hs, int value)
{
    (void)hs;
    (void)value;
}

int hid_trackpad_evdev_open(HIDState *hs, const char *path, bool grab,
                            Error **errp)
{
    (void)hs;
    (void)path;
    (void)grab;
    error_setg(errp, "trackpad evdev is only supported on Linux");
    return -1;
}

void hid_trackpad_evdev_close(HIDState *hs)
{
    (void)hs;
}

#endif
