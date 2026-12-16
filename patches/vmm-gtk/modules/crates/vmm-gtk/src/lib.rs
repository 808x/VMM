#![allow(missing_docs)]

//! Generic Vulkan GTK dma-buf presenter for QEMU scanouts.
//!
//! This crate is the standalone common presenter behind QEMU's `gtk-present`
//! patch. It maps an external dma-buf scanout, imports its pages as a no-copy
//! Vulkan buffer through the reusable presenter crates, and presents frames
//! directly into an Xlib GTK window through a Vulkan swapchain.
//!
//! The reused crates provide the generic Vulkan and graphics primitives
//! (`reims-vgpu-vulkan` and `reims-vgpu-graphics`); no device code is linked
//! or referenced here.

use std::ffi::{c_int, c_void};
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Condvar, Mutex, OnceLock};
use std::time::Duration;

use ash::vk;
use reims_vgpu_graphics::region::Region;
use reims_vgpu_graphics::Scanout;
use reims_vgpu_vulkan::core::host::HostPtr;
use reims_vgpu_vulkan::core::platform::blit::{BlitCmd, BlitEncoder as _};
use reims_vgpu_vulkan::core::platform::command::{CommandBuffer as _, CommandQueue as _};
use reims_vgpu_vulkan::core::platform::descriptor::RenderPassDescriptor as _;
use reims_vgpu_vulkan::core::platform::device::GpuDevice as _;
use reims_vgpu_vulkan::core::platform::render::{RenderCmd, RenderEncoder as _};
use reims_vgpu_vulkan::core::platform::resource::Texture as _;
use reims_vgpu_vulkan::core::platform::types::{ClearColor, MtlOrigin, MtlSize};
use reims_vgpu_vulkan::core::platform::values::ColorAttachmentSet;
use reims_vgpu_vulkan::core::platform::{Handle as _, HostRange, Platform};
use reims_vgpu_vulkan::core::raise::{OnFault, refusals};
use reims_vgpu_vulkan::core::rt::{Held, Hold, Pool, enter_ours};
use reims_vgpu_vulkan::rt_platform::swapchain::RtSwapchain;
use reims_vgpu_vulkan::swapchain::Acquired;
use reims_vgpu_vulkan::RtPlatform;

const RETRY: Duration = Duration::from_millis(8);
const RENEWALS: u32 = 3;
const PROT_READ: c_int = 1;
const PROT_WRITE: c_int = 2;
const MAP_SHARED: c_int = 1;
const LOAD_ACTION_CLEAR: u64 = 2;
const STORE_ACTION_STORE: u64 = 1;

type RtDevice = <RtPlatform as Platform>::Device;
type RtQueue = <RtPlatform as Platform>::CommandQueue;
type RtCommandBuffer = <RtPlatform as Platform>::CommandBuffer;
type RtBuffer = <RtPlatform as Platform>::Buffer;
type RtTexture = <RtPlatform as Platform>::Texture;

fn no_catch<T>(r: Result<T, reims_vgpu_vulkan::core::raise::Raise>) -> T {
    r.unwrap_or_else(|raised| raised.fatal())
}

fn entry_run<T>(body: impl for<'u> FnOnce(Hold<'u>) -> T) -> T {
    let Some(_step) = reims_vgpu_vulkan::exit_gate::step() else {
        reims_vgpu_vulkan::exit_gate::stay()
    };
    let _ours = enter_ours();
    let pool = Pool::here();
    let held = Held::new();
    let r = body(Hold::of(&held));
    drop(held);
    drop(pool);
    r
}

/// The dma-buf mapping kept alive until the GPU has released its import.
struct Mapping {
    ptr: *mut u8,
    len: usize,
}

// SAFETY: the mapping is process-wide shared memory; no thread owns or mutates it here.
unsafe impl Send for Mapping {}
unsafe impl Sync for Mapping {}

impl Drop for Mapping {
    fn drop(&mut self) {
        // SAFETY: `ptr`/`len` are the successful mmap from `map_fd`.
        unsafe { libc::munmap(self.ptr.cast(), self.len) };
    }
}

