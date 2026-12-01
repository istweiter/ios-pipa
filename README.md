# ios-pipa

**iOS and iPadOS on the Xiaomi Pad 6 (`pipa`, Snapdragon 870 / SM8250-AC)**

This port runs Apple's open-source XNU on the tablet and boots an adapted iOS 16.7.16 or iPadOS 16.7.16 (`20H392`) userland. The iPadOS configuration uses the iPad Pro 12.9-inch (1st generation, Wi-Fi) identity (`iPad6,7` / `J98aAP`). The regular graphics stack is SweetMetal2, with `metal2vulkan` and Mesa Turnip driving the Adreno 650.

> [!WARNING]
> This is an experimental port. Prepare Android backups and a way back to recovery before installing an iOS root. Installing the HFS+ root on `userdata` replaces Android's user data. `fastboot boot` loads the shim into RAM without flashing a boot partition, but the port can still write to the installed root and apply files carried in the boot image.

## Progress overview

| Subsystem | Current status |
| --- | --- |
| Boot and storage | Stock ABL launches the temporary shim. XNU mounts the case-sensitive HFS+ root from UFS `userdata`. |
| iPadOS interface | Tablet SpringBoard and Settings have been verified on the iPadOS root with `J98aAP` and 2× scale. |
| GPU | Metal2 acceleration works in the compositor. Frame rate and rendering remain uneven. Static wallpaper, pink UI elements and occasional stalls have been observed. |
| Display | Native 1800×2880 portrait canvas on a 2880×1800 panel. The current profile schedules presentation at up to 60 Hz. This is separate from rendered FPS. |
| Touch | Novatek NT36532 touch and coordinate mapping verified on CSOT (`m82_42_02_0b`). The tree also carries support for staging Tianma firmware. Stylus operation is unverified. |
| Wi-Fi | PCIe `ath11k` firmware and board data can be loaded. Wi-Fi and browser connectivity have been verified. |
| Bluetooth and speaker audio | Experimental code and optional overlays exist. Pairing, A2DP and speaker output are unverified on this setup. |
| Buttons, battery and sleep | Power and volume buttons work. Battery readings and deep suspend remain incomplete. |

The [ready-to-run shim](ready-to-run/) can be used with an already installed matching iPadOS root.

## Build the iPadOS boot image

Run the build blocks from the repository root in the same Bash session on Linux or WSL. On Windows, run the device-facing `adb` and `fastboot` commands in PowerShell if the device is attached to Windows. The host build needs Python 3, the AArch64 GNU compiler and binutils (`aarch64-linux-gnu-*`), GNU awk, `mkbootimg`, `unzip` and `lzfse`. Use an unlocked Xiaomi Pad 6 for boot testing.

| Where | What you need |
| --- | --- |
| Included in a Git clone | Source, XNU patches, build scripts, Pipa touch, Adreno, Wi-Fi and Bluetooth firmware, the prepared Android DTB and the compressed stock `vendor_boot` image. |
| GitHub Actions downloads or equivalent local builds | `xnu-kernel`, `sweet-metal2` and `sweet-userland`. Use the extraction paths in step 1. |
| Supplied separately | The `iPad6,7` iPadOS 16.7.16 (`20H392`) restore IPSW. The ADT build uses its Apple DeviceTree. A new installation also uses its three DMGs to build the HFS+ root. An already installed matching root can be reused. |

Building a new HFS+ root also requires `apfs-fuse`, `mkfs.hfsplus`, `fsck.hfsplus`, `rsync`, `img2simg`, and Linux support for FUSE, loop mounts and HFS+.

### 1. Build or download the XNU and userland artifacts

Use GitHub Actions for XNU and the iOS binaries. The [XNU workflow](.github/workflows/xnu.yml) builds XNU 8796 with `macos_version=13.5`, `kernel_config=DEVELOPMENT` and `machine_config=SWEET`. The runner in the workflow is `macos-15-intel`. `13.5` selects the kernel source generation.

