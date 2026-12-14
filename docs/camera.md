# The camera

A client laptop has a camera in the lid, and on the Intel machines this distribution
targets the kernel already knows how to talk to it: the sensor, the MIPI receiver, the
image processing unit's capture nodes and the media controller graph are all there. What
is missing is one device node — and, unusually, it is missing for a reason that has a
commit, a filed bug and a fix. This page records what the machine reports, why the colour
camera has no node while the sensor's own driver is fine, the two ways to get it back, and
what works in the meantime.

## What the machine reports

On the machine this was written on — a Dell Precision 5690, Core Ultra / Meteor Lake,
Intel IPU6-v4 (`IPU6-v4[7d19] hardware version 6`), two MIPI sensors behind the Intel
Vision Sensing Controller — the kernel bring-up is complete:

```console
$ journalctl -kb | grep 'intel-ipu6.*sensor'
intel-ipu6 0000:00:05.0: Found supported sensor HIMX1092:00
intel-ipu6 0000:00:05.0: Found supported sensor OVTI02E1:00
intel-ipu6 0000:00:05.0: Connected 2 cameras
$ media-ctl -d /dev/media0 -p | sed -n '/ov02e10/,+3p'
- entity 368: ov02e10 3-0010 (1 pad, 1 link, 0 routes)
              type V4L2 subdev subtype Sensor flags 0
	pad0: SOURCE
		-> "Intel IVSC CSI":0 [ENABLED,IMMUTABLE]
```

Two cameras, and only one driver between them:

| sensor | ACPI | what it is | driver bound |
| --- | --- | --- | --- |
| `OVTI02E1:00` | `i2c-3` @ 0x10 | OmniVision OV02E10, the **colour** webcam | `ov02e10`, in-tree |
| `HIMX1092:00` | `i2c-4` | Himax HM1092, the **IR** camera | **none** — there is no `hm1092` module in this kernel, and nothing in `modules.alias` matches `acpi:HIMX1092` |

The IR sensor is otherwise well catered for: it is the same IVSC → IPU6 path on its own
CSI port, and its illuminator is already a normal LED class device,
`/sys/class/leds/HIMX1092_00::ir_flood_led`, made by `int3472-discrete`. Only the sensor
driver is absent — it is a patch series upstream (`[PATCH v8] media: Add Himax HM1092
mono NIR sensor driver`), not merged.

Now read the entity block above for the line that is **not** in it. Every other entity in
the graph carries a `device node name` line — `Intel IPU6 CSI2 0` is `/dev/v4l-subdev0`,
and so on through `Intel IVSC CSI` at `/dev/v4l-subdev6` — and the colour sensor, whose
driver did bind, does not. `/sys/class/video4linux` holds 55 nodes: the 48 ISYS captures
plus those seven subdevices, and none for OV02E10.

The consequences are visible from userspace. `VIDIOC_STREAMON` on the capture node the
sensor feeds (`/dev/video32`, linked from `Intel IVSC CSI` pad 1) answers `ENOLINK` —
"Link has been severed" — and that pad still sits at its power-on format, `Y8_1X8 1x1`,
because nothing can reach the sensor behind it. `/dev/video0…47` exist and are readable by
a desktop user, but they carry raw Bayer only: there is no ISP behind them in this kernel,
and no way to set the sensor's own controls.

## Why the colour camera has no node

`media: ipu-bridge: Add Himax HM1092 IR sensor` — mainline **`4fdb0342f05e`**, released in
Linux 7.3. It gives the IR sensor a software fwnode graph entry, so the IPU6 driver puts
its endpoint in the async notifier. It landed **before** any driver for that sensor.

An async notifier completes when every endpoint it holds has been bound. On a machine with
the IR sensor and no `hm1092` driver, that never happens: `isys_notifier_complete()` never
runs, `v4l2_device_register_subdev_nodes()` never runs, and **no subdev node is created —
including the colour sensor's**, even though `ov02e10` bound and its entity is in the
graph. One unbound sensor, both cameras unusable.

This machine is exactly that state: `Connected 2 cameras`, `i2c-HIMX1092:00` with no
`driver` symlink and a `waiting_for_supplier` attribute, entity 368 for `ov02e10` with no
`device node name`, and `STREAMON` answering `ENOLINK`.

It is not a local misconfiguration, and it is not only this machine:

- `[BUG] media: ipu-bridge: HIMX1092 entry prevents IPU6 RGB camera from working when no
  HM1092 driver binds (Dell Precision 5680)`, 2026-11-24, maintainer cc'd — removing only
  that entry restores 30 fps.
- `[REGRESSION] ipu-bridge: HM1092 entry hides IVSC-attached OV02C10 on Dell XPS 16
  9640`, 2026-11-09.
- Omarchy #15831: XPS 13 9340, XPS 14 9440 — **Meteor Lake, IPU6-v4 `7d19`, this laptop's
  own silicon** — and XPS 16 9640, proved with a same-kernel A/B swapping only
  `ipu-bridge.ko`. Omarchy ships `0552-ipu-bridge-revert-himax-hm1092.patch` in
  `linux-omarchy`: the distro-level fix is a one-line revert of the entry.

