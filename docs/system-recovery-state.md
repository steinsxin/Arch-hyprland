# 本机实施记录：2026-12-22

`/boot` 已迁入 Btrfs，尚未重启验证。快照由用户自行管理；“删除旧快照、只留 3631”的操作已取消，本轮没有创建或删除快照。

## 当前状态

- Arch ESP `/dev/nvme0n1p6` 挂载于 `/efi`，fstab 已更新。
- `/boot` 是根 `@` 内普通目录，与 `/usr/lib/modules`、`/var/lib/pacman` 同一子卷。
- 已修复 `linux.preset`；initramfs 包含 `sd-volatile`，仅快照菜单使用 `systemd.volatile=overlay`。
- NVIDIA Open DKMS `620.85.02` 已为 `7.3.9-arch1-1` 编译安装，实际加载后 `nvidia-smi` 正常。
- 新入口 **Boot0001 — Arch Btrfs snapshots** 使用 p6 的 `EFI/GRUB/grubx64.efi`。
- 原 **Boot0000 — ARCH** 和 **Boot0003 — Windows Boot Manager** 保留。Windows ESP 未写入，原 Arch ESP 文件与迁移前校验清单一致。
- 永久 BootOrder 仍为 `0000,0003`，此前设置的一次性 BootNext 为 `0001`。本轮不更改 EFI 配置。
- 快照管理器恢复原彩色 1–5 菜单。启动时不清理快照；手动删除不再受自定义 `protected` / `verified` 标记限制。
- 新增的 Pacman 前后检查 Hook、检查脚本及菜单定时器已撤掉，不再提供专用更新命令或安装接口。
- Snapper、snap-pac 本身及现有快照保留配置，本轮不作调整。原生 `grub-btrfsd` 仍未启用；需要刷新 GRUB 时使用管理器菜单 **5**。

当前已有快照保留如下，未替用户清理：

| 编号 | 内容 |
| --- | --- |
| 3624–3627 | 迁移前的 timeline 快照，未包含原 FAT32 `/boot` |
| 3628 | `/boot` 迁移基线，可能含维护时的历史 Pacman 锁 |
| 3629、3630 | 安装时的 Pre/Post 演练，启动文件与驱动静态检查通过 |
| 3631 | 最近一次完整基线，启动文件与驱动静态检查通过 |

3628–3631 的 GRUB 条目读取各自 `/@snapshots/编号/snapshot/boot/` 下的内核和 initramfs。**尚未完成实际快照启动验收。** 快照内容未改动，其中仍可能保存旧 TUI 和后来已撤销的检查配置；正式恢复后需按恢复出的实际配置处理。

## 原有备份

- 首次备份：`/.snapshots/.recovery/bootstrap-20261222-140418/`
- 迁移备份：`/.snapshots/.recovery/migration-20261222-140949/`
- 安装时的演练记录：`/.snapshots/.recovery/installation-check.json`

这些备份未删除，位于独立 `@snapshots` 中，不随 `@` 回滚。

## 用户自行启动验证

保存工作后手动重启，新 GRUB 中先选正常 Arch。进入系统后检查：

```bash
sudo efibootmgr
findmnt -T /boot
findmnt -M /efi
nvidia-smi
```

应确认当前入口是 `0001`、`/boot` 位于 Btrfs、`/efi` 为 p6。正常启动通过后，可自行将新入口放在默认首位，保留旧 Arch 和 Windows：

```bash
sudo efibootmgr -o 0001,0000,0003
```

BootNext 只生效一次，旧永久入口仍使用 ESP 上的旧内核；后续内核更新前应自行完成默认入口切换。额外检查已撤销，Pacman 不再检查这些状态。

测试快照时，在新 GRUB 菜单选择仍存在的完整快照，核实 `/proc/cmdline` 中的 `subvol` 为所选 `@snapshots/编号/snapshot`、根挂载为 overlay，且 `uname -r`、`nvidia-smi` 正常。这里是临时救援环境，根修改通常在重启后丢失。

正式恢复为可写 `@` 的步骤见 [手动恢复操作单](system-recovery.md)。本机 `/home` 尚未独立，不能直接替换根而忽略最新用户文件。
