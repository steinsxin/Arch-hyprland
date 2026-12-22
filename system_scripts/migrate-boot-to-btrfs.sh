#!/usr/bin/env bash
# 本机专用：保留 EFI/ARCH，建立 Btrfs /boot + 新 EFI/GRUB。
# 默认只检查；--apply 才写系统。不会重启、格式化、删除旧启动文件或改变 BootOrder。
set -Eeuo pipefail
export LC_ALL=C
ROOT_UUID=bcf0874b-f787-47fa-8bbc-141aed74bc7a
ESP_UUID=0DDD-0141
KERNEL=7.3.9-arch1-1
BACKUP_ROOT=/.snapshots/.recovery
die() { printf '错误：%s\n' "$*" >&2; exit 1; }
[[ ${1:---check} == --check || ${1:-} == --apply ]] || die '用法：sudo bash migrate-boot-to-btrfs.sh [--check|--apply]'
(( EUID == 0 )) || die '请以 root 运行（检查也需要读取 Snapper 配置）。'
for command in findmnt btrfs snapper rsync grub-install grub-mkconfig grub-script-check mkinitcpio lsinitcpio efibootmgr python3 sfdisk dkms modinfo cmp pgrep mountpoint flock systemctl; do
    command -v "$command" >/dev/null || die "缺少 $command"
done
[[ $(findmnt -nro UUID -T /) == "$ROOT_UUID" ]] || die '根分区 UUID 与审查环境不同。'
[[ $(findmnt -nro FSROOT -T /) == /@ ]] || die '只能从正常 @ 根子卷迁移。'
[[ $(findmnt -nro FSTYPE -T /boot) == vfat ]] || die '/boot 已非原 FAT32 布局，请重新检查，不能重复迁移。'
[[ $(findmnt -nro UUID -M /boot) == "$ESP_UUID" ]] || die '/boot 不是预期的 Arch ESP。'
[[ $(findmnt -nro FSROOT -M /.snapshots) == /@snapshots ]] || die '/.snapshots 未挂载独立 @snapshots。'
[[ $(findmnt -nro UUID -M /.snapshots) == "$ROOT_UUID" ]] || die '快照分区 UUID 不符。'
! mountpoint -q /efi || die '/efi 已挂载，请先人工检查。'
[[ ! -d /efi || -z $(find /efi -mindepth 1 -maxdepth 1 -print -quit) ]] || die '/efi 非空。'
[[ ! -e /boot/EFI/GRUB ]] || die 'EFI/GRUB 已存在，不覆盖未知引导程序。'
[[ -s /boot/EFI/ARCH/grubx64.efi ]] || die '缺少要保留的 EFI/ARCH 引导文件。'
! pgrep -x pacman >/dev/null || die 'Pacman 正在运行。'
! pgrep -x mkinitcpio >/dev/null || die 'mkinitcpio 正在运行。'
[[ ! -e /var/lib/pacman/db.lck ]] || die 'Pacman 锁仍存在；查明是否中断事务，不能直接忽略。'
for path in /usr/lib/modules /var/lib/pacman /etc; do
    [[ $(btrfs inspect-internal rootid "$path") == "$(btrfs inspect-internal rootid /)" ]] || die "$path 不在根快照范围。"
done
[[ $(<"/usr/lib/modules/$KERNEL/pkgbase") == linux ]] || die '预期 linux 内核不存在。'
cmp -s "/usr/lib/modules/$KERNEL/vmlinuz" /boot/vmlinuz-linux || die '当前内核与包内内核不一致。'
[[ -s /usr/lib/initcpio/install/sd-volatile ]] || die 'mkinitcpio 缺 sd-volatile。'
[[ $(modinfo -k "$KERNEL" -F vermagic nvidia) == "$KERNEL "* ]] || die '当前内核 NVIDIA 模块尚未补齐。'
dkms status -k "$KERNEL" | grep -Eq '^nvidia/[^,]+, .*: installed$' || die 'NVIDIA DKMS 尚未安装成功。'
(( $(df -B1 --output=avail / | tail -1) > 4294967296 )) || die 'Btrfs 可用空间不足 4 GiB。'
[[ $(snapper -c system get-config | awk '$1 == "SUBVOLUME" {print $3}') == / ]] || die 'Snapper system 配置不对应根目录。'
# 所有能提前识别的配置冲突都在卸载 /boot 之前失败。
python3 - <<'PY'
import pathlib, re
entries = [line.split() for line in pathlib.Path('/etc/fstab').read_text().splitlines()
           if line.strip() and not line.lstrip().startswith('#')]
