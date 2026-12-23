# ArmSoM Linux SDK 检查与新增板型

[English](README.en.md)

保持原有 `./build.sh chip` 选择和后续编译命令。以下检查在 SDK 根目录执行，不调用编译器，不挂载设备，也不生成固件。

```sh
bash device/rockchip/common/tests/armsom/sdk-check.sh
bash device/rockchip/common/data/armsom-init/boards.sh list
./build.sh kernel:dry-run
```

## 预装 armsom-overlay

Debian 12 和 Ubuntu 22.04 的桌面版与 Server 共用 [armsom-overlay 软件包](../../packages/armsom-overlay/)。源码在 [ArmSoM/armsom-overlay](https://github.com/ArmSoM/armsom-overlay) 独立维护。SDK 只使用本地 DEB，构建时无需拉取工具仓库。

- 更新工具时，在独立仓库使用 `make release`。将同一次生成的 `armsom-overlay_<版本>_all.deb` 和 `version.conf` 一起放入公共目录，替换上个版本。每个版本记录源码提交和 SHA-256。不要在发行版目录再放一份。
- 迁移时配套更新 `device/rockchip`、`debian12` 和 `ubuntu22.04`。首次构建会更新标准 rootfs 缓存。已有板端系统不会自动升级。回退软件包时同时还原对应的版本记录，按原方式重新构建。
- 宿主机需提供 Bash、Python 3.9 或更高版本、`dpkg-deb` 和 `device-tree-compiler`。运行 `sdk-check.sh` 时，会用包内工具读取各板菜单，并核对 Overlay 源文件和内核 Makefile。
- 标准 ArmSoM 镜像会在生成 extboot 前检查实际菜单、DTB 和 DTBO。启用项按菜单顺序合并，失败时停止打包。默认关闭项单独试合并，失败时输出警告。硬件互斥信息取决于 DTBO 的 `/metadata`，仍需实机验证。

在 SDK 根目录按需执行以下检查。

```sh
# 仅检查源码菜单，无需已编译的 DTB
bash device/rockchip/common/scripts/armsom-check-overlays --sources
# 检查当前已准备的启动目录，不修改文件
bash device/rockchip/common/scripts/armsom-check-overlays --boot kernel/extboot
# 所有平台的 DTB、DTBO 已生成后严格检查，关闭项单独合并失败也会返回非零
bash device/rockchip/common/scripts/armsom-check-overlays --built
```

`--built` 使用内核目录现有的二进制文件。跨平台切换或更新设备树后，先确认它们与源码一致。检查不会自动编译设备树。

## 配置与缓存

- 同平台增加载板时，按已支持板型准备 DTS、Makefile 目标、平台 uEnv 和编译所需的 defconfig。DTS 根节点首个 compatible 要与 DTS 文件名一致，文件名格式为 `rk<芯片>-armsom-<板型>`。不同厂商前缀可共存。仅由主板派生、没有单独 defconfig 的载板也会从 DTB 列表自动发现。
- 新芯片还要确认 DDR、Loader、U-Boot、Kconfig、内核、存储与用户态依赖。`common/data/armsom-init/platforms.tsv` 声明已验证的芯片别名、启动布局、extlinux 根分区、initrd 策略、GPU、ISP 和 APT 软件源。当前只验证同盘 extboot 方案。对新介质或不同分区结构应先扩展相应检查，禁止套用临近芯片的参数。
- 对 Debian 12 和 Ubuntu 22.04，公共启动文件统一从 `common/data/armsom-init` 安装，公共制镜像逻辑由 `common/data/armsom-rootfs` 提供。标准 rootfs 缓存依赖发行版、架构、平台、桌面、调试开关、脚本、软件包、overlay 和基础归档的摘要。首次更新后旧标准缓存会失效。显式指定的第三方镜像不受这个缓存策略管理。
- 首次使用新版脚本要按原流程完整构建一次。单独打包时会检查 `output/firmware/.armsom` 下各阶段的目标和内容摘要。若提示不一致，按提示重建对应阶段，不要手改摘要。平台与发行版仓库要成套更新。
- 128 MiB extboot 保留 1% 文件系统预留。带 ArmSoM 菜单的新内核包将 System.map 放在 `/usr/lib/linux-image-<release>/System.map` 并提供原路径链接。维护脚本先核对分区、空间、inode 和软件包冲突。原有 `dpkg -i linux-*.deb` 方式保留。容量不足时先备份并核实布局，不要自动清空 boot。headers 和 image 可以处于不同安装状态。
- 现有通用 initrd 使用 U-Boot legacy 格式，默认保持原有可选策略。U-Boot 会检查环境、rootfs 分区、内核和 DTB 是否能加载。要将通用镜像设为必需项，请先完成对应板型的真实启动验证。

## 内核与 rootfs 配套打包

在 Debian 12 和 Ubuntu 22.04 的标准 extboot 构建中，`all`、`firmware` 和 `updateimg` 共用打包检查。内核包的 SHA-256、版本、架构和 dpkg 安装状态匹配时直接复用 rootfs。只改设备树也可能改变内核包的摘要。

需要同步时，SDK 从本次 `boot.img` 的 `/kerneldeb` 提取 image 和 headers，在 rootfs 副本中离线安装并校验。此步骤需要主机的 sudo、私有挂载和网络命名空间、loop 设备及原有的目标架构 chroot 环境。请预留一份 rootfs 副本的磁盘空间。成功后 `output/firmware/rootfs.img` 指向 `output/<debian 或 ubuntu>/images/rootfs-kernel.ext4`，发行版目录里的基础缓存保持不变。若同步失败，打包停止。修复原因后可重新打包。若内核包名随 ABI 改变并发生文件冲突，先备份并移走相应的基础缓存，再按原流程完整构建。

## 开发时单独更新内核

已初始化的板子可以继续用 `dpkg -i linux-*.deb` 安装配套的 image 和 headers，手动重启一次使更新生效。要使用下面的单刷优化，先完整部署一次包含新版首启脚本的 boot 和 rootfs，完成初始化。单刷 boot 不会更新 rootfs 中的脚本。

1. 确认板型、引导程序、128 MiB extboot 布局和内核 release/ABI 兼容。沿用原来的板型配置执行 `./build.sh kernel`。跨版本更换启动布局或内核 ABI 时请使用配套的完整镜像。
2. 备份 `/boot/uEnv` 和自定义 overlay。用 RKDevTool 读取板端分区表，在「下载镜像」中只向 `boot` 分区写入 `output/firmware/boot.img`。整个 boot 文件系统会被覆盖，包括菜单、overlay 和 `/boot/boot_init`。不要擦除存储或写入其他分区。
3. 启动时系统会核对 `/boot/kerneldeb` 中的两个包，必要时自动补装。比如只改 GPIO 节点，新 DTB 已在这次开机时生效，补装前后启动文件、模块和模块索引均未变化，且当前内核与默认启动配置校验通过，就直接进入系统。补装改变模块或启动文件时，仍会额外重启一次。

## 首次启动与按需重启

标准 Debian 12、Ubuntu 22.04 镜像保留首次自动初始化。请按原有方式完整构建一次，同时更新 boot 与 rootfs。若只替换单个分区或只安装内核包，旧固件中的启动脚本不会自动更新。

- 制作镜像时分别记录内核镜像包和头文件包的 SHA-256。首启先检查来自 boot 的包与其摘要是否匹配，再核对 rootfs 预装记录、dpkg 状态、模块及头文件。匹配时跳过重复安装。重新使用旧 rootfs 且内核已变化时，沿用带备份和恢复的安装流程。
- 当前内核版本和完整构建信息、启动入口、板型、设备树和默认菜单均能确认时，初始化完成后继续启动。只把相同 DTB 的副本改成软链接不会触发重启。用户空间初始化本身不要求标准 extboot 重启。
- 首次初始化需要补装内核、恢复中断的安装，或无法确认当前启动配置时，正常完成初始化后请求一次重启。自定义 uEnv、启用 overlay 或使用备用启动入口都可能进入此分支。读取到上一次开机的待验证标记时先核验，避免重复请求。包校验不通过或必要步骤失败时保留现场，不标记本次完整初始化成功。
- 查看 `/var/log/armsom-first-boot.log` 或执行 `journalctl -u rockchip.service -b`。日志中 `finalize` 表示本次已核实可以继续启动，`reboot` 表示请求重启，`confirm` 表示复核上一次首启的结果，`continue` 表示没有需要处理的首启请求。以末尾成功日志或服务状态确认实际结果。

## 回归范围

运行检查后，还需在实际设备上验证 UART 启动日志、双次启动、DP 唤醒、重启耗时、boot 容量、相机及音频服务。主机脚本测试不会安装包或验证硬件。复测前保留可用固件、原菜单和重要数据。