| Workflow | Artifact | Use |
| --- | --- | --- |
| [xnu](.github/workflows/xnu.yml) | `xnu-kernel` | `kernel.development.sweet` for the shim payload |
| [metal2](.github/workflows/metal2.yml) | `sweet-metal2` | SweetMetal2 bundle, Turnip, `pipa-mtl2prepare` and optional GPU tests |
| [userland](.github/workflows/userland.yml) | `sweet-userland` | `lib/libsweet-fix.dylib` and legacy Mesa / GLES tools |
| [bt](.github/workflows/bt.yml), [audio](.github/workflows/audio.yml) | `sweet-bt`, `sweet-audio` | Optional Bluetooth and audio components |
| [metal](.github/workflows/metal.yml) | `sweet-metal` | Separate experimental Hakios-Metal probe and library |

To build on your fork, run the workflows in Actions or dispatch them with an authenticated `gh` CLI. Replace `REPO` if using another fork. Download successful runs from a compatible revision. XNU must include the IOSurface synchronization patches (0182 and 0183). For `sweet-metal2`, use a run that includes commit `5599d80` or an equivalent workflow change that builds and uploads `bin/pipa-mtl2prepare`. Check the extracted files below before building the shim.

```bash
REPO=istweiter/ios-pipa
gh workflow run xnu.yml --repo "$REPO" --ref main \
  -f macos_version=13.5 -f kernel_config=DEVELOPMENT -f machine_config=SWEET
gh workflow run metal2.yml --repo "$REPO" --ref main
gh workflow run userland.yml --repo "$REPO" --ref main
```

Once the runs succeed, extract their artifacts in these directories from the repository root:

```bash
REPO=${REPO:-istweiter/ios-pipa}
read -r -p 'Successful xnu run ID: ' XNU_RUN_ID
read -r -p 'Successful metal2 run ID: ' METAL2_RUN_ID
read -r -p 'Successful userland run ID: ' USERLAND_RUN_ID

gh run download "$XNU_RUN_ID" --repo "$REPO" --name xnu-kernel --dir xnu/out
gh run download "$METAL2_RUN_ID" --repo "$REPO" --name sweet-metal2 --dir sweet-metal2
gh run download "$USERLAND_RUN_ID" --repo "$REPO" --name sweet-userland --dir sweet-userland

test -s xnu/out/kernel.development.sweet
test -s sweet-metal2/SweetMetal2.bundle/HotMetal2
test -s sweet-metal2/SweetMetal2.bundle/Info.plist
test -s sweet-metal2/SweetMetal2.bundle/_CodeSignature/CodeResources
test -s sweet-metal2/SweetMetal2.bundle/libvulkan_freedreno.dylib
test -s sweet-metal2/bin/pipa-mtl2prepare
test -s sweet-userland/lib/libsweet-fix.dylib
```

For the macOS build scripts and dependencies, see [Metal2 build documentation](userland/metal2/README.md). The source checkout contains XNU patches; the workflow fetches and builds the kernel source.

### 2. Prepare the IPSW files and the HFS+ root

For the iPadOS profile, use the `iPad6,7` restore IPSW for `16.7.16 (20H392)`. If a matching HFS+ root is already installed, extract just `Firmware/all_flash/DeviceTree.j98aap.im4p`, run the unwrap command, then go to step 3. For a new root, extract the DMGs as well.

```bash
read -r -p 'Path to the iPad6,7 20H392 IPSW: ' IPAD_IPSW
IPSW_DIR=research/ipados-ipsw/iPad6_7-20H392
mkdir -p "$IPSW_DIR"
unzip -n "$IPAD_IPSW" Firmware/all_flash/DeviceTree.j98aap.im4p -d "$IPSW_DIR"

# Requires the lzfse command on PATH for the compressed IM4P payload.
python3 tools/adt.py unwrap \
  "$IPSW_DIR/Firmware/all_flash/DeviceTree.j98aap.im4p" \
  "$IPSW_DIR/j98aap.adt"
```

For a new HFS+ root, extract the three DMGs and build the image. The DMGs below are `OS`, `Cryptex1,SystemOS` and `Cryptex1,AppOS` in this build's `BuildManifest.plist`. For another IPSW, find the filenames by those roles.

