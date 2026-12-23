<p align="center"><img src="assets/logo.svg" width="140" alt="VMM logo"></p>
<h1 align="center">VMM</h1>

## What is VMM?

VMM is a reproducible source-and-patch build of QEMU, virt-manager and OVMF with hand-curated patches rigorously tested for maximum production stability. One installer produces a relocatable `target/` directory with Windows 11, CachyOS (Linux) and macOS templates under user-session libvirt (`qemu:///session`) — no disks or OS images included.

## Features

<table>
  <tr>
    <td colspan="2"><img src="assets/screenshots/demo_tui.svg" width="100%" alt="Animated VMM Builder TUI walkthrough: pages advance from QEMU through review, then build output floods in line by line with a blinking cursor"><br><b>Installer menu</b>: six-page TUI installer for QEMU, OVMF, virt-manager, host tools, post-install and review, with live dependency checks and a terminal build flood. Runs in any terminal or a bare Linux TTY.</td>
  </tr>
  <tr>
    <td colspan="2"><img src="assets/screenshots/demo_macos.svg" width="100%" alt="Animated macOS demo: four-finger swipe gestures move from Safari to the Music desktop, then the Virtual Machine menu redirects the USB webcam and shows the camera privacy indicator"><br><b>macOS</b>: Reims virtual GPU and Apple trackpad gestures. Four-finger Space swipes move between Safari and the Music desktop, then the Virtual Machine menu's USB hotplug redirects the integrated webcam and lights the camera privacy indicator.</td>
  </tr>
  <tr>
    <td colspan="2"><img src="assets/screenshots/demo_windows.svg" width="100%" alt="Animated Windows 11 demo: the Virtual Machine menu redirects the NVIDIA GPU, trackpad gestures open the app switcher and minimize, and Task Manager zooms into GPU performance"><br><b>Windows 11</b>: VMware SVGA 3D with DXVK, host-driven resolution and SPICE USB channels. The Virtual Machine menu hotplugs the NVIDIA GPU, trackpad gestures drive the app switcher and minimize, and Task Manager zooms into its GPU performance page.</td>
  </tr>
  <tr>
    <td colspan="2"><img src="assets/screenshots/demo_cachyos.svg" width="100%" alt="Animated CachyOS demo: the Send Key menu switches to the VMM Builder TUI while top-bar CPU and RAM meters update"><br><b>CachyOS (Linux)</b>: virtio-vga-gl with Venus and direct GTK scanout. The Send Key menu switches to the VMM Builder TUI while the top-bar CPU and RAM meters update.</td>
  </tr>
  <tr>
    <td colspan="2"><img src="assets/screenshots/dynamic_profile.webp" width="100%" alt="profile.conf with dynamic memory, vCPU and Venus hostmem formulas"><br><b>Dynamic profile</b>: host-derived memory, vCPU and Venus hostmem formulas in <code>profile.conf</code>; blank fields sync back from the live domain.</td>
  </tr>
</table>

## Quick start

