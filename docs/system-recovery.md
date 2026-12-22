# Arch 系统启动与手动恢复

本机已经把 `/boot` 移入 Btrfs 根子卷，让迁移后的完整快照包含自身的内核、initramfs 和模块。实际新入口及快照启动尚未验收；当前状态见 [实施记录](system-recovery-state.md)。

快照由用户自行管理。新增的更新前后检查、专用更新命令和菜单刷新定时器已经撤销；原生 Snapper、snap-pac 及其现有自动快照配置没有改动。这份文档只保留手动使用与恢复资料，不需要安装额外接口。

## 本机布局

| 项目 | 当前配置 |
| --- | --- |
| 根 | p8，UUID `bcf0874b-f787-47fa-8bbc-141aed74bc7a`，Btrfs `@` |
| `/boot` | `@` 内普通目录，与 `/usr/lib/modules`、`/var/lib/pacman` 同一快照范围 |
| Arch ESP | p6，UUID `0DDD-0141`，挂载 `/efi` |
| 新 EFI 入口 | Boot0001，`EFI/GRUB/grubx64.efi` |
| 保留的原入口 | Boot0000 ARCH；Boot0003 Windows，Windows ESP 在 p1 |
| Snapper | `system` 配置，独立 `@snapshots` 挂在 `/.snapshots` |
| initramfs | systemd + `sd-volatile`；快照参数为 `systemd.volatile=overlay` |
| `/home` | 仍在 `@` 内，正式恢复时要处理最新用户文件 |
| 嵌套子卷 | `/var/lib/portables`、`/var/lib/machines` 和被挂载遮住的旧 `/.snapshots` |

[本机迁移脚本](../system_scripts/migrate-boot-to-btrfs.sh) 已执行，保留用于记录与审查；不要在当前布局上再次迁移。它未修改 Windows 分区，p6 上旧的 `EFI/ARCH` 和启动文件仍保留。

迁移前的 3624–3627 没有包含原 FAT32 `/boot`，不会因本次迁移自动成为完整启动快照。迁移后的 3628–3631 通过了启动文件静态检查，尚未实际启动验收。当前快照全部保留，“只留最新一份”的清理操作已取消。

## 手动管理与检查

使用 [原彩色管理器](../system_scripts/snapper-manager.sh) 创建、列出或删除自己选择的快照；创建或删除后用菜单 **5** 更新 GRUB。管理器不在启动时清理，也不根据自定义保护标记阻止用户确认的手动删除。用户自行决定保留数量。

需要直接检查时：

```bash
sudo snapper -c system list
sudo dkms status
findmnt -T /boot
findmnt -T /usr/lib/modules
findmnt -T /var/lib/pacman
sudo btrfs filesystem usage /
```

正常更新继续使用原来的包管理方式。原生 snap-pac 的 post 只表示后置 Hook 执行过，不代表 DKMS、initramfs 构建或真实启动一定成功。额外检查撤销后，包更新不再校验 EFI 当前入口、默认入口或快照菜单完整性。

BootNext 只生效一次；确认新入口正常启动后，需自行把它设为永久默认，避免后续更新后仍从旧 ESP 内核启动。具体编号和验证命令见 [本机记录](system-recovery-state.md)。

检查完整快照菜单时，内核与 initramfs 路径应像这样指向该快照：

```text
linux /@snapshots/NNNN/snapshot/boot/vmlinuz-linux ... rootflags=subvol=@snapshots/NNNN/snapshot ... systemd.volatile=overlay
initrd /@snapshots/NNNN/snapshot/boot/initramfs-linux.img
```

微码若为独立文件，也应由该快照读取。实际启动快照后，核实 `/proc/cmdline`、overlay 根、`uname -r` 与 `nvidia-smi`；只看到菜单或生成成功不能证明已经可启动。

以下恢复命令只供用户选定快照后在救援环境分段执行，本轮没有执行这些操作。

## 从快照正式恢复为 `@`

先从已验证快照进入救援环境。**不能从仍以当前 `@` 为根的普通桌面执行下面的替换**。先停止会写数据库或用户数据的服务，退出其他登录会话；快照 overlay 内的编辑通常不会持久化到磁盘。

```bash
cat /proc/cmdline
findmnt -n -o FSTYPE,OPTIONS /
findmnt -t btrfs,overlay
```

必须确认启动参数中的 `rootflags` 指向所选 `@snapshots/编号/snapshot`，overlay 的下层确为该快照；不是仅看桌面外观或某个相同的内核版本。确认 `arch-chroot` 可用，磁盘空间足够，并已经备份最新用户数据。以下采用本机 UUID；编号由 `snapper -c system list` 选定，必须是已经完整启动验证的快照。