```bash
unzip -n "$IPAD_IPSW" \
  BuildManifest.plist 087-86706-044.dmg 087-86561-047.dmg 087-86715-047.dmg \
  -d "$IPSW_DIR"

ROOT_IMG=research/ipados-root/ipados16-root.img
ROOT_SIMG=research/ipados-root/ipados16-root.simg
mkdir -p "$(dirname "$ROOT_IMG")"
bash tools/mkiosroot.sh \
  "$IPSW_DIR/087-86706-044.dmg" \
  "$IPSW_DIR/087-86561-047.dmg" \
  "$IPSW_DIR/087-86715-047.dmg" \
  "$ROOT_IMG" 16G

(
  set -e
  root_mnt=$(mktemp -d)
  trap 'if mountpoint -q "$root_mnt"; then sudo umount "$root_mnt"; fi; rmdir "$root_mnt"' EXIT
  sudo mount -t hfsplus -o loop,force "$ROOT_IMG" "$root_mnt"
  sudo python3 tools/sweet-root-tweaks.py "$root_mnt"
)
img2simg "$ROOT_IMG" "$ROOT_SIMG"
```

**Initial install or root replacement only.** Once you have a backup and have verified the target, put the tablet in fastboot and flash the sparse image. On Windows, point `fastboot.exe` at your local copy of the `.simg`. Use the sparse image rather than the raw 16 GiB image.

```bash
fastboot getvar product
fastboot -S 512M flash userdata research/ipados-root/ipados16-root.simg
```

The older `tools/build-ios-root.sh` automates an **iPhone X** donor root and can flash after confirmation. It is separate from the iPadOS flow above.

### 3. Use the Pipa firmware and generate the ADT

The shim uses the [prepared Android DTB](dtb/boot_unpacked/dtb) directly. The [stock vendor boot archive](dtb/pipa-vendor_boot.img.gz) is a separate backup of the Android `vendor_boot` v3 image. The optional commands below restore the raw image as `boot.img` and verify its SHA-256.

```bash
gzip -dc dtb/pipa-vendor_boot.img.gz > boot.img
printf '%s  %s\n' 68e9d9f2d41ce5bce07fa78109d963f9cf1cbb0d4e89556c6a1916c241a4def5 boot.img | sha256sum -c -
```

Keep the raw image as a backup and use the prepared DTB for the build.

| Firmware directory | Files used by the build |
| --- | --- |
| `research/pipa-fw/` | `novatek_nt36532_m82_fw_csot.bin` and `novatek_nt36532_m82_fw_tm.bin`. `shim/fw_blobs.S` assembles both, even when the ADT carries only the firmware for one panel. |
| `research/pipa-gpu/` | `a650_gmu.bin`, `a650_sqe.fw`, `a650_zap.mdt` and `a650_zap.b02`. `tools/pull-gpu-fw.sh` can pull these in recovery. Its output directory is still `research/apollo-gpu/`. |
| `research/pipa-wifi/` | `amss20.bin` (or `amss.bin`), `m3.bin`, `regdb.bin` and the Pipa board ELF. The verified configuration uses `bd_m82.elf`. `tools/fatcopy.py` can extract these from `image/qca6390` in a local modem partition image. The legacy `pull-wifi-fw.sh` looks for an Apollo board name; it may exit after extraction on Pipa. |
| `research/pipa-bt/` | Optional `htbtfw20.tlv` and `htnv20.bin`. `pull-bt-fw.sh` extracts to `research/apollo-bt/` by default. |

```bash
test -s dtb/boot_unpacked/dtb

mkdir -p shim/out
panel_fw=research/pipa-fw/novatek_nt36532_m82_fw_csot.bin
ENABLE_BT=0 # Set to 1 to try experimental Bluetooth.
bt_fw=()
if [[ "$ENABLE_BT" == 1 ]]; then
  bt_fw=(--bt-fw research/pipa-bt)
fi

python3 tools/mkadt.py shim/out/pipa.adt \
  --product-adt "$IPSW_DIR/j98aap.adt" \
  --highmem --native-display --width 1800 --height 2880 \
  --scale 2 --artwork-subtype 2732 \
  --touch-fw "$panel_fw" \
  --gmu-fw research/pipa-gpu/a650_gmu.bin \
  --sqe-fw research/pipa-gpu/a650_sqe.fw \
  --zap-mdt research/pipa-gpu/a650_zap.mdt \
  --zap-seg research/pipa-gpu/a650_zap.b02 \
  --wifi-fw research/pipa-wifi --wifi-board research/pipa-wifi/bd_m82.elf \
  "${bt_fw[@]}" \
  --files-from tools/root-files/metal2-daily.txt
```