boots = [entry for entry in entries if len(entry) >= 2 and entry[1] == '/boot']
if len(boots) != 1 or len(boots[0]) < 6 or boots[0][0] != 'UUID=0DDD-0141' or boots[0][2] != 'vfat':
    raise SystemExit('fstab 必须恰好存在一条预期 Arch ESP 的 /boot 记录')
if any(len(entry) >= 2 and entry[1] == '/efi' for entry in entries):
    raise SystemExit('fstab 已有 /efi 记录，需要人工合并')
hooks = re.findall(r'^HOOKS=\(([^\n]*)\)', pathlib.Path('/etc/mkinitcpio.conf').read_text(), re.M)
if len(hooks) != 1 or 'systemd' not in hooks[0].split() or any(h in hooks[0].split() for h in ('encrypt', 'sd-encrypt')):
    raise SystemExit('需要人工检查：仅支持单行 HOOKS 的非加密 systemd initramfs')
if re.search(r'^GRUB_BTRFS_SNAPSHOT_KERNEL_PARAMETERS=', pathlib.Path('/etc/default/grub-btrfs/config').read_text(), re.M):
    raise SystemExit('已有快照内核参数，需要在迁移前人工合并')
PY
printf '检查通过。将迁移 Arch ESP %s 的挂载点 /boot -> /efi，保留 EFI/ARCH，新增 EFI/GRUB。\n' "$ESP_UUID"
[[ ${1:---check} == --apply ]] || exit 0

exec 9>/run/recovery-migration.lock
flock -n 9 || die '另一迁移进程正在运行。'
stamp=$(date +%Y%m%d-%H%M%S)
backup="$BACKUP_ROOT/migration-$stamp"
install -d -m 700 "$backup"
pacman_lock_identity=''
timeline_was_active=0
daemon_was_active=0
migration_complete=0
migration_exit() {
    local status=$?
    trap - EXIT
    set +e
    # 只删除本次创建的同一个 inode，绝不移除其他进程后来创建的锁。
    if [[ -n $pacman_lock_identity ]]; then
        if ! python3 - "$pacman_lock_identity" <<'PY'
import os, sys
path = '/var/lib/pacman/db.lck'
expected = tuple(map(int, sys.argv[1].split(':')))
try:
    actual = os.stat(path, follow_symlinks=False)
except FileNotFoundError:
    raise SystemExit(0)
if (actual.st_dev, actual.st_ino) != expected:
    raise SystemExit('Pacman 锁 inode 已变化，保留该锁，请人工检查')
os.unlink(path)
PY
        then
            status=1
        fi
    fi
    if (( migration_complete == 1 && status == 0 )); then
        if (( timeline_was_active == 1 )); then
            systemctl start snapper-timeline.timer || status=1
        fi
    fi
    if (( migration_complete == 1 && status == 0 )); then
        printf 'completed; boot verification pending\n' > "$backup/migration-state.txt"
    else
        printf 'incomplete; exit=%s; timeline_was_active=%s; grub_btrfsd_was_active=%s\n' \
            "$status" "$timeline_was_active" "$daemon_was_active" > "$backup/migration-state.txt"
        printf '迁移未完整结束，状态保存在 %s；不要直接重启。\n' "$backup/migration-state.txt" >&2
    fi
    sync -f "$backup"
    exit "$status"
}
trap migration_exit EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP
trap 'printf "迁移在第 %s 行停止。备份：%s。请先检查挂载、fstab 和两个 EFI 入口，勿直接重启。\n" "$LINENO" "$backup" >&2' ERR
pacman_lock_identity=$(python3 - "$$" <<'PY'
import os, sys
path = '/var/lib/pacman/db.lck'
try:
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o644)
except FileExistsError:
    raise SystemExit('Pacman 锁已出现，拒绝与包事务并行迁移')
try:
    stat = os.fstat(fd)
    print(f'{stat.st_dev}:{stat.st_ino}', flush=True)
    os.write(fd, f'recovery-migration pid={sys.argv[1]}\n'.encode())
    os.fsync(fd)
