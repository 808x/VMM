#ifndef QEMU_HID_TRACKPAD_H
#define QEMU_HID_TRACKPAD_H

#include "ui/input.h"
#include "hw/input/hid.h"
#include "migration/vmstate.h"
#include "qapi/error.h"
#include "qemu/timer.h"

extern const VMStateDescription vmstate_hid_trackpad;
extern const VMStateDescription vmstate_hid_trackpad_state;

/* True when an Apple-personality trackpad was realized in this process. */
extern bool hid_trackpad_apple_guest;

#define HID_TRACKPAD_SLOTS 5

/* Report IDs used by the PTP personality. */
#define HID_TP_REPORT_TOUCHPAD   0x01
#define HID_TP_REPORT_CERT       0x02
#define HID_TP_REPORT_CONFIG     0x03
#define HID_TP_REPORT_MOUSE      0x04
#define HID_TP_REPORT_CONTACT_MAX 0x05
#define HID_TP_REPORT_SELECTIVE  0x07
#define HID_TP_REPORT_LATENCY    0x08

#define HID_TP_CERT_SIZE 256
#define HID_TP_DESC_SIZE 554
#define HID_TP_APPLE_DM_DESC_SIZE 83
#define HID_TP_APPLE_TRACKPAD_DESC_SIZE 136
#define HID_TP_APPLE_ACTUATOR_DESC_SIZE 36
#define HID_TP_APPLE_ACCEL_DESC_SIZE 27
#define HID_TP_REPORT_SIZE 64

typedef struct HIDTrackpadSlot {
    int x;
    int y;
    int tool_type;
    bool active;
    bool just_lifted;
    bool apple_last_valid;
    /* PTP output smoothing state (virtual 0..0x7fff coordinates). */
    bool ptp_valid;
    int ptp_x;
    int ptp_y;
} HIDTrackpadSlot;

static inline bool hid_trackpad_slot_live(const HIDTrackpadSlot *slot)
{
    return slot->active && !slot->just_lifted;
}

static inline bool hid_trackpad_slot_tipon(const HIDTrackpadSlot *slot)
{
    return hid_trackpad_slot_live(slot) && slot->tool_type != 2;
}

typedef struct HIDTrackpadEvdev HIDTrackpadEvdev;

typedef struct HIDTrackpadState {
    HIDTrackpadSlot slot[HID_TRACKPAD_SLOTS];
    uint8_t input_mode;
    uint8_t button_type;
    uint8_t selective_reporting;
    uint8_t latency_mode;
    uint32_t last_scan;
    bool button_left;
    bool pending;
    uint8_t report[HID_TP_REPORT_SIZE];
    int report_len;
    bool apple_mode;
    bool apple_mt_enabled;
    uint8_t apple_info_id;
    uint8_t fallback[6];
    int fallback_dx;
    int fallback_dy;
    uint8_t apple_frame[64]; /* type-5 frames are at most 57 bytes */
    int apple_frame_len;
    int apple_frame_off;
    bool apple_frame_post;
    bool apple_y_3plus;
    uint32_t apple_ts;
    int64_t frame_us;
    int64_t report_us;
    uint8_t apple_post[64];
    int apple_post_len;
    int apple_post_stage;
    uint32_t apple_post_ts;  /* full-domain ts of the Stop frame */
    int64_t scan_base_us;
    int surface_mm_x; /* hundredths of mm, from host ABS resolution */
    int surface_mm_y;
    /*
     * Stationary keep-alive: real firmware scans continuously while
     * contacts are down; neither poll path emits frames for a
     * stationary finger on its own (evdev is event-driven and both
     * endpoint polls are pending-gated), which makes Windows release
     * held gestures after its no-report timeout.
     */
    QEMUTimer *keepalive_timer;
    bool ptp_zero_pending;   /* send one count=0 report after final lift */
    bool ptp_session;        /* a >=2-finger PTP gesture is in progress */
    int ptp_last_count;      /* tip-on finger count at previous build */
    uint64_t ptp_settle_until; /* landing-settle deadline, 100us ticks */
    uint64_t ptp_seq_start;  /* sequence start (100us ticks), 0 = none */
    int settle_cx, settle_cy; /* frozen centroid during a settle window */
    bool settle_c_valid;
    HIDTrackpadEvdev *evdev;
} HIDTrackpadState;

void hid_trackpad_init(HIDState *hs);
void hid_trackpad_reset(HIDState *hs);
void hid_trackpad_free(HIDState *hs);
void hid_trackpad_commit(HIDState *hs);
void hid_trackpad_retire_lifted(HIDTrackpadState *tp);
void hid_trackpad_apple_abort_postlift(HIDTrackpadState *tp);
void hid_trackpad_set_surface(HIDTrackpadState *tp, int mm_x, int mm_y);
void hid_trackpad_evdev_reset_tp(HIDTrackpadState *tp);
bool hid_trackpad_evdev_expire_lifts(HIDTrackpadState *tp);
int hid_trackpad_poll(HIDState *hs, uint8_t *buf, int len);
int hid_trackpad_evdev_open(HIDState *hs, const char *path, bool grab,
                            Error **errp);
void hid_trackpad_evdev_close(HIDState *hs);

const uint8_t *hid_trackpad_report_descriptor(size_t *len);
const uint8_t *hid_trackpad_apple_report_descriptor(int iface, size_t *len);
int hid_trackpad_apple_get_feature(HIDState *hs, uint8_t report_id,
                                   uint8_t *buf, int len);
int hid_trackpad_apple_set_feature(HIDState *hs, uint8_t report_id,
                                   const uint8_t *buf, int len);
int hid_trackpad_apple_mouse_poll(HIDState *hs, uint8_t *buf, int len);
int hid_trackpad_apple_mt_poll(HIDState *hs, uint8_t *buf, int len);
int hid_trackpad_get_feature(HIDState *hs, uint8_t report_id,
                             uint8_t *buf, int len);
int hid_trackpad_set_feature(HIDState *hs, uint8_t report_id,
                             const uint8_t *buf, int len);

#endif