The example is for the verified CSOT setup. Choose the firmware and Wi-Fi board data matching your tablet. The daily file list stages SweetMetal2, the compositor's shader cache and the runtime helper. Use a single Metal2 file list per ADT. `tools/root-files/mgcache-reset.txt` is a separate one-time overlay after changing product identity, scale or artwork class on an existing root.

### 4. Pack, verify and boot the shim

```bash
bt_arg=
if [[ ${#bt_fw[@]} -ne 0 ]]; then bt_arg=' sweetbt=6'; fi

boot_args='debug=0xc serial=3 cpus=8 keepsyms=1 -noprogress'
boot_args+=' rd=ufsroot0 unentitled_ios_sim_launch=1 ignition_level=1'
boot_args+=' wdt_test=no_user_checkin ufsrw=1 rootrw=1 launchd_unsecure_cache=1 wdt=-1'
boot_args+=' sweetfb_noconsole=1 pipafb_native=1 sweetgpu=22 sweetgpukeep=1'
boot_args+=' sweetgpulevel=2 sweetwifi=12 sweetmtl=2'
boot_args+=' sweetinject=/usr/local/lib/libsweet-fix.dylib:configd'
boot_args+=' pipaflip=1 sweetfb_hz=60 pipasurfsync=2'
boot_args+=' sweetlog=0 sweetfb_stats=0 sweetcpustats=0 sweettop=0'
boot_args+="$bt_arg"

# mkpayload.py has room for 607 bytes of arguments plus the terminating NUL.
test "${#boot_args}" -le 607
python3 tools/mkpayload.py xnu/out/kernel.development.sweet \
  shim/out/pipa.adt shim/out/payload.bin --cmdline "$boot_args"

# The shim script changes into shim/. Pass the payload as an absolute path.
bash shim/build.sh "$(realpath shim/out/payload.bin)"
python3 tools/unpack_bootv2.py shim/out/shim-boot.img shim/out/verified
cmp shim/out/payload.bin shim/out/verified/ramdisk
cmp dtb/boot_unpacked/dtb shim/out/verified/dtb
fastboot boot shim/out/shim-boot.img
```

The optional host console preview at the end of `shim/build.sh` can report ARM inline assembly errors with x86 GCC. The boot image is generated before that preview. The unpack and `cmp` commands above verify the packaged payload and DTB.

On Windows, copy the generated `shim-boot.img` to a Windows path and run `fastboot.exe boot` with that path. Booting the shim is separate from the one-time root installation.

## Boot arguments

| Argument | Meaning |
| --- | --- |
| `rd=ufsroot0 ufsrw=1 rootrw=1` | Use the HFS+ root in UFS `userdata` and enable writes, including the files carried in the ADT. |
| `cpus=8` | Bring up all eight CPU cores in this profile. |
| `ignition_level=1` | Use the staged root's dyld shared cache and cryptex layout. |
| `unentitled_ios_sim_launch=1 launchd_unsecure_cache=1` | Compatibility options for the adapted userland used by this port. |
| `wdt=-1 wdt_test=no_user_checkin` | Watchdog settings used by this bring-up profile. |
| `debug=0xc serial=3 keepsyms=1 -noprogress` | Kernel startup, console and symbol options carried by the profile. |
| `sweetgpu=22 sweetgpukeep=1` | Bring up the Adreno GPU and keep it available to clients. |
| `sweetgpulevel=2` | Request 400 MHz. Level 1 requests 305 MHz. These are GPU clock requests rather than FPS targets. |
| `sweetmtl=2` | Publish SweetMetal2 for Metal. `sweetmtl=1` is the separate Vulkan-only test path. |
| `pipafb_native=1 pipaflip=1 pipasurfsync=2` | Native Pipa framebuffer, page flips and synchronization between the compositor and the framebuffer reader. |
| `sweetfb_hz=60 sweetfb_noconsole=1` | Present a ready frame on each eligible 60 Hz tick and give up the boot console for the UI. |
| `sweetwifi=12` / `sweetbt=6` | Enable the Wi-Fi and optional Bluetooth firmware bring-up paths. |
| `sweetinject=/usr/local/lib/libsweet-fix.dylib:configd` | Run the staged startup helper. Metal2 itself is selected by `sweetmtl=2`. |
| `sweetlog=0 sweetfb_stats=0 sweetcpustats=0 sweettop=0` | Disable persistent console capture and periodic counters for the daily image. |

