// replay_touchpad.c - replay a recorded evdev gesture log into a virtual
// touchpad that udev/libinput classify as a real touchpad (not a tablet),
// so the host's XInput2 gesture path can be exercised without a human.
//
// usage: replay_touchpad logfile [speed]
#include <fcntl.h>
#include <linux/input.h>
#include <linux/uinput.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#define MAXE 200000

struct ev { double t; int type, code, value; };
static struct ev evs[MAXE];

static double now_s(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return ts.tv_sec + ts.tv_nsec / 1e9;
}

static void emit(int fd, int type, int code, int value)
{
    struct input_event ev;
    memset(&ev, 0, sizeof(ev));
    ev.type = type; ev.code = code; ev.value = value;
    if (write(fd, &ev, sizeof(ev)) < 0)
        perror("write");
}

static void abs_setup(int fd, int code, int min, int max)
{
    struct uinput_abs_setup a;
    memset(&a, 0, sizeof(a));
    a.code = code;
    a.absinfo.minimum = min;
    a.absinfo.maximum = max;
    if (ioctl(fd, UI_ABS_SETUP, &a) < 0)
        perror("UI_ABS_SETUP");
}

static void find_node(char *out, size_t n)
{
    FILE *f = fopen("/proc/bus/input/devices", "r");
    char line[512], name[256] = "";
    if (!f) return;
    while (fgets(line, sizeof(line), f)) {
        if (strstr(line, "N: Name=\"VMM Replay Touchpad\""))
            strcpy(name, "found");
        else if (strstr(line, "H: Handlers=") && name[0]) {
            char *p = strstr(line, "event");
            if (p) {
                int i = 0;
                while (p[i] && p[i] != ' ' && i < 32) i++;
                snprintf(out, n, "/dev/input/%.*s", i, p);
            }
            break;
        }
    }
    fclose(f);
}

