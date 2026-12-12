/*
 * USB identities for the paravirtual PTP/Apple trackpads.  The HID state and
 * serializers live in hw/input/hid-trackpad.c; this file only owns the USB
 * descriptors so dev-hid.c keeps its upstream shape.
 */

#include "qemu/osdep.h"
#include "hw/usb/usb.h"
#include "desc.h"
#include "hw/usb/dev-hid-trackpad.h"
#include "hw/usb/hid.h"
#include "hw/input/hid-trackpad.h"

enum {
    STR_MANUFACTURER = 1,
    STR_PRODUCT_TRACKPAD,
    STR_CONFIG_TRACKPAD,
    STR_SERIAL_TRACKPAD,
    STR_MANUFACTURER_APPLE,
    STR_PRODUCT_APPLE,
    STR_CONFIG_APPLE,
    STR_IFACE_APPLE_DM,
    STR_IFACE_APPLE_TRACKPAD,
    STR_IFACE_APPLE_ACTUATOR,
    STR_IFACE_APPLE_ACCEL,
};

static const USBDescStrings desc_trackpad_strings = {
    [STR_MANUFACTURER]       = "QEMU",
    [STR_PRODUCT_TRACKPAD]   = "QEMU USB Trackpad",
    [STR_CONFIG_TRACKPAD]    = "HID Precision Touchpad",
    [STR_SERIAL_TRACKPAD]    = "31415",
    [STR_MANUFACTURER_APPLE] = "Apple Inc.",
    [STR_PRODUCT_APPLE]      = "Magic Trackpad 2",
    [STR_CONFIG_APPLE]       = "Trackpad",
    [STR_IFACE_APPLE_DM]     = "Device Management",
    [STR_IFACE_APPLE_TRACKPAD] = "Trackpad / Boot",
    [STR_IFACE_APPLE_ACTUATOR] = "Actuator",
    [STR_IFACE_APPLE_ACCEL]  = "Accelerometer",
};

static const USBDescMSOS desc_msos_suspend = {
    .SelectiveSuspendEnabled = true,
};


static const USBDescIface desc_iface_trackpad = {
    .bInterfaceNumber              = 0,
    .bNumEndpoints                 = 1,
    .bInterfaceClass               = USB_CLASS_HID,
    .bInterfaceSubClass            = 0,
    .bInterfaceProtocol            = 0,
    .ndesc                         = 1,
    .descs = (USBDescOther[]) {
        {
            .data = (uint8_t[]) {
                0x09, USB_DT_HID, 0x01, 0x00, 0x00, 0x01,
                USB_DT_REPORT, (HID_TP_DESC_SIZE & 0xff),
                ((HID_TP_DESC_SIZE >> 8) & 0xff), /* 554 bytes */
            },
        },
    },
    .eps = (USBDescEndpoint[]) {
        {
            .bEndpointAddress      = USB_DIR_IN | 0x01,
            .bmAttributes          = USB_ENDPOINT_XFER_INT,
            .wMaxPacketSize        = 64,
            .bInterval             = 4, /* high-speed: 1 ms */
        },
    },
};

static const USBDescIface desc_iface_apple_dm = {
    .bInterfaceNumber              = 0,
    .bNumEndpoints                 = 1,
    .bInterfaceClass               = USB_CLASS_HID,
    .bInterfaceSubClass            = 0,
    .bInterfaceProtocol            = 0,
    .iInterface                    = STR_IFACE_APPLE_DM,
    .ndesc                         = 1,
    .descs = (USBDescOther[]) {
        {
            .data = (uint8_t[]) {
                0x09, USB_DT_HID, 0x10, 0x01, 0x00, 0x01,
                USB_DT_REPORT, HID_TP_APPLE_DM_DESC_SIZE, 0x00,
            },
        },
    },
    .eps = (USBDescEndpoint[]) {
        {
            .bEndpointAddress      = USB_DIR_IN | 0x01,
            .bmAttributes          = USB_ENDPOINT_XFER_INT,
            .wMaxPacketSize        = 16,
            .bInterval             = 8,
        },
    },
};

static const USBDescIface desc_iface_apple_trackpad = {
    .bInterfaceNumber              = 1,
    .bNumEndpoints                 = 1,
    .bInterfaceClass               = USB_CLASS_HID,
    .bInterfaceSubClass            = 0x01, /* boot */
    .bInterfaceProtocol            = 0x02, /* mouse */
    .iInterface                    = STR_IFACE_APPLE_TRACKPAD,
    .ndesc                         = 1,
    .descs = (USBDescOther[]) {
        {
            .data = (uint8_t[]) {
                0x09, USB_DT_HID, 0x10, 0x01, 0x00, 0x01,
                USB_DT_REPORT, HID_TP_APPLE_TRACKPAD_DESC_SIZE, 0x00,
            },
        },
    },
    .eps = (USBDescEndpoint[]) {
        {
            .bEndpointAddress      = USB_DIR_IN | 0x03,
            .bmAttributes          = USB_ENDPOINT_XFER_INT,
            .wMaxPacketSize        = 64,
            .bInterval             = 1, /* 1 ms, matches the 05ac:0265 dump */
        },
    },
};