For a troubleshooting build, set `sweetlog=1` instead of `sweetlog=0`. With the tablet later in recovery, `tools/pipa-log-pull.sh logs/pipa.txt` reads the ring from UFS using Linux ADB. For a ring already copied with Windows ADB, run `python3 tools/pipa-log.py pipa.bin pipa.txt` where the files are accessible. The [Metal2 guide](userland/metal2/README.md) describes the separate optional GPU probe.

## Repository structure

| Path | Purpose |
| --- | --- |
| [`.github/workflows/`](.github/workflows) | XNU, Metal2, legacy Metal, userland, audio, Bluetooth, iOS inspection and GitHub Pages workflows. |
| [`xnu/patches/`](xnu/patches) and [`wifi/`](wifi) | XNU port patches, board drivers and LinuxKPI support for `ath11k`. |
| [`shim/`](shim) | Main ABL fastboot path. Builds the standalone ARM64 shim and Android boot v2 image. |
| [`loader/`](loader) | Separate experimental AArch64 UEFI path. `bash loader/build.sh` uses Clang and `lld-link` and produces `loader/loader.efi`. |
| [`tools/`](tools) and [`tools/root-files/`](tools/root-files) | Android image unpacker, ADT and payload builders, root and firmware preparation, and daily or diagnostic file lists. |
| [`userland/metal2/`](userland/metal2) | SweetMetal2 frontend, Rust bridge, Turnip integration and probes. |
| [`userland/`](userland) | Legacy GLES CoreAnimation bridge, independent Hakios-Metal experiment, runtime fixes, and optional audio and Bluetooth components. |
| [`docs/`](docs), [`NOTES.md`](NOTES.md) and [`site/`](site) | Testing documentation, historical bring-up notes and the project site. The QEMU notes cover the inherited Sweet harness. |
| [`research/pipa-fw/`](research/pipa-fw), [`research/pipa-gpu/`](research/pipa-gpu), [`research/pipa-wifi/`](research/pipa-wifi) and [`research/pipa-bt/`](research/pipa-bt) | Pipa Android firmware used for the touchscreen, GPU, Wi-Fi and experimental Bluetooth. |
| [`dtb/`](dtb) | Prepared Android DTB for the shim and compressed stock `vendor_boot` image. |
| `research/ipados-ipsw/`, `research/ipados-root/`, `shim/out/` and `xnu/out/` | Local donor files and generated build outputs, ignored by Git. |

## Community and credits

This project builds on Apple's published XNU sources, [ios-apollo](https://github.com/aTechGeekDev/ios-apollo), [iPadOS-nabu](https://github.com/mytiantian001/iPadOS-nabu), [Hakios](https://github.com/oosexgang/hakios-xnu-kernel), [UniXNU](https://github.com/UniXNU/UniXNU), [hakios-thyme-mi10s](https://github.com/Liquidation0619/hakios-thyme-mi10s), [hakios-arm64e-dada](https://github.com/superboyyy/hakios-arm64e-dada), [Mesa](https://mesa3d.org) and the Xiaomi Pad 6 Linux community, including adomerle, map220v and TheMojoMan. See the component READMEs for upstream versions and licenses.

## License

See the repository's [MIT license](LICENSE). Apple XNU, imported components and the bundled Pipa firmware retain their respective upstream terms. Apple IPSWs and iOS/iPadOS root images must be supplied locally.