```bash
sudo -i
set -euo pipefail
recovery_uuid=bcf0874b-f787-47fa-8bbc-141aed74bc7a
recovery_id=NNNN # 改成实际数字，不能原样执行。
[[ "$recovery_id" =~ ^[1-9][0-9]*$ ]]
command -v arch-chroot
recovery_top=/mnt/recovery-top
install -d -m 0700 "$recovery_top"
mountpoint -q "$recovery_top" && { echo '已有挂载，停止'; exit 1; }
mount -t btrfs -o subvolid=5 UUID="$recovery_uuid" "$recovery_top"
recovery_source="$recovery_top/@snapshots/$recovery_id/snapshot"
recovery_stamp=$(date +%Y%m%d-%H%M%S)
recovery_candidate="$recovery_top/@restore-$recovery_stamp"
recovery_broken="$recovery_top/@broken-$recovery_stamp"
btrfs subvolume show "$recovery_source"
btrfs property get -ts "$recovery_source" ro
test -s "$recovery_source/boot/vmlinuz-linux"
test -s "$recovery_source/boot/initramfs-linux.img"
test ! -e "$recovery_candidate"
test ! -e "$recovery_broken"
btrfs subvolume snapshot "$recovery_source" "$recovery_candidate"
btrfs property get -ts "$recovery_candidate" ro
```

新 candidate 必须是 `ro=false`。不修改源快照的只读属性，不修改默认子卷。

Pre 快照是在 Pacman 持锁时创建的，因此可能包含 `/var/lib/pacman/db.lck`；本次迁移基线也可能包含带 PID 文本的维护锁。恢复完成时这可能只是历史文件。先在救援环境确认没有运行中的 Pacman/更新进程，再检查**新 candidate** 内的锁并将它改名归档，例如 `mv "$recovery_candidate/var/lib/pacman/db.lck" "$recovery_candidate/var/lib/pacman/db.lck.restored-$recovery_stamp"`。只在文件确实存在且已核实没有使用者时执行；不删除当前正在进行事务的锁，也不只凭旧 PID 是否存在判断。进入恢复根后再次检查锁状态，避免将历史锁当作正在运行的事务。

**本机 `/home` 在 `@` 内：**先把损坏根中的最新用户文件复制到 candidate，预览路径后才正式执行。此处假定先前子卷清单已证实 `/home` 内没有独立子卷或挂载；以后布局变化须重新核验。`--delete` 只针对新 candidate，不对原根或源快照执行。

```bash
test -d "$recovery_top/@/home/steinsxin"
test -d "$recovery_candidate/home"
rsync -aHAXx --numeric-ids --delete --dry-run --itemize-changes \
  "$recovery_top/@/home/" "$recovery_candidate/home/"
# 核对复制方向、容量和预览后，才去掉 --dry-run：
rsync -aHAXx --numeric-ids --delete \
  "$recovery_top/@/home/" "$recovery_candidate/home/"
```

这可能耗时、耗空间；中途失败就保留 candidate 排错，当前 `@` 尚未改名。它保留最新用户文件，也意味着某些已经升级的数据格式可能与旧应用不兼容，需要该应用自己的恢复措施。`/root`、数据库目录及其他需要保持最新的业务数据也应先做应用级备份并明确恢复策略，不能把整个 `/var` 从损坏根覆盖回来，否则会破坏软件和 Pacman 数据库的一致性。

核对 candidate 的 fstab：根必须为 `subvol=/@`，没有旧 `subvolid=256`；p6 必须挂 `/efi`，`/.snapshots` 仍是 `@snapshots`。确认没有将快照路径固化到正常启动参数中。再执行两步改名：

```bash
mv -- "$recovery_top/@" "$recovery_broken"
if ! mv -- "$recovery_candidate" "$recovery_top/@"; then
  mv -- "$recovery_broken" "$recovery_top/@"
  echo '新根改名失败，已还原原根；停止恢复'
  exit 1
fi
```

两次改名之间不是原子事务，**不能关机或重启**。若断电后 `@` 不存在，可从同一快照救援，挂载顶层并将准确的 `@broken-时间` 改回 `@`；不要删除它来“重试”。

根快照不包含嵌套子卷。本机 `portables` 和 `machines` 的原子卷此时保留在 `@broken-时间/var/lib/`。确认未被其他进程/挂载使用后，把它们迁回新根中的相同路径：

```bash
for recovery_child in portables machines; do
  btrfs subvolume show "$recovery_broken/var/lib/$recovery_child"
  # 仅删除快照产生的空占位目录；非空或失败立即停止。
  rmdir -- "$recovery_top/@/var/lib/$recovery_child"
  mv -- "$recovery_broken/var/lib/$recovery_child" "$recovery_top/@/var/lib/$recovery_child"
done
```

