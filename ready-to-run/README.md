# Ready-to-run Pipa shim

[shim-boot.img](shim-boot.img) is the Pipa daily Metal2 build from source revision `982aa62`. It targets the Xiaomi Pad 6 with an unlocked bootloader, the CSOT touchscreen profile and an already installed iPadOS 16.7.16 (`20H392`) HFS+ root on `userdata`. See the [root preparation instructions](../README.md#2-prepare-the-ipsw-files-and-the-hfs-root) for an initial install.

From the repository root in Bash, verify the download and boot the tablet in fastboot mode.

```bash
(cd ready-to-run && sha256sum -c SHA256SUMS)
fastboot boot ready-to-run/shim-boot.img
```

On Windows, pass the path to the downloaded image to `fastboot.exe boot`. The shim boots temporarily. It can write to the installed iPadOS root when it applies its bundled files.

The Android boot header, embedded payload and DTB were checked after packing. This specific image has yet to be boot-tested on the tablet. It carries the locally administered Wi-Fi address generated for this build.
