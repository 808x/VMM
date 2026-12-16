#ifndef VMM_GTK_H
#define VMM_GTK_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/*
 * Generic Vulkan presenter for QEMU GTK scanouts.
 *
 * All functions must be called from the QEMU main/UI thread except the
 * frame-presentation work, which runs on the presenter's own render thread.
 * `xdisplay` is an Xlib Display* and `xid` the X11 window id of the GTK
 * drawing area. Pixel rows are BGRA8, `stride` bytes apart, starting `offset`
 * bytes into the mapped dma-buf.
 */

/* Takes ownership of `fd` on success or failure. Returns 0 on success. */
uint32_t vmm_gtk_dmabuf_install(int fd, void *xdisplay, uint64_t xid,
                                uint32_t width, uint32_t height,
                                uint32_t stride, uint32_t offset);

/* Swap the backing dma-buf pages without remaking the presenter. Takes
 * ownership of `fd`. Returns 0 on success, nonzero if no presenter is
 * installed or the mapping/presenter was refused. */
uint32_t vmm_gtk_dmabuf_update(int fd, uint32_t width, uint32_t height,
                               uint32_t stride, uint32_t offset);

/* Wake the presenter for a guest frame. */
void vmm_gtk_dmabuf_present(void);

/* Resize the presenter's drawable to match the GTK widget. */
void vmm_gtk_dmabuf_resize(uint32_t width, uint32_t height);

/* Drop the presenter and its mapping. */
void vmm_gtk_dmabuf_release(void);

#ifdef __cplusplus
}
#endif

#endif /* VMM_GTK_H */
