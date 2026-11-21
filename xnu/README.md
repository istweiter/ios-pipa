# XNU for Pipa

The [xnu workflow](../.github/workflows/xnu.yml) builds this port on the configured
GitHub Actions macOS runner using a pinned version of
[blacktop/darwin-xnu-build](https://github.com/blacktop/darwin-xnu-build). The
current runner label is `macos-15-intel`.

- `macos_version=13.5` selects the XNU 8796 source generation for iOS/iPadOS 16.
- The defaults `kernel_config=DEVELOPMENT` and `machine_config=SWEET` produce
  `kernel.development.sweet` in the `xnu-kernel` artifact.
- The workflow validates and applies `xnu/patches/` and builds the ath11k object
  against its pinned Linux and FreeBSD inputs.

See the [main README](../README.md#1-build-or-download-the-xnu-and-userland-artifacts)
for workflow commands, artifact download and the full Pipa boot build.