fn map_fd(fd: &OwnedFd, width: u32, height: u32, stride: u32) -> Result<Arc<Mapping>, u32> {
    let raw = fd.as_raw_fd();
    let len = std::fs::metadata(format!("/proc/self/fd/{raw}"))
        .map(|m| m.len() as usize)
        .unwrap_or_else(|_| stride as usize * height as usize);
    if len == 0 {
        return Err(2);
    }
    // A host-pointer import needs a writable, coherent mapping even though the
    // guest only writes to its own side of the dma-buf.
    // SAFETY: mmap maps `len` bytes of the open fd with no fixed address.
    let ptr = unsafe {
        libc::mmap(
            std::ptr::null_mut(),
            len,
            PROT_READ | PROT_WRITE,
            MAP_SHARED,
            raw,
            0,
        )
    };
    if ptr == libc::MAP_FAILED {
        return Err(3);
    }
    let _ = (width, height);
    Ok(Arc::new(Mapping {
        ptr: ptr.cast::<u8>(),
        len,
    }))
}

struct ScanoutImport {
    start: u64,
    length: u64,
    buffer: Option<RtBuffer>,
}

/// Minimal scanout draw over a single externally supplied dma-buf region.
struct MiniScanoutSink {
    platform: Arc<RtPlatform>,
    device: RtDevice,
    queue: RtQueue,
    region: Mutex<Arc<Region>>,
    page: u64,
    import: Mutex<Option<ScanoutImport>>,
    scanout: Mutex<Option<Scanout>>,
}

impl MiniScanoutSink {
    fn new(platform: Arc<RtPlatform>, region: Arc<Region>, scanout: Scanout) -> Option<Arc<Self>> {
        let device = platform.system_default_device()?;
        let queue = device.new_command_queue_unshared()?;
        // SAFETY: sysconf is a read-only query; page size is always positive.
        let page = unsafe { libc::sysconf(libc::_SC_PAGESIZE) };
        let page = u64::try_from(page).ok().filter(|p| *p > 0).unwrap_or(4096);
        Some(Arc::new(Self {
            platform,
            device,
            queue,
            region: Mutex::new(region),
            page,
            import: Mutex::new(None),
            scanout: Mutex::new(Some(scanout)),
        }))
    }

    fn set_scanout(&self, region: Arc<Region>, scanout: Scanout) {
        *self.lock_region() = region;
        *self.lock_import() = None;
        *self.lock_scanout() = Some(scanout);
    }