static const USBDescIface desc_iface_apple_actuator = {
    .bInterfaceNumber              = 2,
    .bNumEndpoints                 = 2,
    .bInterfaceClass               = USB_CLASS_HID,
    .bInterfaceSubClass            = 0,
    .bInterfaceProtocol            = 0,
    .iInterface                    = STR_IFACE_APPLE_ACTUATOR,
    .ndesc                         = 1,
    .descs = (USBDescOther[]) {
        {
            .data = (uint8_t[]) {
                0x09, USB_DT_HID, 0x10, 0x01, 0x00, 0x01,
                USB_DT_REPORT, HID_TP_APPLE_ACTUATOR_DESC_SIZE, 0x00,
            },
        },
    },
    .eps = (USBDescEndpoint[]) {
        {
            .bEndpointAddress      = USB_DIR_IN | 0x04,
            .bmAttributes          = USB_ENDPOINT_XFER_INT,
            .wMaxPacketSize        = 16,
            .bInterval             = 8,
        },
        {
            .bEndpointAddress      = USB_DIR_OUT | 0x04,
            .bmAttributes          = USB_ENDPOINT_XFER_INT,
            .wMaxPacketSize        = 64,
            .bInterval             = 2,
        },
    },
};

static const USBDescIface desc_iface_apple_accel = {
    .bInterfaceNumber              = 3,
    .bNumEndpoints                 = 1,
    .bInterfaceClass               = USB_CLASS_HID,
    .bInterfaceSubClass            = 0,
    .bInterfaceProtocol            = 0,
    .iInterface                    = STR_IFACE_APPLE_ACCEL,
    .ndesc                         = 1,
    .descs = (USBDescOther[]) {
        {
            .data = (uint8_t[]) {
                0x09, USB_DT_HID, 0x10, 0x01, 0x00, 0x01,
                USB_DT_REPORT, HID_TP_APPLE_ACCEL_DESC_SIZE, 0x00,
            },
        },
    },
    .eps = (USBDescEndpoint[]) {
        {
            .bEndpointAddress      = USB_DIR_IN | 0x05,
            .bmAttributes          = USB_ENDPOINT_XFER_INT,
            .wMaxPacketSize        = 64,
            .bInterval             = 2,
        },
    },
};

static const USBDescIface desc_ifaces_apple[] = {
    desc_iface_apple_dm,
    desc_iface_apple_trackpad,
    desc_iface_apple_actuator,
    desc_iface_apple_accel,
};

static const USBDescDevice desc_device_trackpad = {
    .bcdUSB                        = 0x0200,
    .bMaxPacketSize0               = 64,
    .bNumConfigurations            = 1,
    .confs = (USBDescConfig[]) {
        {
            .bNumInterfaces        = 1,
            .bConfigurationValue   = 1,
            .iConfiguration        = STR_CONFIG_TRACKPAD,
            .bmAttributes          = USB_CFG_ATT_ONE | USB_CFG_ATT_WAKEUP,
            .bMaxPower             = 50,
            .nif = 1,
            .ifs = &desc_iface_trackpad,
        },
    },
};

static const USBDescDevice desc_device_apple = {
    .bcdUSB                        = 0x0200,
    .bDeviceClass                  = 0x00,
    .bDeviceSubClass               = 0x00,
    .bDeviceProtocol               = 0x00,
    .bMaxPacketSize0               = 64,
    .bNumConfigurations            = 1,
    .confs = (USBDescConfig[]) {
        {
            .bNumInterfaces        = 4,
            .bConfigurationValue   = 1,
            .iConfiguration        = STR_CONFIG_APPLE,
            .bmAttributes          = USB_CFG_ATT_ONE | USB_CFG_ATT_WAKEUP,
            .bMaxPower             = 250, /* 500 mA */
            .nif = 4,
            .ifs = desc_ifaces_apple,
        },
    },
};

static const USBDesc desc_apple = {
    .id = {
        .idVendor          = 0x05ac,
        .idProduct         = 0x0265,
        .bcdDevice         = 0x0804,
        .iManufacturer     = STR_MANUFACTURER_APPLE,
        .iProduct          = STR_PRODUCT_APPLE,
        .iSerialNumber     = STR_SERIAL_TRACKPAD,
    },
    .full = &desc_device_apple,
    .high = &desc_device_apple,
    .str  = desc_trackpad_strings,
};


static const USBDesc desc_trackpad = {
    .id = {
        .idVendor          = 0x0627,
        .idProduct         = 0x0009,
        .bcdDevice         = 0,
        .iManufacturer     = STR_MANUFACTURER,
        .iProduct          = STR_PRODUCT_TRACKPAD,
        .iSerialNumber     = STR_SERIAL_TRACKPAD,
    },
    .full = &desc_device_trackpad,
    .high = &desc_device_trackpad,
    .str  = desc_trackpad_strings,
    .msos = &desc_msos_suspend,
};


const USBDesc *usb_trackpad_desc(const char *model)
{
    if (model == NULL) {
        return NULL;
    }
    if (!strcmp(model, "ptp")) {
        return &desc_trackpad;
    }
    if (!strcmp(model, "apple")) {
        return &desc_apple;
    }
    return NULL;
}
