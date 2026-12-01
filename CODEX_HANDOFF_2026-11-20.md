# Handoff for iOS and iPadOS on Xiaomi Pad 6

Updated 2026-12-01. The filename still points to the original 2026-11-20 handoff. [NOTES.md](NOTES.md) records the earlier experiments in order.

## Resume in a new checkout or Codex chat

- Work in `istweiter/ios-pipa` on `main`. On the original machine, the checkout is `/home/fx-mod/ios-pipa` in WSL Ubuntu 26.04. Opening that folder in a new chat preserves its local inputs. On a new machine, clone the repo and open this handoff and the [build guide](README.md#build-the-ipados-boot-image).
- GitHub has one branch, `main`. The old feature commits are already in it. The original checkout may still show `pipa-metal2-host-cache`, whose tip is in `main`, and a separate detached worktree used for local Metal2 builds. Check `git status -sb` and `git worktree list` before changing or cleaning anything.
- Two local files, `tools/root-files/metal2-rearm-run.txt` and `userland/metal2/metal2/mtl2rearm.c`, are remnants of earlier probes. The daily build uses `pipa-mtl2prepare`. The two rearm files can be left out when moving the project.
- Copy any needed donor IPSW files, HFS+ root images and locally built Metal2 artifacts before deleting the original checkout or its scratch directories. The sections below identify what can be recovered from GitHub.

## Confirmed on the tablet

| Area | State |
| --- | --- |
| Hardware | Xiaomi Pad 6 (`pipa`, Snapdragon 870 / SM8250-AC, Adreno 650). The tested touchscreen is Novatek NT36532 on the CSOT `m82_42_02_0b` panel. Both panel firmware variants are in Git. Touch and coordinate mapping were tested on CSOT. |
| Root and interface | The user tested iPadOS 16.7.16 (`20H392`) from the iPad Pro 12.9-inch 1st-generation Wi-Fi donor (`iPad6,7` / `J98aAP`). With the matching Apple device-tree identity, a native 1800×2880 portrait canvas and 2× scale, the tablet SpringBoard appeared and Settings opened correctly. The old phone-style UI and Settings failure belong to earlier builds. The donor's `SystemVersion.plist` can still label the product `iPhone OS`. |
| Wi-Fi, Bluetooth and audio | Wi-Fi and browser connectivity worked. Bluetooth and speaker audio remain experimental. |
| Sileo | The user saw the icon after the separate install and LaunchServices work, and later confirmed the package lists refreshed. The daily profile prepares links for an existing install. End-to-end IPA installation remains unverified. |
| Metal2 | Adreno bring-up and a standalone render/readback probe passed. Later diagnostic builds also exercised Metal in the compositor. The user observed low frame rates and graphical corruption. The specific image published under `ready-to-run/` still awaits a tablet test. |

## Boot the published image

The current [ready-to-run daily Metal2 shim](ready-to-run/) was packed from source revision `982aa62` and published in `fa9a2b8`. The image is for the tested CSOT tablet with an unlocked bootloader and a matching iPadOS root already installed in UFS `userdata`.

- From a clone, run `fastboot boot ready-to-run/shim-boot.img` with the tablet in fastboot mode.
- On the original Windows machine, the verified copy is `C:\Temp\pipa-ready-to-run\shim-boot.img`. Run `fastboot.exe boot "C:\Temp\pipa-ready-to-run\shim-boot.img"` from Windows.
- SHA-256 is `c3e054a74b919bd6b397d1ae925c2bd7951603eb42fb4e05a430d9081e726942`. The GitHub download and the Windows copy matched. Unpacking confirmed Android boot header v2 and the intended payload and DTB byte-for-byte. The optional x86 host console preview can fail on ARM inline assembly after packaging.
- The shim uses `rd=ufsroot0`. Temporary `fastboot boot` leaves the boot partition in place. The running port can write to the installed root, including applying files from the ADT. Replacing `userdata` or changing installed launchd needs explicit user direction.

## Rebuild or move to another machine

| Source | Files or steps |
| --- | --- |
| Git clone | Source and XNU patch series, `research/pipa-{fw,gpu,wifi,bt}/` (21 firmware files), `dtb/boot_unpacked/dtb`, compressed stock `vendor_boot` and the ready-to-run shim. The prepared Android DTB goes into the shim. The per-build Wi-Fi MAC is generated locally by `tools/mkadt.py`. |
| iPadOS inputs | Supply the `iPad6,7` 16.7.16 (`20H392`) IPSW. Extract and unwrap `DeviceTree.j98aap.im4p` for the Apple ADT. The OS, SystemOS and AppOS DMGs are needed when building a new HFS+ root. The matching installed root can be reused. |
| XNU | [Run 44878896394](https://github.com/istweiter/ios-pipa/actions/runs/44878896394) built `xnu-kernel` at `02f4a13`. The kernel inputs still match the patch series used for the published shim. Extract to `xnu/out/`. The Actions workflow uses `macos-15-intel`, `macos_version=13.5`, `DEVELOPMENT` and `SWEET`. |
| Userland | [Run 44696206249](https://github.com/istweiter/ios-pipa/actions/runs/44696206249) provides `sweet-userland/lib/libsweet-fix.dylib`. Extract the `sweet-userland` artifact to `sweet-userland/`. |
| Metal2 | Use the `metal2` workflow. The `sweet-metal2` artifact needs the signed `SweetMetal2.bundle` with Turnip and `bin/pipa-mtl2prepare`. [The last successful run checked](https://github.com/istweiter/ios-pipa/actions/runs/44876443969) predates the helper. Build from `5599d80` or later, or copy the working local build. The published shim used the local Metal2 build. |

The original checkout has a 16 GiB raw HFS+ image at `research/ipados-root/ipados16-root.img`. Create a sparse image as shown in the [root preparation instructions](README.md#2-prepare-the-ipsw-files-and-the-hfs-root) if installing onto new hardware. Flashing the full raw image from Windows previously hit `std::bad_alloc`. The regular iteration workflow is to boot a new shim while reusing the matching root.

The working local Metal2 is staged at `/var/tmp/pipa-metal-build.UlZBVO/readme-build.ra9ct8/stage/sweet-metal2` on the original machine. Copy the actual files behind any symlinks if moving it elsewhere. The same scratch tree contains the local toolchain and the detached source worktree. There is a separate [component build guide](userland/metal2/README.md#pipa-daily-boot).

The repository keeps the stock Android image as a compressed backup. Restore the original filename from a clone with the following command.

```bash
gzip -dc dtb/pipa-vendor_boot.img.gz > boot.img
```

## Current graphics work

The daily profile is [metal2-daily.txt](tools/root-files/metal2-daily.txt), introduced in `5599d80`. It enables `sweetmtl=2`, uses the signed SweetMetal2 frontend with metal2vulkan and Turnip, and loads the cache/Sileo helper. It uses `pipaflip=1`, `pipasurfsync=2` and `sweetfb_hz=60`, with the GPU clock request at level 2 (400 MHz). The boot arguments and file list are reproduced in the [build guide](README.md#build-the-ipados-boot-image).

- On earlier Metal builds, the user saw colored text and navigation bars, black static wallpaper, lines on some backgrounds, and occasional stalls while unlocking or leaving an app. With Metal off, the user could unlock and navigate normally. Some later Metal builds restored swipe behavior. These are reports about earlier builds.
- The padded-read shadow texture change (`e8767ea`) improved dynamic wallpaper corruption in testing. Static wallpaper and the Weather rendering issue remained. A local donor-root inspection found offloaded static wallpaper assets. Treat missing image files and compositor corruption as separate possibilities.
- A diagnostic run recorded periods around 18–20 submitted frames/s and 12–18 displayed frames/s at roughly 60 VSYNCs/s. The reported rate varied with the UI workload. The 60 Hz option sets presentation cadence. It gives no measured frame rate for the published image.
- Kernel patches [0182](xnu/patches/0182-pipa-meter-and-guard-metal-surface-writes.patch) and [0183](xnu/patches/0183-pipa-wake-present-on-surface-completion.patch) coordinate compositor surface writes with framebuffer copies and wake presentation on completion. The runtime changes live in [userland/metal2](userland/metal2/). Compare [Fuxi-iOS](https://github.com/scyx2611/fuxi-ios) for the Metal2 integration and [Jesvi-iOS](https://github.com/jesvi-eulah/Jesvi-iOS) for surface handling. Both references use different GPU hardware.

## Continue testing

1. Record the exact shim filename or hash and the user-visible result. For the published shim, the outstanding hardware check is a normal boot, unlock, Home, Settings, static and dynamic wallpaper, and Weather navigation on the existing root.
2. Keep the daily profile free of automatic probes and persistent console logging. If a separate diagnostic boot is useful, enable `sweetlog=1` for that image. After the test, boot into recovery and use recovery ADB with [pipa-log-pull.sh](tools/pipa-log-pull.sh). To decode a ring already pulled with Windows ADB, run `python3 tools/pipa-log.py pipa-metal-diag.bin pipa-metal-diag.txt`.
3. Compare artifacts using the same installed root and identify the failing render operation before changing display cadence or GPU settings. The user performs the device tests and reports when their Actions builds finish.
