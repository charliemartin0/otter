# The camera

A client laptop has a camera in the lid, and on the Intel machines this distribution
targets the kernel already knows how to talk to it: the sensor, the MIPI receiver, the
image processing unit's capture nodes and the media controller graph are all there. What
is missing is one device node, and with it every application's ability to use the camera
at all. This page records what the machine reports, why neither userspace camera stack
can paper over it, and what works in the meantime.

## What the machine reports

On the machine this was written on — a Dell Precision 5690, Intel IPU6 (MIPI) camera,
OmniVision OV02E10 sensor behind the Intel Vision Sensing Controller — the kernel bring-up
is complete:

```console
$ lsmod | grep -E 'ipu6|ivsc|ov02e10'
intel_ipu6_isys  ...      ov02e10  ...      ivsc_csi  ...      ipu_bridge  ...
$ media-ctl -d /dev/media0 -p | sed -n '/ov02e10/,+3p'
- entity 368: ov02e10 3-0010 (1 pad, 1 link, 0 routes)
              type V4L2 subdev subtype Sensor flags 0
	pad0: SOURCE
		-> "Intel IVSC CSI":0 [ENABLED,IMMUTABLE]
```

Read that block for the line that is **not** in it. Every other entity in the graph
carries a `device node name` line — `Intel IPU6 CSI2 0` is `/dev/v4l-subdev0`, and so on
through `Intel IVSC CSI` at `/dev/v4l-subdev6` — and the sensor does not. The ISYS driver
publishes those nodes from `isys_notifier_bound()` once
`isys_complete_ext_device_registration()` has succeeded, which is why the half-state is
diagnosable at all: a registered entity with no node means registration reached the
graph and node publication did not.

The consequences are visible from userspace. `VIDIOC_STREAMON` on the capture node the
sensor feeds (`/dev/video32`, linked from `Intel IVSC CSI` pad 1) answers `ENOLINK` —
"Link has been severed" — and that pad still sits at its power-on format, `Y8_1X8 1x1`,
because nothing can configure the sensor behind it. `/dev/video0…47` exist and are
readable by a desktop user, but they carry raw Bayer only: there is no ISP behind them
in this kernel, and no way to reach the sensor's own controls.

There is a second camera in the graph — the kernel logs `Found supported sensor
HIMX1092:00` beside `Found supported sensor OVTI02E1:00` and then `Connected 2
cameras` — and only the OV02E10 has a driver here. Whether the second sensor is what
holds the first one's nodes back is the open question; on a machine where the IR camera
is disabled in the firmware setup it is worth re-running the command above and looking
for a `device node name` line.

## Why no userspace package fixes it

Both camera stacks were tried against a live machine, and neither can reach a camera the
kernel does not expose.

**libcamera plus its software ISP** is the path Fedora takes for MIPI cameras, and it is
entirely in the repositories here: `libcamera` and `libcamera-ipa` from `extra`, with the
software ISP shipped as `usr/lib/libcamera/ipa/ipa_soft_simple.so` and
`usr/share/libcamera/ipa/simple/`. libcamera finds the sensor in the graph and then
cannot open it:

```console
$ cam -l
ERROR V4L2 ... 'ov02e10 3-0010': Failed to open V4L2 device ''
ERROR CameraSensor ... Failed to create sensor for 'ov02e10 3-0010: -2
ERROR SimplePipeline ... No valid pipeline for sensor 'ov02e10 3-0010', skipping
Available cameras:
```

The empty node again. libcamera would additionally need an `ov02e10` entry in its sensor
property table, which neither 0.7.2 nor 0.8.0 carries — but that is a smaller gap behind
this one, not the reason.

**The Intel HAL route** — `intel-ipu6-camera-hal`, `icamerasrc` and `v4l2-relayd`, which
plays a GStreamer source into a `v4l2loopback` device so applications see an ordinary
camera — is the only stack that would satisfy a Chromium browser *and* an Electron
application, because Chromium's PipeWire camera path is a build-time option whose
runtime feature defaults off (`kWebRtcPipeWireCamera`, disabled by default, with the
V4L2 factory as the default otherwise). Intel's HAL does support this sensor: it carries
`config/linux/ipu6epmtl/sensors/ov02e10-uf.xml` for this IPU6 revision. It is also five
AUR packages, one of them closed-source prebuilt blobs (`intel-ipu6-camera-bin`, whose
last release pairs with kernel v6.16), plus two DKMS modules — and Intel's out-of-tree
driver does not build against this image's headers:

```console
$ make LLVM=1 KERNELRELEASE=$(uname -r) KERNEL_SRC=/lib/modules/$(uname -r)/build
drivers/media/pci/intel/ipu6/psys/ipu-psys.c:46:10: fatal error: 'ipu6.h' file not found
```

`linux-cachyos-headers` ships only `Kconfig` under `drivers/media/pci/intel/`, and the
out-of-tree tree expects the kernel to carry `ipu6.h` for kernels at or past 6.10, so the
HAL stack cannot be built here. It would also replace the in-tree IPU6 driver with
Intel's, which is a decision well beyond a package list.

Relaying the sensor's raw capture node directly is the one shape that would need no
sensor node at all, and it fails for the same reason from the other side: with no node
there is nothing to set the sensor's format, exposure or gain with, so a relay would
stream whatever mode the sensor powers up in with no exposure, gain or white balance
control.

## What works today

An external USB camera. `uvcvideo` is in this kernel, its node is an ordinary V4L2
capture device, and it is what every application understands: Chromium, Helium, an
Electron application, and `cam` alike. Nothing about the IPU6 gap affects a USB camera,
and a client that needs a camera working today should use one.

## What Otter ships, when it ships

Nothing yet — a package that installs libcamera and a portal and still answers `cam -l`
with an empty list is a package that looks like it works. When a kernel publishes the
sensor's node, the shape is already clear: `libcamera` and `libcamera-ipa` from the
repositories, the camera node through WirePlumber and the Camera portal for the browsers
that speak it, and — because an Electron application will not speak PipeWire — a
`v4l2-relayd`-style loopback so that the camera also appears as `/dev/videoN`.

Until then this page is the record: the kernel brings the camera up, and one missing
device node is the whole difference.