int main(int argc, char **argv)
{
    if (argc < 2) { fprintf(stderr, "usage: %s log [speed]\n", argv[0]); return 2; }
    double speed = argc > 2 ? atof(argv[2]) : 1.0;
    FILE *f = fopen(argv[1], "r");
    if (!f) { perror(argv[1]); return 1; }
    int n = 0;
    char line[256];
    while (n < MAXE && fgets(line, sizeof(line), f)) {
        if (line[0] == '#') continue;
        struct ev e;
        if (sscanf(line, "%lf %d %d %d", &e.t, &e.type, &e.code, &e.value) == 4)
            evs[n++] = e;
    }
    fclose(f);
    if (!n) { fprintf(stderr, "no events\n"); return 1; }

    int xmin = 0, xmax = 4654, ymin = 0, ymax = 2730;
    int real = open("/dev/input/event4", O_RDONLY);
    if (real >= 0) {
        struct input_absinfo a;
        if (ioctl(real, EVIOCGABS(ABS_MT_POSITION_X), &a) == 0) {
            xmin = a.minimum; xmax = a.maximum;
        }
        if (ioctl(real, EVIOCGABS(ABS_MT_POSITION_Y), &a) == 0) {
            ymin = a.minimum; ymax = a.maximum;
        }
        close(real);
    }

    int fd = open("/dev/uinput", O_WRONLY | O_NONBLOCK);
    if (fd < 0) { perror("/dev/uinput"); return 1; }

    ioctl(fd, UI_SET_EVBIT, EV_SYN);
    ioctl(fd, UI_SET_EVBIT, EV_KEY);
    ioctl(fd, UI_SET_EVBIT, EV_ABS);
    ioctl(fd, UI_SET_PROPBIT, INPUT_PROP_POINTER);

    /* udev needs BTN_TOOL_FINGER/BTN_TOUCH to classify this as a touchpad. */
    int fixed_keys[] = {
        BTN_LEFT, BTN_TOOL_FINGER, BTN_TOUCH,
        BTN_TOOL_TRIPLETAP, BTN_TOOL_QUADTAP, BTN_TOOL_QUINTTAP,
    };
    for (unsigned i = 0; i < sizeof(fixed_keys) / sizeof(fixed_keys[0]); i++)
        ioctl(fd, UI_SET_KEYBIT, fixed_keys[i]);

    int keys[64], nkeys = 0, absx[64], nabs = 0;
    for (int i = 0; i < n; i++) {
        if (evs[i].type == EV_KEY) {
            int seen = 0;
            for (int j = 0; j < nkeys; j++) if (keys[j] == evs[i].code) seen = 1;
            if (!seen && nkeys < 64) keys[nkeys++] = evs[i].code;
        } else if (evs[i].type == EV_ABS) {
            int seen = 0;
            for (int j = 0; j < nabs; j++) if (absx[j] == evs[i].code) seen = 1;
            if (!seen && nabs < 64) absx[nabs++] = evs[i].code;
        }
    }
    for (int i = 0; i < nkeys; i++) ioctl(fd, UI_SET_KEYBIT, keys[i]);
    for (int i = 0; i < nabs; i++) ioctl(fd, UI_SET_ABSBIT, absx[i]);

    abs_setup(fd, ABS_X, xmin, xmax);
    abs_setup(fd, ABS_Y, ymin, ymax);
    abs_setup(fd, ABS_MT_SLOT, 0, 4);
    abs_setup(fd, ABS_MT_TRACKING_ID, 0, 65535);
    abs_setup(fd, ABS_MT_POSITION_X, xmin, xmax);
    abs_setup(fd, ABS_MT_POSITION_Y, ymin, ymax);
    abs_setup(fd, ABS_MT_TOOL_TYPE, 0, 2);
    abs_setup(fd, ABS_MT_PRESSURE, 0, 255);
    abs_setup(fd, ABS_MT_TOUCH_MAJOR, 0, 255);

    struct uinput_setup us;
    memset(&us, 0, sizeof(us));
    us.id.bustype = BUS_I2C;
    us.id.vendor = 0x04f3;
    us.id.product = 0x311c;
    us.id.version = 1;
    strcpy(us.name, "VMM Replay Touchpad");
    if (ioctl(fd, UI_DEV_SETUP, &us) < 0) { perror("UI_DEV_SETUP"); return 1; }
    if (ioctl(fd, UI_DEV_CREATE) < 0) { perror("UI_DEV_CREATE"); return 1; }

    usleep(300000);
    char node[64] = "";
    find_node(node, sizeof(node));
    printf("%s\n", node[0] ? node : "unknown");
    fflush(stdout);

    /* Let udev/libinput pick up the device before the first contact. */
    usleep(700000);

    const char *trigger = argc > 3 ? argv[3] : NULL;
    for (;;) {
    if (trigger) {
        fprintf(stderr, "waiting for %s\n", trigger);
        while (access(trigger, F_OK) != 0) {
            usleep(50000);
        }
        unlink(trigger);
    }

    double base = evs[0].t;
    double t0 = now_s();
    int slot = 0;
    for (int i = 0; i < n; i++) {
        double due = t0 + (evs[i].t - base) / (speed > 0 ? speed : 1.0);
        double d;
        while ((d = due - now_s()) > 0)
            usleep((useconds_t)(d * 1e6));
        if (evs[i].type == EV_ABS && evs[i].code == ABS_MT_SLOT)
            slot = evs[i].value;
        emit(fd, evs[i].type, evs[i].code, evs[i].value);
        if (evs[i].type == EV_ABS && evs[i].code == ABS_MT_TRACKING_ID) {
            /* Keep the contact "present" for libinput's touchpad state. */
            emit(fd, EV_ABS, ABS_MT_PRESSURE, evs[i].value >= 0 ? 100 : 0);
            emit(fd, EV_ABS, ABS_MT_TOUCH_MAJOR, evs[i].value >= 0 ? 5 : 0);
        }
        (void)slot;
    }

    } /* replay loop: re-arm trigger */
}