finally:
    os.close(fd)
PY
)
printf 'running; pid=%s\n' "$$" > "$backup/migration-state.txt"
printf '%s\n' "$pacman_lock_identity" > "$backup/pacman-lock-identity.txt"
if systemctl is-active --quiet snapper-timeline.timer; then
    timeline_was_active=1
    printf 'active\n' > "$backup/snapper-timeline.timer.before"
    systemctl stop snapper-timeline.timer
else
    printf 'inactive\n' > "$backup/snapper-timeline.timer.before"
fi
if systemctl is-active --quiet grub-btrfsd.service; then
    daemon_was_active=1
    printf 'active\n' > "$backup/grub-btrfsd.service.before"
    systemctl stop grub-btrfsd.service
else
    printf 'inactive\n' > "$backup/grub-btrfsd.service.before"
fi
rsync -rt -- /boot/ "$backup/boot/"
cp -a -- /etc/fstab /etc/mkinitcpio.conf /etc/mkinitcpio.d /etc/default/grub /etc/default/grub-btrfs "$backup/"
efibootmgr -v > "$backup/efibootmgr.txt"
sfdisk --dump /dev/nvme0n1 > "$backup/partition-table.sfdisk"
btrfs subvolume list / > "$backup/subvolumes.txt"
sync -f "$backup"

# 构建完整候选 /boot 后才切换挂载；任何构建失败不会动原 ESP 的内核。
stage=$(mktemp -d /boot.btrfs-stage.XXXXXX)
chmod 755 "$stage"
printf '%s\n' "$stage" > "$backup/staged-boot.txt"
rsync -rt --exclude='/EFI/' -- /boot/ "$stage/"
python3 - <<'PY'
import pathlib, re
p = pathlib.Path('/etc/mkinitcpio.conf')
s = p.read_text()
matches = list(re.finditer(r'^HOOKS=\(([^\n]*)\)', s, re.M))
if len(matches) != 1:
    raise SystemExit('需要人工检查 HOOKS 配置')
m = matches[0]
hooks = m[1].split()
if 'systemd' not in hooks or 'sd-encrypt' in hooks or 'encrypt' in hooks:
    raise SystemExit('此脚本只适用于已检查的非加密 systemd initramfs')
if 'sd-volatile' not in hooks:
    hooks.append('sd-volatile')
p.write_text(s[:m.start()] + 'HOOKS=(' + ' '.join(hooks) + ')' + s[m.end():])
PY
if [[ ! -s /etc/mkinitcpio.d/linux.preset ]]; then
    sed 's/%PKGBASE%/linux/g' /usr/share/mkinitcpio/hook.preset | install -m 644 /dev/stdin /etc/mkinitcpio.d/linux.preset
fi
mkinitcpio -k "$KERNEL" -g "$stage/initramfs-linux.img" > "$backup/mkinitcpio.log" 2>&1
lsinitcpio -a "$stage/initramfs-linux.img" > "$backup/initramfs-analysis.txt"
grep -Fq "Kernel: $KERNEL" "$backup/initramfs-analysis.txt" || die '新 initramfs 内核版本不符。'
lsinitcpio -l "$stage/initramfs-linux.img" > "$backup/initramfs-files.txt"
grep -q 'usr/lib/systemd/systemd-volatile-root$' "$backup/initramfs-files.txt" || die '新 initramfs 缺少 volatile-root。'
grep -Eq '/overlay\.ko(\.(zst|xz|gz))?$' "$backup/initramfs-files.txt" || die '新 initramfs 缺少 overlay 模块。'
sync -f "$stage"

install -d -m 755 /efi
umount /boot
# 原根目录中被 ESP 遮住的 /boot 也保留，不丢弃其内容。
[[ ! -L /boot ]] || die '底层 /boot 为符号链接，停止。'
[[ $(btrfs inspect-internal rootid /boot) == "$(btrfs inspect-internal rootid /)" ]] || die '底层 /boot 为独立子卷，停止。'
mv -- /boot "/boot.before-migration-$stamp"
mv -- "$stage" /boot
mount -t vfat "UUID=$ESP_UUID" /efi
python3 - <<'PY'
import os, pathlib
p = pathlib.Path('/etc/fstab')
lines, changed = [], 0
for line in p.read_text().splitlines(keepends=True):
    fields = line.split()
    if fields and not line.lstrip().startswith('#') and len(fields) >= 3 and fields[1] == '/boot':
        if fields[0] != 'UUID=0DDD-0141' or fields[2] != 'vfat':
            raise SystemExit('fstab /boot 配置发生变化，停止')
        fields[1] = '/efi'
        line = '\t'.join(fields) + '\n'
        changed += 1
    lines.append(line)