    fn lock_region(&self) -> std::sync::MutexGuard<'_, Arc<Region>> {
        self.region.lock().unwrap_or_else(|e| e.into_inner())
    }

    fn lock_import(&self) -> std::sync::MutexGuard<'_, Option<ScanoutImport>> {
        self.import.lock().unwrap_or_else(|e| e.into_inner())
    }

    fn lock_scanout(&self) -> std::sync::MutexGuard<'_, Option<Scanout>> {
        self.scanout.lock().unwrap_or_else(|e| e.into_inner())
    }

    fn scanout_buffer(&self, scanout: &Scanout) -> Option<(RtBuffer, u64)> {
        let size = self.lock_region().size();
        let first = scanout.offset.min(size);
        let end = scanout
            .offset
            .saturating_add(u64::from(scanout.stride) * u64::from(scanout.height));
        let start = first & !(self.page - 1);
        let length = end
            .checked_next_multiple_of(self.page)
            .unwrap_or(u64::MAX)
            .min(size)
            .saturating_sub(start);
        let mut import = self.lock_import();
        if !import
            .as_ref()
            .is_some_and(|i| (i.start, i.length) == (start, length))
        {
            *import = Some(ScanoutImport {
                start,
                length,
                buffer: self.import_pages(start, length),
            });
        }
        let buffer = import.as_ref()?.buffer.as_ref()?.clone_ref();
        Some((buffer, first - start))
    }

    fn import_pages(&self, start: u64, length: u64) -> Option<RtBuffer> {
        if length == 0 {
            return None;
        }
        let region = Arc::clone(&self.lock_region());
        let keep = Arc::clone(&region);
        // SAFETY: the pages lie inside the region, which is mapped from its
        // making until its last reference goes, and the deallocator holds one
        // until the platform runs it after the buffer goes.
        let bytes = unsafe {
            HostRange::new(
                HostPtr::from_ptr(region.base().add(start as usize)),
                length,
            )
        };
        let buffer = no_catch(self.device.new_buffer_over_host_memory(
            OnFault::Die,
            bytes,
            0,
            Some(Box::new(move || drop(keep))),
        ));
        buffer
    }

    fn clear(&self, command_buffer: &RtCommandBuffer, texture: &RtTexture) {
        let pass = <RtPlatform as Platform>::render_pass_descriptor(&self.platform);
        let set = ColorAttachmentSet::<RtPlatform> {
            texture: Some(Some(texture)),
            load_action: Some(LOAD_ACTION_CLEAR),
            store_action: Some(STORE_ACTION_STORE),
            clear_color: Some(ClearColor {
                red: 0.0,
                green: 0.0,
                blue: 0.0,
                alpha: 1.0,
            }),
            ..ColorAttachmentSet::default()
        };
        no_catch(pass.set_color_attachment(OnFault::Die, 0, &set));
        if let Some(encoder) = no_catch(command_buffer.render_encoder(OnFault::Die, &pass)) {
            no_catch(encoder.encode(OnFault::Die, RenderCmd::EndEncoding));
        }
    }

    fn encode_scanout(&self, texture: &RtTexture) -> Option<RtCommandBuffer> {
        let scanout = (*self.lock_scanout())?;
        let (buffer, source_offset) = self.scanout_buffer(&scanout)?;
        let command_buffer = no_catch(self.queue.command_buffer(OnFault::Die))?;
        let (texture_width, texture_height) = (texture.width(), texture.height());
        let width = u64::from(scanout.width).min(texture_width);
        let height = u64::from(scanout.height).min(texture_height);
        if width != texture_width || height != texture_height {
            self.clear(&command_buffer, texture);
        }
        if width > 0 && height > 0 {
            if let Some(blit) = no_catch(command_buffer.blit_encoder(OnFault::Die)) {
                let stride = u64::from(scanout.stride);
                no_catch(blit.encode(
                    OnFault::Die,
                    BlitCmd::CopyBufferToTexture {
                        source_buffer: &buffer,
                        source_offset,
                        source_bytes_per_row: stride,
                        source_bytes_per_image: stride * height,
                        source_size: MtlSize::new(width, height, 1),
                        destination_texture: texture,
                        destination_slice: 0,
                        destination_level: 0,
                        destination_origin: MtlOrigin::new(0, 0, 0),
                    },
                ));
                no_catch(blit.encode(OnFault::Die, BlitCmd::EndEncoding));
            }
        }
        Some(command_buffer)
    }
}

struct GtkTarget {
    xdisplay: usize,
    xid: u64,
}