原先隐藏的 `@/.snapshots` 保留在 `@broken-时间/.snapshots`，不覆盖新根的 `/.snapshots` 挂载点。实际 `@snapshots` 和其中所有快照保持原位。不执行 `btrfs subvolume delete`，不递归删除损坏根。Btrfs 的非递归快照行为见 [官方子卷文档](https://btrfs.readthedocs.io/en/latest/btrfs-subvolume.html)。

按恢复根自己的 fstab 逐一挂载必要数据卷；本机最少需要：

```bash
recovery_root="$recovery_top/@"
mount -t btrfs -o subvol=/@snapshots UUID="$recovery_uuid" "$recovery_root/.snapshots"
mount -t vfat UUID=0DDD-0141 "$recovery_root/efi"
arch-chroot "$recovery_root" /bin/bash
```

在 chroot 中再次核验路径。`grub-probe --target=fs /boot` 应为 btrfs；原有完整快照的 initramfs 不必为了“做一次”强制重建，但若修订了 HOOKS/preset，则逐项构建检查。GRUB EFI 程序和 `/boot/grub` 模块跨版本可能不匹配，因此保存当前 ESP 到独立备份后，用恢复根里的 GRUB 重装到 **同一个专用 `EFI/GRUB` 目录**，不触及 Windows 或 `EFI/ARCH`：

```bash
set -euo pipefail
recovery_efi_backup=/.snapshots/.recovery/before-restore-$(date +%Y%m%d-%H%M%S)
install -d -m 0700 "$recovery_efi_backup"
rsync -rt -- /efi/ "$recovery_efi_backup/"
grub-install --target=x86_64-efi --efi-directory=/efi \
  --boot-directory=/boot --bootloader-id=GRUB --no-nvram
grub-mkconfig -o /boot/grub/grub.cfg
grub-script-check /boot/grub/grub.cfg
rg 'rootflags=|linux|initrd' /boot/grub/grub.cfg
```

正常条目须指向 `/@/boot/...`、`rootflags=subvol=@`；不能指向 `@restore-...`、`@broken-...` 或 `@snapshots/...`。快照子菜单仍须使用各自快照的 boot。若 chroot 下探测得到错误路径，**停止，不重启**，改用直接 `mount -o subvol=/@` 的独立根挂载点重新 chroot 生成并检查。

退出 chroot，`sync`，依次卸载该 chroot 下挂载和顶层挂载，确认成功后重启正常 Arch 条目。检查根可写、`/home` 最新文件、内核模块和 NVIDIA 一致、Pacman 数据库以及用户服务。保留损坏根，直到恢复系统验证和必要的数据取回都完成。

## EFI 文件与启动验收

EFI 分区不能随根快照恢复。手动重装 GRUB 前，可把 Arch ESP `/efi`、`efibootmgr -v` 和分区信息另存备份；不要写入 Windows 的 p1 ESP，也不要用 `--removable` 覆盖未知的默认 EFI 文件。原有迁移备份仍在独立 `@snapshots` 内，位置见本机记录。

当前快照还保存着创建时的旧 TUI 和已撤销检查配置。正式恢复它们会同时恢复那些文件；这不表示当前系统又启用了额外检查，用户可按恢复后的实际配置自行处理。

真实启动验收可由用户逐项进行：

| 项目 | 核验内容 |
| --- | --- |
| 正常启动 | 从新 EFI 入口进入可写 `@`，`/boot` 在 Btrfs、ESP 在 `/efi`，驱动正常 |
| 快照启动 | 运行的根、内核及模块对应选定快照，overlay 生效 |
| NVIDIA 回滚 | 快照中的模块与内核、用户态驱动匹配，`nvidia-smi` 正常 |
| 正式恢复 | 恢复为可写 `@` 后重启正常，用户最新文件和其他子卷仍保留 |
| Windows | 原 Windows 入口启动正常 |

若自行演练当前内核或 initramfs 丢失，先验证选定的救援快照确实能启动并写下恢复路径；每次只临时改名一个文件，不删除。快照环境的 `/boot` 是临时 overlay，修复当前系统时应挂载 Btrfs 顶层并操作其 `@/boot`。不能在隐藏当前文件后重新生成当前 GRUB 菜单。

磁盘硬件损坏、严重文件系统损坏及 EFI 整体失效仍需独立备份和外部救援。相关原生工具资料：[Btrfs 子卷文档](https://btrfs.readthedocs.io/en/latest/btrfs-subvolume.html)、[efibootmgr 手册](https://man.archlinux.org/man/efibootmgr.8.en)。