if changed != 1:
    raise SystemExit('fstab 必须恰好存在一条 /boot 配置')
tmp = p.with_name('fstab.recovery-new')
tmp.write_text(''.join(lines))
tmp.chmod(0o644)
os.replace(tmp, p)
PY
findmnt --verify --verbose > "$backup/fstab-verify.txt" 2>&1
[[ $(findmnt -nro FSROOT -T /boot) == /@ ]] || die '迁移后 /boot 未位于 @。'
[[ $(btrfs inspect-internal rootid /boot) == "$(btrfs inspect-internal rootid /usr/lib/modules)" ]] || die '内核与模块范围不一致。'

# 当前 root 菜单保持普通可写启动；只有快照条目开启临时 RAM overlay。
python3 - <<'PY'
import pathlib, re
for name in ('/etc/default/grub', '/etc/default/grub-btrfs/config'):
    p = pathlib.Path(name)
    s = re.sub(r'^GRUB_BTRFS_OVERRIDE_BOOT_PARTITION_DETECTION=.*$', '# Boot now resides in root Btrfs subvolume.', p.read_text(), flags=re.M)
    if name.endswith('/config'):
        if re.search(r'^GRUB_BTRFS_SNAPSHOT_KERNEL_PARAMETERS=', s, re.M):
            raise SystemExit('已有快照内核参数，需要人工合并')
        s += '\nGRUB_BTRFS_SNAPSHOT_KERNEL_PARAMETERS="systemd.volatile=overlay"\n'
    p.write_text(s)
PY
grub-install --target=x86_64-efi --efi-directory=/efi --boot-directory=/boot --bootloader-id=GRUB --no-nvram > "$backup/grub-install.log" 2>&1
grub-mkconfig -o /boot/grub/grub.cfg > "$backup/grub-mkconfig.log" 2>&1
grub-script-check /boot/grub/grub.cfg
snap=$(snapper -c system create --type single --print-number --cleanup-algorithm '' --userdata protected=yes --description 'Btrfs boot migration baseline; boot test required')
[[ $snap =~ ^[1-9][0-9]*$ ]] || die '无法确认新快照编号。'
printf '%s\n' "$snap" > "$backup/baseline-snapshot.txt"
grub-mkconfig -o /boot/grub/grub.cfg >> "$backup/grub-mkconfig.log" 2>&1
grub-script-check /boot/grub/grub.cfg
grub-script-check /boot/grub/grub-btrfs.cfg
python3 - "$snap" <<'PY'
import pathlib, shlex, sys
number = sys.argv[1]
cfg = pathlib.Path('/boot/grub/grub-btrfs.cfg').read_text()
prefix = f'/@snapshots/{number}/snapshot/boot/'
kernel = False
for line in cfg.splitlines():
    words = shlex.split(line)
    if words and words[0] in ('linux', 'linuxefi') and f'subvol=@snapshots/{number}/snapshot' in line.replace('"', ''):
        if not words[1].startswith(prefix) or 'systemd.volatile=overlay' not in words:
            raise SystemExit('快照菜单仍依赖外部内核或未启用 overlay')
        kernel = True
if not kernel or f'"{prefix}initramfs-linux.img"' not in cfg:
    raise SystemExit('快照缺少独立内核/initramfs入口')
PY
sync -f /boot
sync -f /efi
# 创建入口但不更改 BootOrder / BootNext；首次启动验证后再切换默认项。
efibootmgr --create-only --disk /dev/nvme0n1 --part 6 --label 'Arch Btrfs snapshots' --loader '\EFI\GRUB\grubx64.efi' > "$backup/efibootmgr-new.txt"
migration_complete=1
printf '迁移已完成，尚未经过实际重启验证。备份：%s；受保护基线快照：%s。\n' "$backup" "$snap"
printf '固件启动菜单中选择 Arch Btrfs snapshots；旧 ARCH 和 Windows 入口均保留。\n'
