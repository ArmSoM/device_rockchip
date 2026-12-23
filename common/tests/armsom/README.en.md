# Checking the ArmSoM Linux SDK and adding boards

[简体中文](README.md)

Select your target with `./build.sh chip` and use the usual build commands. Run the following checks from the SDK root. They do not invoke a compiler, mount devices, or generate firmware.

```sh
bash device/rockchip/common/tests/armsom/sdk-check.sh
bash device/rockchip/common/data/armsom-init/boards.sh list
./build.sh kernel:dry-run
```

The first command runs the offline checks. The second lists the boards the SDK detects. The third previews the kernel build for the selected target.

## Preinstalling armsom-overlay

Debian 12 and Ubuntu 22.04 desktop and server images share [one overlay package](../../packages/armsom-overlay/). The [ArmSoM/armsom-overlay repository](https://github.com/ArmSoM/armsom-overlay) maintains the source. SDK builds use the local DEB and do not fetch the tool repository.

- Run `make release` in the tool repository. Replace the previous package and manifest in the shared directory with `armsom-overlay_<version>_all.deb` and `version.conf` from the same build. The manifest records the source commit and package SHA-256. Keep distribution package directories free of older copies.
- Update `device/rockchip`, `debian12` and `ubuntu22.04` together for this migration. The next build refreshes standard rootfs caches. Existing boards do not update automatically. To revert a tool update, restore both the package and its matching manifest before rebuilding.
- Install Bash, Python 3.9 or later, `dpkg-deb` and `device-tree-compiler` on the host. The offline SDK checks use the packaged tool to parse board menus and verify the Overlay DTS files and kernel Makefile targets.
- Before creating extboot, standard ArmSoM builds check the staged menu, DTB and DTBOs. Enabled entries must apply in menu order. Disabled entries are tried individually and produce warnings on merge failure. Resource checks rely on DTBO `/metadata`. Verify hardware on the board.

Run these checks from the SDK root as needed.

```sh
# Inspect source menus without compiled DTBs.
bash device/rockchip/common/scripts/armsom-check-overlays --sources
# Verify a staged boot directory without modifying it.
bash device/rockchip/common/scripts/armsom-check-overlays --boot kernel/extboot
# Check all boards. Individual merge failures for disabled entries also fail this check.
bash device/rockchip/common/scripts/armsom-check-overlays --built
```

The last check requires current DTBs and DTBOs for all platforms in the kernel tree. Check for stale binaries after changing platforms or editing device trees. These checks do not compile device trees.

## Adding a board

### Carrier board for a supported SoC

Use a supported board on the same platform as a reference. Add the DTS, a DTB target in the kernel Makefile, the platform's uEnv file, and any defconfig the build needs.

Name the DTS `rk<soc>-armsom-<board>.dts`. In the root node's first `compatible` string, the part after the vendor prefix and comma must match the filename without `.dts`. Different boards can use different vendor prefixes. The SDK discovers carrier variants from the DTB list even when they share a defconfig with the base board.

### New SoC

Verify DDR initialization, the loader, U-Boot, Kconfig, the kernel, storage, and userspace dependencies. Record the verified SoC aliases, boot layout, extlinux root partition, initrd policy, GPU, ISP, and APT sources in [platforms.tsv](../../data/armsom-init/platforms.tsv).

Only extboot layouts with boot and rootfs on the same device have been validated. For other boot media or partition layouts, extend the checks first. Verify the parameters on the new SoC before reusing settings from a related chip.

## Building and reusing images

Update the platform and distribution repositories together. Run one full build using the usual workflow after switching to the new scripts.

- **Shared files.** Debian 12 and Ubuntu 22.04 install their startup files from [armsom-init](../../data/armsom-init) and use the image helpers in [armsom-rootfs](../../data/armsom-rootfs).
- **Rootfs cache.** The cache key covers the distribution, architecture, platform, desktop, debug setting, scripts, packages, overlays, and base archive. The first update invalidates older standard caches. This policy excludes explicitly supplied third-party images.
- **Packaging an existing build.** The SDK checks each stage's target and content digests in `output/firmware/.armsom`. If a check fails, rebuild the indicated stage. Do not edit the digests manually.

## Matching the kernel and rootfs at packaging time

Standard Debian 12 and Ubuntu 22.04 extboot builds share the same check in `all`, `firmware`, and `updateimg`. Packaging reuses the rootfs when the kernel package SHA-256 digests, versions, architectures, and dpkg installation states match. Even a device tree change can affect a package digest.

When the packages differ, the SDK extracts the image and headers from `/kerneldeb` in the selected `boot.img`. It installs and verifies them offline in a rootfs copy. This step requires sudo, private mount and network namespaces, a loop device, and the existing target chroot environment. Allow disk space for one additional rootfs. On success, `output/firmware/rootfs.img` points to `output/<debian or ubuntu>/images/rootfs-kernel.ext4`. The original distribution cache stays intact. If synchronization fails, packaging stops. Correct the error and retry. If an ABI change introduces conflicting package names, back up and move the affected base image aside before a full build.

## Kernel-only updates during development

On an initialized board, you can still install the matching image and headers with `dpkg -i linux-*.deb` and reboot once. To use the boot-only optimization below, first deploy both boot and rootfs with the updated startup scripts and let initialization finish. Flashing boot alone leaves those scripts in the rootfs unchanged.

1. Check that the board, bootloader, 128 MiB extboot layout and kernel release/ABI are compatible. Run `./build.sh kernel` with the existing board configuration. Use a matching full image for a different boot layout or kernel ABI.
2. Back up `/boot/uEnv` and custom overlays. Read the device partition table in RKDevTool. In **Download Image**, write `output/firmware/boot.img` only to the `boot` partition. This replaces the entire boot filesystem, including the menus, overlays and `/boot/boot_init`. Do not erase storage or write other partitions.
3. Startup checks the two packages in `/boot/kerneldeb` and installs them if needed. For example, after a GPIO-only edit, the new DTB can already be active on the first boot. If installation leaves the boot files, modules and module indexes unchanged and the running kernel and default boot configuration pass verification, startup continues. An installation that changes modules or boot files still requests one more reboot.

## Boot partition and kernel upgrades

The 128 MiB extboot filesystem reserves 1% of its blocks. New kernel packages with ArmSoM boot menus store the symbol table in `/usr/lib/linux-image-<release>/System.map` and link to it from the original path.

Continue to install upgrades with `dpkg -i linux-*.deb`. The package scripts check the target partition, free space, available inodes, and package conflicts before unpacking. If space runs low, back up the boot files and verify the partition layout before removing anything. Never clear the boot partition automatically. Check the kernel image and headers separately because their installation states can differ.

The generic initrd uses the legacy U-Boot image format and remains optional by default. U-Boot checks the environment, locates the rootfs partition, and verifies that it can load the kernel and DTB. Test booting with the generic initrd on the target board before making it mandatory.

## First boot and reboot decisions

Standard Debian 12 and Ubuntu 22.04 images initialize automatically on first boot. Deploy both boot and rootfs from the full build. Replacing only one partition or installing only a kernel package leaves older startup files in place.

1. **Check the packages.** The image build records separate SHA-256 digests for the kernel image and headers packages. On first boot, the system verifies the packages on the boot partition, then checks the rootfs installation records, dpkg state, modules, and headers. If everything matches, it skips reinstallation. If an older rootfs contains a different kernel, the installer uses the existing backup and recovery procedure.
2. **Decide whether to reboot.** Startup continues when the running kernel version and full build information, boot entry, board identity, device tree, and default menu all match. Replacing an identical DTB copy with a symlink does not trigger a reboot. Userspace initialization alone does not require a reboot on standard extboot systems.
3. **Verify the next boot.** If initial setup requires kernel installation, the system recovers an interrupted installation, or it cannot verify the active boot configuration, it requests one reboot after initialization succeeds. A custom uEnv, enabled overlays, or an alternate boot entry can trigger this path. A pending marker from the previous boot prompts verification before another reboot request. If package verification or a required step fails, the system preserves recovery data and leaves initialization incomplete.

Read `/var/log/armsom-first-boot.log` or run `journalctl -u rockchip.service -b`. The `Startup action` field records the decision for this boot.

| Action | Meaning |
| --- | --- |
| `finalize` | The current boot passed verification. Finish initialization and continue startup. |
| `reboot` | Request one reboot after initialization. |
| `confirm` | Verify the result of the previous first-boot run. |
| `continue` | No first-boot request is pending. |

Check the final success message or service status to confirm the outcome.

## Hardware regression checks

The host checks do not install packages or test hardware. Before testing, keep a known-good firmware image and back up the original boot menu and important data.

On the target board, capture the UART log for the first and second boots. Check DisplayPort wake-up, reboot time, free space on the boot partition, and the camera and audio services.