impl GtkTarget {
    fn create_surface(
        &self,
        get_instance_proc_addr: vk::PFN_vkGetInstanceProcAddr,
        instance: vk::Instance,
    ) -> Option<vk::SurfaceKHR> {
        let addr = unsafe { get_instance_proc_addr(instance, c"vkCreateXlibSurfaceKHR".as_ptr()) };
        let create: vk::PFN_vkCreateXlibSurfaceKHR = unsafe { std::mem::transmute(addr?) };
        let info = vk::XlibSurfaceCreateInfoKHR::default()
            .window(self.xid)
            .dpy(self.xdisplay as *mut vk::Display);
        let mut surface = vk::SurfaceKHR::null();
        let res = unsafe { create(instance, &info, std::ptr::null(), &mut surface) };
        (res == vk::Result::SUCCESS).then_some(surface)
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Drawn {
    Presented,
    Nothing,
    Retry,
    Ended,
    Lost,
}

struct PresenterState {
    sink: Arc<MiniScanoutSink>,
    swapchain: RtSwapchain,
}

impl PresenterState {
    fn draw(&mut self, drawable: (u64, u64)) -> Drawn {
        entry_run(|_| {
            let frame = match self.swapchain.acquire(drawable) {
                Acquired::Image(frame) => frame,
                Acquired::Retry => return Drawn::Retry,
                Acquired::Failed => return Drawn::Ended,
                Acquired::Lost => return Drawn::Lost,
            };
            let Some(texture) = self.swapchain.texture(frame) else {
                return Drawn::Nothing;
            };
            let committed = match refusals::refusing(|| {
                let command_buffer = self.sink.encode_scanout(texture)?;
                if !self.swapchain.encode_ready(frame, &command_buffer) {
                    return None;
                }
                no_catch(command_buffer.commit(OnFault::Die));
                Some(command_buffer)
            }) {
                Ok(committed) => committed,
                Err(refusal) => {
                    log::warn!(target: "vmm_gtk", "a frame was refused: {refusal}");
                    None
                }
            };
            let Some(command_buffer) = committed else {
                return Drawn::Nothing;
            };
            if self.swapchain.present(frame, &command_buffer) {
                Drawn::Presented
            } else {
                Drawn::Nothing
            }
        })
    }
}

fn presenter_for(sink: &Arc<MiniScanoutSink>, target: &GtkTarget) -> Option<PresenterState> {
    if sink.device.is_lost() {
        log::warn!(target: "vmm_gtk", "no swapchain: the Vulkan device is lost");
        return None;
    }
    let made = entry_run(|_| unsafe {
        RtSwapchain::over(&sink.device, |get_instance_proc_addr, instance| {
            target.create_surface(get_instance_proc_addr, instance)
        })
    });
    match made {
        Ok(swapchain) => Some(PresenterState {
            sink: Arc::clone(sink),
            swapchain,
        }),
        Err(refused) => {
            log::warn!(target: "vmm_gtk", "no swapchain ({refused})");
            None
        }
    }
}

struct FrameSignal {
    pending: Mutex<bool>,
    cond: Condvar,
    ending: AtomicBool,
}

impl FrameSignal {
    fn wake(&self) {
        *self.pending.lock().unwrap_or_else(|e| e.into_inner()) = true;
        self.cond.notify_one();
    }
}

#[derive(Clone, Copy)]
struct DrawableSize {
    width: u16,
    height: u16,
}

struct GtkSurfaceScreen {
    drawable: Mutex<DrawableSize>,
    sink: Arc<MiniScanoutSink>,
    target: GtkTarget,
    frame: Arc<FrameSignal>,
}

impl GtkSurfaceScreen {
    fn new(
        platform: Arc<RtPlatform>,
        region: Arc<Region>,
        scanout: Scanout,
        xdisplay: *mut c_void,
        xid: u64,
        width: u16,
        height: u16,
    ) -> Result<Arc<Self>, String> {
        let sink = MiniScanoutSink::new(platform, region, scanout)
            .ok_or("the platform has no scanout sink")?;
        let screen = Arc::new(Self {
            drawable: Mutex::new(DrawableSize { width, height }),
            sink,
            target: GtkTarget {
                xdisplay: xdisplay as usize,
                xid,
            },
            frame: Arc::new(FrameSignal {
                pending: Mutex::new(false),
                cond: Condvar::new(),
                ending: AtomicBool::new(false),
            }),
        });
        screen.start_render_thread();
        Ok(screen)
    }

    fn start_render_thread(self: &Arc<Self>) {
        let weak = Arc::downgrade(self);
        let frame = Arc::clone(&self.frame);
        let spawned = std::thread::Builder::new()
            .name("vmm-gtk.present".to_owned())
            .stack_size(8 << 20)
            .spawn(move || {
                let mut presenter: Option<PresenterState> = None;
                let mut ended = false;
                let mut renewals = 0u32;
                loop {
                    {
                        let mut pending = frame.pending.lock().unwrap_or_else(|e| e.into_inner());
                        while !*pending && !frame.ending.load(Ordering::Acquire) {
                            pending =
                                frame.cond.wait(pending).unwrap_or_else(|e| e.into_inner());
                        }
                        if frame.ending.load(Ordering::Acquire) {
                            return;
                        }
                        *pending = false;
                    }
                    loop {
                        let Some(screen) = weak.upgrade() else {
                            return;
                        };
                        let drawable = {
                            let d = screen.drawable.lock().unwrap_or_else(|e| e.into_inner());
                            (u64::from(d.width), u64::from(d.height))
                        };
                        if drawable.0 == 0 || drawable.1 == 0 {
                            break;
                        }
                        if presenter.is_none() && !ended {
                            presenter = presenter_for(&screen.sink, &screen.target);
                            if presenter.is_none() {
                                ended = true;
                            }
                        }
                        let Some(p) = presenter.as_mut() else {
                            break;
                        };
                        let drawn = p.draw(drawable);
                        if drawn == Drawn::Lost {
                            ended = true;
                            break;
                        }
                        if drawn == Drawn::Ended {
                            presenter = None;
                            renewals = renewals.saturating_add(1);
                            if renewals > RENEWALS {
                                log::warn!(
                                    target: "vmm_gtk",
                                    "the presenter ended {RENEWALS} times in a row"
                                );
                                ended = true;
                                break;
                            }
                        }
                        if drawn == Drawn::Presented {
                            renewals = 0;
                        }
                        if drawn != Drawn::Retry {
                            break;
                        }
                        drop(screen);
                        if frame.ending.load(Ordering::Acquire) {
                            return;
                        }
                        std::thread::sleep(RETRY);
                        if frame.ending.load(Ordering::Acquire) || weak.strong_count() == 0 {
                            return;
                        }
                    }
                }
            });
        if spawned.is_err() {
            log::warn!(target: "vmm_gtk", "no GTK present thread");
        }
    }

    fn update(&self, region: Arc<Region>, scanout: Scanout) {
        self.sink.set_scanout(region, scanout);
        self.frame.wake();
    }

    fn present(&self) {
        self.frame.wake();
    }

    fn resize(&self, width: u16, height: u16) {
        let mut drawable = self.drawable.lock().unwrap_or_else(|e| e.into_inner());
        if drawable.width == width && drawable.height == height {
            return;
        }
        drawable.width = width;
        drawable.height = height;
        drop(drawable);
        self.frame.wake();
    }
}

impl Drop for GtkSurfaceScreen {
    fn drop(&mut self) {
        self.frame.ending.store(true, Ordering::Release);
        self.frame.cond.notify_one();
    }
}

struct Installed {
    screen: Arc<GtkSurfaceScreen>,
    _region: Arc<Region>,
    _mapping: Arc<Mapping>,
}

static SLOT: OnceLock<Mutex<Option<Installed>>> = OnceLock::new();

fn slot() -> &'static Mutex<Option<Installed>> {
    SLOT.get_or_init(|| Mutex::new(None))
}

fn lock_slot() -> std::sync::MutexGuard<'static, Option<Installed>> {
    slot().lock().unwrap_or_else(|e| e.into_inner())
}