You need Linux with KVM, a user session libvirt (`qemu:///session`), and the usual desktop libraries. See [Requirements](#requirements) below.

```sh
git clone https://github.com/808x/VMM.git
cd VMM
./install.sh
```

`./install.sh` opens a menu. Use `A`–`Z` to toggle items and `1`–`6` to move between pages:

- **QEMU / OVMF / virt-manager** — choose what to build and which patches to include. Patches are grouped into `macOS`, `Windows`, `Linux` and `Common` sections.
- **HOST** — on a fresh machine, enable `deps` to install the build and runtime packages. Other optional helpers cover VFIO, XML rendering, libvirt access and IOMMU reports.
- **AFTER** — verification, desktop shortcut, and cleanup helpers.
- **REVIEW** — shows the exact command that will run; press **Enter** to build.

Once the build finishes, start the desktop:

```sh
./target/launch.sh
```

The first launch defines the example domains from their templates and records their UUIDs in `target/profile.conf`. Existing domains are left alone, and their disks are never created for you — attach your own disk images or install media in virt-manager.

Useful things to know:

- Re-running `./install.sh` skips components whose patch/lock stamps have not changed. `VMM_FORCE_BUILD=1` forces a rebuild.
- `./install.sh --target=/some/dir` installs the target elsewhere. `launch.sh` relocates a moved or extracted target automatically; `bin/vmm-relocate` also does it manually. `vmm-define --sync` refreshes the domains.
- Host-global helpers (VFIO rule, sudoers, udev, AppArmor) are installed once. After moving the target, refresh them with `sudo <target>/bin/vmm-host-tools`.
- `./target/launch.sh` normally runs without sudo. On an AppArmor host, a freshly extracted release asks once for the libvirt policy rule (`sudo bin/vmm-host-tools --libvirt-only`).

### Prebuilt release

Published GitHub releases attach the built `target/` contents directly as
`vmm-prebuilt-<tag>-x86_64-linux-gnu.tar.gz`. It is built on Debian 12
(bookworm, glibc 2.36). Extract the archive into a directory and run:

```sh
./launch.sh
```

The launcher refreshes all generated path data for its current location on
every run, so the directory can be renamed or moved freely. On an AppArmor
host it also prompts once for the libvirt policy rule; PCI passthrough users
can run `sudo bin/vmm-host-tools` once for the VFIO helper. The archive
includes the compiled QEMU, virglrenderer, DXVK, Reims, qemu-gtk,
virt-manager and OVMF, but not the source tree or VM disk images. Runtime
desktop packages and a Vulkan ICD still come from your distro.

### Unattended install

Skip the menu by passing every choice on the command line:

```sh
./install.sh --qemu:bin=compile --qemu:patch=vmvga,gtk-egl,spice-gl,usb-trackpad \
             --virtmgr:bin=compile --virtmgr:patch=menu-pciplug,menu-usbplug,menu-macos,gtk-embed,adaptive-paths \
             --ovmf:bin=compile --ovmf:patch=nomessage,nosplash \
             --tool=libvirt,xml,verify,desktop-item
```

Check a selection without changing anything:

```sh
./install.sh --dry-run --qemu:bin=compile --virtmgr:bin=compile --ovmf:bin=compile
./install.sh --list-patches
```

## Using VMM

### Profiles and syncing

`profile.conf` in the target is plain bash: global settings plus one function per VM. Three states control each field:

```bash
vm_windows() {
    NAME="Windows"                 # filled    -> written to the domain
    UUID=""                        # blank     -> read from the domain, written back
    MAC="52:54:00:00:00:01"        # filled    -> kept in sync with the guest NIC
    #DISK="/path/Windows.qcow2"    # commented -> ignored; attach the disk yourself
}
```

Supported fields: `NAME`, `UUID`, `CURRENTMEM`, `MAXIMUMMEM`, `EMULATOR`, `OVMF_CODE`, `OVMF_VARS`, `OVMF_NVRAM`, `NETWORK_TYPE`, `NETWORK`, `MAC` and `DISK`.

Every launch runs `vmm-define --sync` against session libvirt before starting virt-manager. It updates only value nodes (memory, firmware paths, MAC, NIC and disk source), preserving domain identity, devices and custom `qemu:arg` lines. Set `VMM_NO_SYNC=1` to skip the sync.

### Command line

```sh
./install.sh --qemu:bin=compile|skip|link:/path/to/qemu-system-x86_64
./install.sh --qemu:patch=vmvga,gtk-egl,spice-gl,usb-trackpad
./install.sh --ovmf:bin=pull|compile|link|skip
./install.sh --ovmf:code=PATH --ovmf:vars=PATH
./install.sh --virtmgr:bin=compile|skip|link:/usr/bin/virt-manager
./install.sh --tool=deps,vfio,xml,libvirt,iommu,verify,desktop-item,clean-sources
./install.sh --update                 # resolve new upstream locks
```

Patch flags are the names shown by `./install.sh --list-patches`. Dependencies are resolved automatically; flag order does not matter.

## Requirements

- Linux with KVM and the libvirt **session** daemon (`qemu:///session`).
- The Reims virtual GPU (`reims` / `reims-gtk`) additionally requires Linux **7.2 or later** on the host. On older kernels only the Reims device is rejected; the other display paths still work.
- Runtime: Python 3 with PyGObject/Cairo, libvirt, libxml2 and requests, GTK 3, GTK-VNC, GtkSourceView 4, VTE, libosinfo, spice-gtk, X11 or XWayland, and a Vulkan ICD.
- Building: meson, cmake, ninja, a C/C++ compiler, pkg-config, Python 3.12+ (QEMU 11.2), and the GTK/SPICE/virgl/X11 development headers. The GitHub release build uses Debian 12 (glibc 2.36) as its compatibility floor.
- The optional `reims` patch and the common `qemu-gtk` GTK presenter library (used by `gtk-scanout`, `virgl-gtk`, `vmvga-gtk` and `reims-gtk`) build Rust components from source. They need `cargo`/Rust and network access on the first build; set `VMM_REIMS_TARBALL` or `VMM_QEMU_GTK_TARBALL` to use a prebuilt tarball instead. The common presenter is pulled in automatically with any of those direct-scanout patches.
- Compiling OVMF fetches the pinned edk2 snapshot and its build submodules when the QEMU archive does not include them; the bundled prebuilt OVMF option avoids that download.

On Debian and Fedora families, `--tool=deps` (or `deps` on the HOST page) installs the distro packages. Without it, the installer reports what is missing.

For a prebuilt release, install the runtime packages first. On Debian 12 or Ubuntu 24.04+:

```sh
sudo apt install python3 python3-gi python3-gi-cairo python3-cairo \
  python3-libvirt python3-libxml2 python3-requests \
  gir1.2-gtk-3.0 gir1.2-gtk-vnc-2.0 gir1.2-gtksource-4 gir1.2-libosinfo-1.0 \
  gir1.2-libvirt-glib-1.0 gir1.2-spiceclientgtk-3.0 gir1.2-vte-2.91 \
  libgtk-3-0 libspice-client-gtk-3.0-5 libpipewire-0.3-0 libusb-1.0-0 \
  libdrm2 libepoxy0 libgbm1 libvulkan1 libx11-6 libxkbcommon0 libxml2 \
  libvirt-daemon-system libvirt-clients libpixman-1-0 libslirp0 zlib1g \
  passt mesa-vulkan-drivers
```

On Arch Linux:

```sh
sudo pacman -S --needed python python-gobject python-cairo python-requests \
  libvirt-python gtk3 spice-gtk spice libusb usbredir libdrm libepoxy mesa \
  vulkan-icd-loader libx11 libxkbcommon libxml2 libvirt libvirt-glib gtk-vnc \
  libosinfo gtksourceview4 vte3 libcacard dtc pixman zlib libslirp gnutls \
  pipewire libpulse alsa-lib liburing libaio zstd libpng libjpeg-turbo libsasl \
  passt
```

Install the Vulkan ICD for your GPU as well (for example `vulkan-intel`, `vulkan-radeon`, `vulkan-nouveau`, or your vendor's driver).

On Fedora:

```sh
sudo dnf install python3 python3-gobject python3-cairo python3-libvirt \
  python3-libxml2 python3-requests gtk3 spice-gtk spice-server gtk-vnc2 \
  libosinfo osinfo-db libusb1 usbredir libdrm libepoxy mesa-libgbm \
  vulkan-loader libX11 libxkbcommon libxml2 libvirt libvirt-daemon-kvm \
  libvirt-daemon-config-network libvirt-glib gtksourceview4 vte291 pixman zlib \
  libslirp gnutls pipewire-libs pulseaudio-libs alsa-lib liburing libaio \
  libcacard libfdt cyrus-sasl-lib libpng libjpeg-turbo libzstd \
  passt mesa-vulkan-drivers
```

## What's included

<details>
<summary><b>QEMU patches</b></summary>

**macOS**

| Flag | Default | What it does |
| --- | --- | --- |
| `reims` | no | Vulkan-backed PCI GPU for the macOS template. Requires Rust/cargo to build and Linux 7.2+ with `/dev/udmabuf` to run. |
| `reims-gtk` | no | Draws Reims GPU frames directly in the GTK widget without EGL readback. Requires `reims`; turns on `gtk-scanout` automatically. |

**Windows**

| Flag | Default | What it does |
| --- | --- | --- |
| `vmvga` | yes | VMware SVGA 3D with host-side DXVK; required by the Windows template. |
| `vmvga-gtk` | no | Host-driven Windows resolution plus DXVK scanout readback and damage tracking. Requires Rust/cargo; turns on `gtk-scanout` automatically. |

**Linux**

| Flag | Default | What it does |
| --- | --- | --- |
| `virgl-gtk` | no | Presents virtio-vga-gl/Venus blob scanouts directly in the GTK window without EGL readback. Requires Rust/cargo; turns on `gtk-scanout` automatically. |

**Common**

| Flag | Default | What it does |
| --- | --- | --- |
| `gtk-egl` | yes | Keeps the GTK/EGL console stable on focus changes and hidden windows, and clears stuck GL state. |
| `spice-gl` | yes | Keeps SPICE USB redirection, clipboard and guest agent channels working alongside the GTK GL display. |
| `gtk-scanout` | no | Shared GTK Vulkan presenter plumbing for direct scanout and input geometry. Auto-enabled by the direct-scanout options; leave off otherwise. |
| `usb-trackpad` | yes | USB Precision/Apple trackpad via QEMU-HIDKit, with multi-touch gestures, host touchpad input and a visible guest cursor. |
| `usb-kbdremap` | no | QEMU-HIDKit keyboard remap profiles; the macOS profile swaps Ctrl/Cmd and fixes Delete/PrintScreen for the macOS template. |

Flags marked **Default: yes** are pre-selected; optional flags stay off unless you need them. `gtk-scanout` is dependency plumbing and turns on automatically with any direct-scanout option. The direct-scanout options build the shared `qemu-gtk` presenter library from QEMU-GTKKit and require Rust/cargo.

</details>

<details>
<summary><b>virt-manager, OVMF and host tools</b></summary>

**virt-manager patches**

| Flag | Default | What it does |
| --- | --- | --- |
| `menu-pciplug` | yes | Adds Virtual Machine → Redirect PCIe device, with a curated picker that hides boot displays and mounted filesystems. |
| `menu-usbplug` | yes | Adds Virtual Machine → Redirect USB device with a live device cache for webcams, Bluetooth and USB devices. |
| `menu-macos` | yes | Adds macOS shortcuts, including shutdown/restart keys, to the Send Key menu using `usb-kbd` `profile=macos`. |
| `gtk-embed` | yes | Embeds the QEMU GTK window in the virt-manager console and matches the guest video mode to the console size. |
| `adaptive-paths` | yes | Derives virt-manager data paths from the target location so moved or renamed targets keep working. |

**OVMF patches**

| Flag | Default | What it does |
| --- | --- | --- |
| `nomessage` | yes | Shows UEFI (BdsDxe) boot messages only when boot fails. |
| `nosplash` | yes | Replaces the TianoCore splash logo with a blank screen. |

**Host and post-install tools**

| Page | Flag | Default | What it does |
| --- | --- | --- | --- |
| host | `deps` | no | Installs missing build tools and runtime packages with sudo. Enable this on a fresh host. |
| host | `vfio` | no | Installs the session VFIO helper, udev rule and sudoers entry. Only needed for PCI passthrough. |
| host | `xml` | no | Writes `macos.xml`, `cachyos.xml` and `windows.xml` to `target/share/examples`. |
| host | `libvirt` | yes | Fixes AppArmor rules, target ownership and parent traversal so session libvirt can launch the built QEMU. Uses sudo. |
| host | `iommu` | yes | Writes an IOMMU groups and VFIO readiness report to `target/state` for checking passthrough readiness. |
| after | `clean-sources` | yes | Deletes the source cache and build outputs after install; you can rebuild later. |
| after | `verify` | yes | Checks the launcher, QEMU and firmware paths after install. |
| after | `desktop-item` | yes | Adds a VMM entry to the desktop application menu. |
| after | `clean-deps` | no | Removes build-only packages after install with sudo; runtime packages stay installed. |

</details>

<details>
<summary><b>Layout, reproducibility and under-the-hood notes</b></summary>

Source tree:

```text
assets/                 logo and README screenshots
install.sh              orchestration, flags, TUI
tools/build.sh          engines, patch discovery and artifact staging
tools/lib.sh            shared shell helpers
tools/upstreams.conf    pinned upstream URLs and locks
tools/host, tools/after host setup and post-install tools
tests/                  patch-stack verifier
patches/<engine>/       patches plus patch-owned modules; metadata in headers
share/artifacts/        artifact recipes
share/bin/              vmm-qemu, vmm-define, vmm-host-tools, vmm-relocate, vmm-vfio-ctl
share/examples/         profile.conf.in and the three domain templates
share/vendor/           embed shim source; generated presenter and Reims tarballs are built on demand
share/firmware/         OVMF images and the Reims option ROM
src/, build/            upstream checkouts and build caches (created on demand, gitignored)
```

Installed target:

```text
target/
  launch.sh
  profile.conf              local values, synced with the domains
  bin/virt-manager          patched fork
  bin/vmm-qemu              libvirt emulator wrapper
  bin/vmm-define            template renderer and two-way sync
  bin/qemu-system-x86_64    QEMU 11.2.0 + patches
  lib/                      virglrenderer, dxvk-native and the common qemu-gtk presenter
  libexec/                  virgl_render_server, qemu-embed-shim.so
  share/firmware/OVMF/      OVMF CODE/VARS
  share/examples/           rendered domain XML
  state/ run/               UUID state and runtime files
```

- Upstream locks (QEMU 11.2.0, virt-manager v5.1.0, vmvga `d5bb723f…`, hidkit `34542ee…`, gtkkit `20b7ef2…`, virglrenderer `18dbf187…`, dxvk-native v3.2.1, reims `3731afd9…`) live in `tools/upstreams.conf`; the generic `qemu-gtk` presenter artifact builds from QEMU-GTKKit's presenter overlay plus the reusable presenter crates in that pinned reims tree.
- Patch and tool metadata lives in leading `VMM_*` headers (`VMM_PAGE`, `VMM_FLAG`, `VMM_NAME`, `VMM_DESC`, optional `VMM_SECTION`, `VMM_DEPS`, `VMM_TICK`, `VMM_SUDO`, `VMM_POST`, `VMM_SOURCE`, `VMM_MODULES`, `VMM_INSTALL`, `VMM_VAR`, `VMM_PHASE`, `VMM_ARGS`). Adding a file updates the menu and CLI without editing the orchestrator.
- `NNNN-name` files are read in `LC_ALL=C` order; that is also application order. Patch/tool stamps hash content, not flag names.
- `tests/0001-verify-patches.py archive/build/downloads/qemu-11.2.0.tar.xz` replays the QEMU patch stack against a pristine tarball and reports conflicts. It reads `VMM_SOURCE` checkouts from `src/<name>` (override with `VMM_<NAME>_SRC`, e.g. `VMM_HIDKIT_SRC` or `VMM_GTKKIT_SRC`). The trackpad capture/analyze/replay harness lives in [QEMU-HIDKit](https://github.com/808x/QEMU-HIDKit) under numbered `tests/` scripts (`0001-record-touchpad.py`, `0002-analyze-touchpad.py`, `0003-replay-touchpad.c`, `0004-replay-guest.py`).

</details>

## Notes and limitations

- The Reims virtual GPU requires Linux 7.2 or later on the host (`/dev/udmabuf` access is also needed). On older kernels QEMU rejects only the Reims device; vmvga, virgl, the common GTK presenter and the other VMs are unaffected.
- Windows guest audio uses emulated Intel HDA and can crackle under heavy host CPU load; passing through a USB audio device is the reliable workaround.
- Trackpad gestures require session libvirt. System-mode libvirt gives QEMU a private `/dev`, so the evdev trackpad is unavailable there. The evdev reader is built into the bundled QEMU binary; no external evdev helper or `libevdev` package is required, only read access to the host's `/dev/input/eventX` touchpad node.
- The macOS template keeps `Recovery.img` attached as an auxiliary SATA disk; the recovery volume may appear mounted in macOS, but removing it can leave the VM stuck at the Apple boot logo.
- No Apple firmware, kernel extensions, shared caches, ROMs or macOS images are included; bring your own install media.

## License

VMM is free software under the [GNU GPL v2 or later](LICENSE). Third-party components keep their own licenses.

## Credits

- **[QEMU](https://www.qemu.org/)** — GPL-2.0-or-later. Emulator and OVMF/edk2 source snapshot.
- **[virt-manager](https://virt-manager.org/)** — GPL-2.0-or-later. Base of the patched fork.
- **[qemus/qemu-vmvga](https://github.com/qemus/qemu-vmvga)** — VMware SVGA 3D overlay and vmport extensions.
- **[808x/QEMU-HIDKit](https://github.com/808x/QEMU-HIDKit)** — precision/Apple USB trackpad and macOS keyboard remapping profiles for QEMU.
- **[808x/QEMU-GTKKit](https://github.com/808x/QEMU-GTKKit)** — GTK scanout and Vulkan presenter overlay for QEMU.
- **[doitsujin/dxvk](https://github.com/doitsujin/dxvk)** — zlib/libpng license. dxvk-native libraries for the vmvga D3D path.
- **[virgl/virglrenderer](https://gitlab.freedesktop.org/virgl/virglrenderer)** — MIT. Venus/virgl support for the CachyOS GL console.
- **[steelbrain/reims-vgpu](https://github.com/steelbrain/reims-vgpu)** — Reims virtual GPU, option ROM sources and the reusable Vulkan presenter crates used by the common `qemu-gtk` library.
- **EDK II / OVMF** — BSD-2-Clause-Patent. Firmware images and silent-boot patches.

The Windows demo also shows [808x/portable-apps](https://github.com/808x/portable-apps), a separate project for self-contained app packages and sandbox integration.

VMM is an independent project and is not affiliated with QEMU, virt-manager, Red Hat or the dxvk authors.

## Notices

This project contains original host-side emulation code for QEMU.

The Apple trackpad report layouts used here were derived from public,
independently developed Linux kernel drivers:

- `drivers/hid/hid-magicmouse.c` (GPL-2.0)
- `drivers/input/mouse/bcm5974.c` (GPL-2.0)
- `drivers/input/keyboard/applespi.c` (GPL-2.0)
- Asahi Linux kernel trackpad transport (`applespi` HID, bcm5974-family
  finger records) (GPL-2.0)
- VoodooInput simulator device (GPL-2.0, acidanthera)

Those drivers are used as protocol references. The QEMU implementation is
original host-side code; it is not copied from Apple's binaries or from the
Linux drivers.

No Apple binary, kernel extension, dyld shared cache, ROM, or macOS image is
included in this repository or its releases. Local analysis artifacts are
kept outside the repository.

This notice is informational, not legal advice.
