#ifndef QEMU_HW_USB_DEV_HID_TRACKPAD_H
#define QEMU_HW_USB_DEV_HID_TRACKPAD_H

#include "hw/usb/usb.h"

const USBDesc *usb_trackpad_desc(const char *model);

#endif