Every Otter client on a Dell that has this IR sensor and no out-of-tree driver has a dead
webcam, and Otter inherits CachyOS's kernel.

## Two ways back to a camera

**In the firmware setup.** If the machine's firmware lets the IR camera be disabled, ACPI
stops enumerating `HIMX1092`, the graph connects one camera, the notifier completes and the
colour webcam comes back — the same effect as the revert, from firmware, with no kernel
work. Free and reversible, and it costs only the IR camera, which has no driver today
anyway. Worth checking with one command after the reboot:

```console
$ media-ctl -d /dev/media0 -p | grep -A3 ov02e10    # a 'device node name' line is the win
```

**In the kernel.** Revert the `HIMX1092` entry from `ipu-bridge` — the patch Omarchy
carries — for as long as the IR sensor has no driver. This belongs in the kernel the
distribution builds, refreshed with each kernel version, not in a patched `ipu-bridge.ko`
pinned to one release: a module pinned to a kernel version breaks with the next kernel
update and takes the camera with it, on exactly the machines least able to debug it. The
entry can come back the day `hm1092` is mainline.

## Why a userspace package does not fix it

Both camera stacks were tried against a live machine. Neither can reach a camera the kernel
does not expose, and one of them would still need work once the node is back.

**libcamera plus its software ISP** is the path Fedora takes for MIPI cameras, and it is
entirely in the repositories here: `libcamera` and `libcamera-ipa` from `extra`, with the
software ISP shipped as `usr/lib/libcamera/ipa/ipa_soft_simple.so` and
`usr/share/libcamera/ipa/simple/`. With the node missing it lists no cameras at all:

```console
$ cam -l
ERROR V4L2 ... 'ov02e10 3-0010': Failed to open V4L2 device ''
ERROR CameraSensor ... Failed to create sensor for 'ov02e10 3-0010: -2
ERROR SimplePipeline ... No valid pipeline for sensor 'ov02e10 3-0010', skipping
Available cameras:
```

Even with the node back, libcamera carries no `ov02e10` entry in its sensor property table
— neither 0.7.2 nor 0.8.0 does — so its simple pipeline would still have to be taught this
sensor before it could use it. A raw V4L2 reader is the path that does not wait on
libcamera.

**The Intel HAL route** — `intel-ipu6-camera-hal`, `icamerasrc` and `v4l2-relayd`, which
plays a GStreamer source into a `v4l2loopback` device so applications see an ordinary
camera — is the only stack that would satisfy a Chromium browser *and* an Electron
application, because Chromium's PipeWire camera path is a build-time option whose runtime
feature defaults off (`kWebRtcPipeWireCamera`, disabled by default, with the V4L2 factory
as the default otherwise). Intel's HAL does support this sensor: it carries
`config/linux/ipu6epmtl/sensors/ov02e10-uf.xml` for this IPU6 revision. It is also five AUR
packages, one of them closed-source prebuilt blobs (`intel-ipu6-camera-bin`, whose last
release pairs with kernel v6.16), plus two DKMS modules — and Intel's out-of-tree driver
does not build against this image's headers:

```console
$ make LLVM=1 KERNELRELEASE=$(uname -r) KERNEL_SRC=/lib/modules/$(uname -r)/build
drivers/media/pci/intel/ipu6/psys/ipu-psys.c:46:10: fatal error: 'ipu6.h' file not found
```

`linux-cachyos-headers` ships only `Kconfig` under `drivers/media/pci/intel/`, and the
out-of-tree tree expects the kernel to carry `ipu6.h` for kernels at or past 6.10, so the
HAL stack cannot be built here. It would also replace the in-tree IPU6 driver with Intel's,
which is a decision well beyond a package list.

## What works today

An external USB camera. `uvcvideo` is in this kernel, its node is an ordinary V4L2 capture
device, and it is what every application understands: Chromium, Helium, an Electron
application, and `cam` alike. Nothing about the IPU6 gap affects a USB camera, and a client
that needs a camera working today should use one.

## What Otter ships, when it ships

The kernel revert is the distribution's own fix, and it is the thing worth shipping first:
it is one line, it is already carried by another CachyOS derivative, and every Dell client
with this IR sensor needs it. The userspace half stays unshipped until a node exists to
build on — a package that installs libcamera and a portal and still answers `cam -l` with
an empty list is a package that looks like it works. When the node is back the shape is
clear: `libcamera` and `libcamera-ipa` from the repositories once they know the sensor, the
camera node through WirePlumber and the Camera portal for the browsers that speak it, and —
because an Electron application will not speak PipeWire — a `v4l2-relayd`-style loopback so
that the camera also appears as `/dev/videoN`.

Until then this page is the record: the kernel brings both cameras up, one merged bridge
entry for a sensor with no driver keeps the colour camera's node from ever being published,
and the fix is one line — or one firmware toggle.