pub fn install(
    fd: c_int,
    xdisplay: *mut c_void,
    xid: u64,
    width: u32,
    height: u32,
    stride: u32,
    offset: u32,
) -> u32 {
    entry_run(|_| {
        if fd < 0 || xdisplay.is_null() || xid == 0 || width == 0 || height == 0 || stride == 0 {
            if fd >= 0 {
                // SAFETY: we own `fd` once handed to us and must close it on refusal.
                drop(unsafe { OwnedFd::from_raw_fd(fd) });
            }
            return 1;
        }
        let Ok(width16) = u16::try_from(width) else {
            // SAFETY: we own `fd` once handed to us and must close it on refusal.
            drop(unsafe { OwnedFd::from_raw_fd(fd) });
            return 1;
        };
        let Ok(height16) = u16::try_from(height) else {
            // SAFETY: we own `fd` once handed to us and must close it on refusal.
            drop(unsafe { OwnedFd::from_raw_fd(fd) });
            return 1;
        };

        // SAFETY: `fd` is a valid descriptor handed over by the host.
        let fd = unsafe { OwnedFd::from_raw_fd(fd) };
        let mapping = match map_fd(&fd, width, height, stride) {
            Ok(m) => m,
            Err(code) => return code,
        };
        // SAFETY: `ptr` is page-aligned and `len` bytes are mapped readable and
        // writable; `mapping` frees them after the region's last use.
        let region = match unsafe {
            Region::over(mapping.ptr, mapping.len, Box::new(Arc::clone(&mapping)))
        } {
            Some(region) => Arc::new(region),
            None => return 4,
        };
        let platform = Arc::new(RtPlatform::new());
        let scanout = Scanout {
            width,
            height,
            stride,
            offset: u64::from(offset),
        };
        let screen = match GtkSurfaceScreen::new(
            platform,
            Arc::clone(&region),
            scanout,
            xdisplay,
            xid,
            width16,
            height16,
        ) {
            Ok(screen) => screen,
            Err(e) => {
                log::error!(target: "vmm_gtk", "no GTK dma-buf surface: {e}");
                return 5;
            }
        };
        *lock_slot() = Some(Installed {
            screen,
            _region: region,
            _mapping: mapping,
        });
        0
    })
}

