# Metal through metal2vulkan + Turnip (SweetMetal2)

Metal for iOS/iPadOS 16.7 on Pipa's Adreno 650, adapted from IOS-26-Hot's graphics stack. Apple's Metal.framework
loads **SweetMetal2.bundle** (named by the kernel's `IOAcceleratorES` service, `SweetAccelerator`, with boot-arg
`sweetmtl=2`); the bundle's device (UniXNU's NativeBridgeMetalFrontend) records Metal's commands, metal2vulkan turns
them and Apple's AIR shaders into Vulkan, and **Turnip** (Mesa's Vulkan driver for Adreno) runs them on the GPU through
the kernel's NativeAdreno user client (`turnip/NativeAdrenoABI.h`).

## Where the parts come from

| Part | Source | Licence |
|---|---|---|
| `metal2/` (HotMetal2.mm, NativeBridgeMetalFrontend.mm, HotPrimeShaders.h, m2vtest.c, Info.plist) | [IOS-26-Hot](https://github.com/nithinyadavamaraboina-online/IOS-26-Hot) `phone/metal2` at d249939b (2026-11-01), with Pipa changes | MIT (`LICENSE.IOS-26-Hot`) |
| `metal2/bridge/` (NativeMetalBridge.rs, NativeMetalObjects.rs/.h, patches/) | the same; the bridge is UniXNU's NativeMetal | MIT (`metal2/bridge/LICENSE`) |
| `turnip/` (NativeAdrenoABI.h, vktest.c, v2test.cpp, shaders/, patches/) | IOS-26-Hot `phone/turnip` at d249939b, unchanged | MIT |
| `build-turnip-ios.sh`, `build-m2v-bridge.sh`, `ios-cc`, `*/build.sh` | IOS-26-Hot's `tools/` and build scripts, paths changed for this repository | MIT |
| Mesa (Turnip) | gitlab.freedesktop.org/mesa/mesa 85fda3b3, fetched by `fetch-sources.sh` | MIT |
| UniXNU's Mesa patches (the darwin kernel backend `tu_knl_darwin.cc` and Turnip fixes) | github.com/UniXNU/UniXNU cd1b9757, `patches/mesa`, in `scripts/data/adreno-compiler-inputs.json` order | BSD-2-Clause-Patent |
| metal2vulkan | github.com/steelbrain/metal2vulkan 720ef1ce + `metal2/bridge/patches` | see the project |

IOS-26-Hot's kernel series for iOS 16 (`xnu/patches`, xnu-8796.141.3) shares this repository's 0001-0081 (the ios-sweet
baseline) and runs the same iPhone X 16.7.16 (20H392) root; its Metal kernel side (0096/0097/0115/0116 there) is
re-done here on this kernel's own GPU core (xnu 0170, `bsd/dev/sweet_gpu.c`).

## Build

`.github/workflows/metal2.yml` (macOS): `fetch-sources.sh`, `build-turnip-ios.sh ios`, `build-m2v-bridge.sh ios`
(Rust 1.98, `aarch64-apple-ios`), `metal2/build.sh`, `turnip/build.sh`. Artifact `sweet-metal2`.

## On the phone (in order)

1. `sweetmtl=1`: the kernel publishes the GPU for Vulkan only (no Metal plug-in named): `vktest` checks Turnip.
2. `m2vtest`: the bridge.
3. `sweetmtl=2` with SweetMetal2.bundle in /System/Library/Extensions: Metal clients (backboardd by default, with a CPU fallback after device loss; others listed
   in `/var/local/mtl2-clients`, `*` for all) get the device; CoreAnimation renders through Metal. Without the GL bridge
   (no libsweet-ca injection) in those boots.

Run-time switches the plug-in reads (files on the phone): `/var/local/mtl2.log` (its log, if the file exists),
`/var/local/mtl2-clients`, `/var/local/mtl2-env` (KEY=VALUE lines), `/var/local/mtl2-tu-debug` (TU_DEBUG),
`/var/local/mtl2-telemetry`.

### Pipa daily boot

Extract the matching `sweet-metal2` and `sweet-userland` artifacts in the repository root.
Build the ADT with `--files-from tools/root-files/metal2-daily.txt` as its only Metal2 file list.
Keep the board's firmware and root settings. Use these Metal2 and display boot arguments:

```text
sweetmtl=2 sweetgpulevel=2 pipafb_native=1 pipaflip=1 pipasurfsync=2 sweetfb_hz=60
sweetfb_noconsole=1 sweetlog=0 sweetfb_stats=0 sweetcpustats=0 sweettop=0
sweetinject=/usr/local/lib/libsweet-fix.dylib:configd
```

Merge the `configd` group into an existing `sweetinject` value if it has other groups.
Keep the normal Pipa GPU bring-up options, including `sweetgpu=22 sweetgpukeep=1`.
The daily profile leaves GPU acquisition to backboardd and starts only cache and Sileo setup.
Use the diagnostic file list separately when you need the probe.

### Isolating Metal.framework device discovery

The `sweet-metal2` artifact also contains `bin/pipa-mtl2probe`. It calls
`MTLCreateSystemDefaultDevice()`, prints the returned device name (or `nil`),
then clears a 64 x 64 BGRA Metal render target, blits it into a shared buffer,
and checks all 4096 pixels on the CPU. It has a 30-second GPU wait timeout and
does not change the display renderer. A passing probe proves a Metal render
pass and readback work in that process; it does not prove that backboardd uses
Metal or that QuartzCore's shader pipelines work. The probe also dumps the
plug-in and pipeline logs. For a one-shot UFS-root diagnostic, add
`--files-from tools/root-files/metal2-probe.txt` to the normal ADT command.
That list installs the probe, allows only its process name in
`/var/local/mtl2-clients`, and stages the run-file consumed by the already
installed `libsweet-fix-mtl2diag.dylib` in `configd`. Keep `configd` and
`pipa-mtl2probe` in `sweetnull` to capture both the runner and probe output.
