/*
 * reims-embed-shim.c - hold reims-vgpu's SDL window until it is reparented.
 *
 * LD_PRELOAD into QEMU.  Active only when VIRTMGR_HIDE_WINDOW is set.
 * The reims-vgpu library draws into its own SDL X11 toplevel; QEMU's
 * GTK shim never sees it.  This swallows XMapWindow/XMapSubwindows and
 * replays them once the root property _VIRTMGR_GTK_UNLOCK names one of
 * the held windows AND that window is no longer a child of root (i.e.
 * virt-manager has reparented it into the console viewport).  The
 * protocol matches qemu-embed-shim.c so a single unlock drives both.
 *
 * With -display none the only X clients in this process are SDL's, so
 * holding every map is safe; the small helper windows SDL creates are
 * simply replayed together with the GPU window.
 *
 * Build:
 *   cc -O2 -fPIC -shared -o reims-embed-shim.so reims-embed-shim.c \
 *      $(pkg-config --cflags --libs x11) -pthread
 */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <X11/Xlib.h>

#define MAX_HELD 64
#define UNLOCK_ATOM "_VIRTMGR_GTK_UNLOCK"

static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_t reader_tid;
static Window held[MAX_HELD];
static int nheld;
static int unlocked;
static int started;
static int (*real_XMapWindow)(Display *, Window);
static int (*real_XMapSubwindows)(Display *, Window);

/* SDL3 on Linux maps its windows through XCB, not Xlib. */
typedef struct xcb_connection_t xcb_connection_t;
typedef unsigned int xcb_window_t;
typedef struct { unsigned int sequence; } xcb_void_cookie_t;
static xcb_void_cookie_t (*real_xcb_map_window)(xcb_connection_t *, xcb_window_t);
static xcb_void_cookie_t (*real_xcb_map_window_checked)(xcb_connection_t *, xcb_window_t);

static int hiding(void)
{
    return getenv("VIRTMGR_HIDE_WINDOW") != NULL;
}

static void *reader(void *arg)
{
    Display *d = XOpenDisplay(NULL);
    Atom atom;
    Window root;

    (void)arg;
    if (!d)
        return NULL;
    atom = XInternAtom(d, UNLOCK_ATOM, False);
    root = DefaultRootWindow(d);
    for (;;) {
        Atom type;
        int fmt;
        unsigned long n, after;
        unsigned char *p = NULL;
        Window w = 0;
        int matched = 0;

        pthread_mutex_lock(&lock);
        if (unlocked) {
            pthread_mutex_unlock(&lock);
            break;
        }
        pthread_mutex_unlock(&lock);

        if (XGetWindowProperty(d, root, atom, 0, 4, False, AnyPropertyType,
                               &type, &fmt, &n, &after, &p) == Success &&
            p && n > 0) {
            w = *(Window *)p;
            XFree(p);
            pthread_mutex_lock(&lock);
            for (int i = 0; i < nheld; i++) {
                if (w && held[i] == w) {
                    matched = 1;
                    break;
                }
            }
            pthread_mutex_unlock(&lock);
        } else if (p) {
            XFree(p);
        }

        if (matched && w) {
            Window qroot = 0, parent = 0, *kids = NULL;
            unsigned int nkids = 0;

            if (XQueryTree(d, w, &qroot, &parent, &kids, &nkids)) {
                if (kids)
                    XFree(kids);
                if (parent && parent != qroot) {
                    pthread_mutex_lock(&lock);
                    unlocked = 1;
                    pthread_mutex_unlock(&lock);
                    break;
                }
            }
        }
        usleep(50000);
    }

    {
        Window copy[MAX_HELD];
        int n;

        pthread_mutex_lock(&lock);
        n = nheld;
        memcpy(copy, held, (size_t)n * sizeof(*copy));
        pthread_mutex_unlock(&lock);
        if (!real_XMapWindow)
            real_XMapWindow = dlsym(RTLD_NEXT, "XMapWindow");
        fprintf(stderr, "reims-shim: unlock received, replaying %d map(s)\n", n);
        for (int i = 0; i < n; i++) {
            if (real_XMapWindow)
                real_XMapWindow(d, copy[i]);
            XFlush(d);
        }
        XFlush(d);
    }
    return NULL;
}

static int swallow(Display *d, Window w)
{
    int held_now = 0;

    (void)d;
    if (!hiding() || !w)
        return 0;
    pthread_mutex_lock(&lock);
    if (!unlocked) {
        if (!started) {
            started = 1;
            pthread_create(&reader_tid, NULL, reader, NULL);
        }
        if (nheld < MAX_HELD)
            held[nheld++] = w;
        held_now = 1;
    }
    pthread_mutex_unlock(&lock);
    return held_now;
}

int XMapWindow(Display *d, Window w)
{
    if (!real_XMapWindow)
        real_XMapWindow = dlsym(RTLD_NEXT, "XMapWindow");
    if (swallow(d, w)) {
        fprintf(stderr, "reims-shim: swallowed XMapWindow(0x%lx)\n",
                (unsigned long)w);
        return 1;
    }
    return real_XMapWindow(d, w);
}

int XMapSubwindows(Display *d, Window w)
{
    if (!real_XMapSubwindows)
        real_XMapSubwindows = dlsym(RTLD_NEXT, "XMapSubwindows");
    if (swallow(d, w)) {
        fprintf(stderr, "reims-shim: swallowed XMapSubwindows(0x%lx)\n",
                (unsigned long)w);
        return 1;
    }
    return real_XMapSubwindows(d, w);
}

xcb_void_cookie_t xcb_map_window(xcb_connection_t *c, xcb_window_t w)
{
    xcb_void_cookie_t none = {0};
    if (!real_xcb_map_window)
        real_xcb_map_window = dlsym(RTLD_NEXT, "xcb_map_window");
    if (swallow(NULL, (Window)w)) {
        fprintf(stderr, "reims-shim: swallowed xcb_map_window(0x%x)\n", w);
        return none;
    }
    return real_xcb_map_window(c, w);
}

xcb_void_cookie_t xcb_map_window_checked(xcb_connection_t *c, xcb_window_t w)
{
    xcb_void_cookie_t none = {0};
    if (!real_xcb_map_window_checked)
        real_xcb_map_window_checked = dlsym(RTLD_NEXT, "xcb_map_window_checked");
    if (swallow(NULL, (Window)w)) {
        fprintf(stderr, "reims-shim: swallowed xcb_map_window_checked(0x%x)\n", w);
        return none;
    }
    return real_xcb_map_window_checked(c, w);
}