pub fn update(fd: c_int, width: u32, height: u32, stride: u32, offset: u32) -> u32 {
    entry_run(|_| {
        if fd < 0 || width == 0 || height == 0 || stride == 0 {
            if fd >= 0 {
                // SAFETY: we own `fd` once handed to us and must close it on refusal.
                drop(unsafe { OwnedFd::from_raw_fd(fd) });
            }
            return 1;
        }
        if u16::try_from(width).is_err() || u16::try_from(height).is_err() {
            // SAFETY: we own `fd` once handed to us and must close it on refusal.
            drop(unsafe { OwnedFd::from_raw_fd(fd) });
            return 1;
        }
        // SAFETY: `fd` is a valid descriptor handed over by the host.
        let fd = unsafe { OwnedFd::from_raw_fd(fd) };
        let mapping = match map_fd(&fd, width, height, stride) {
            Ok(m) => m,
            Err(code) => return code,
        };
        let Some(region) = (unsafe {
            Region::over(mapping.ptr, mapping.len, Box::new(Arc::clone(&mapping)))
        }) else {
            return 4;
        };
        let region = Arc::new(region);
        let scanout = Scanout {
            width,
            height,
            stride,
            offset: u64::from(offset),
        };
        let mut slot = lock_slot();
        let Some(installed) = slot.as_mut() else {
            return 6;
        };
        installed.screen.update(Arc::clone(&region), scanout);
        installed._region = region;
        installed._mapping = mapping;
        0
    })
}

pub fn present() {
    entry_run(|_| {
        if let Some(installed) = lock_slot().as_ref() {
            installed.screen.present();
        }
    });
}

pub fn resize(width: u32, height: u32) {
    let (Ok(width), Ok(height)) = (u16::try_from(width), u16::try_from(height)) else {
        return;
    };
    entry_run(|_| {
        if let Some(installed) = lock_slot().as_ref() {
            installed.screen.resize(width, height);
        }
    });
}

pub fn release() {
    entry_run(|_| {
        let taken = lock_slot().take();
        drop(taken);
    });
}

#[unsafe(no_mangle)]
pub extern "C" fn vmm_gtk_dmabuf_install(
    fd: c_int,
    xdisplay: *mut c_void,
    xid: u64,
    width: u32,
    height: u32,
    stride: u32,
    offset: u32,
) -> u32 {
    install(fd, xdisplay, xid, width, height, stride, offset)
}

#[unsafe(no_mangle)]
pub extern "C" fn vmm_gtk_dmabuf_update(
    fd: c_int,
    width: u32,
    height: u32,
    stride: u32,
    offset: u32,
) -> u32 {
    update(fd, width, height, stride, offset)
}

#[unsafe(no_mangle)]
pub extern "C" fn vmm_gtk_dmabuf_present() {
    present();
}

#[unsafe(no_mangle)]
pub extern "C" fn vmm_gtk_dmabuf_resize(width: u32, height: u32) {
    resize(width, height);
}

#[unsafe(no_mangle)]
pub extern "C" fn vmm_gtk_dmabuf_release() {
    release();
}


