#!/bin/bash
# Snapper 快照管理工具。快照由用户手动创建、删除和清理。
# 打开菜单不会创建或删除快照。

set -o pipefail
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
CYAN='\033[0;36m'
PURPLE='\033[0;35m'
NC='\033[0m'
SNAPPER_CONFIG="${SNAPPER_CONFIG:-system}"
MAX_SELECTION=1000

snap() { snapper -c "$SNAPPER_CONFIG" "$@"; }
message() { printf '%b%s%b\n' "$CYAN" "$*" "$NC"; }
success_message() { printf '%b✓ %s%b\n' "$GREEN" "$*" "$NC"; }
error_message() { printf '%b✗ %s%b\n' "$RED" "$*" "$NC"; }
prompt() { printf '%b%s%b' "$YELLOW" "$*" "$NC"; }
section_title() { printf '\n%b[%s]%b\n\n' "$BLUE" "$*" "$NC"; }
pause_menu() { printf '\n'; read -r -p "$(prompt '按 Enter 键返回菜单...')" _ || :; }

check_config() {
    if ! snap list >/dev/null; then
        error_message "无法读取 Snapper 配置 '$SNAPPER_CONFIG'；请检查权限、挂载和 Snapper 服务。" >&2
        message '不会自动 create-config，以免破坏现有 /.snapshots 结构。' >&2
        return 1
    fi
}

show_menu() {
    if [[ -t 1 ]]; then clear; fi
    printf '%b╔════════════════════════════════════════╗%b\n' "$PURPLE" "$NC"
    printf '%b║          %bSnapper 快照管理工具%b          ║%b\n' "$PURPLE" "$CYAN" "$PURPLE" "$NC"
    printf '%b╠════════════════════════════════════════╣%b\n' "$PURPLE" "$NC"
    printf '%b║                                        ║%b\n' "$PURPLE" "$NC"
    menu_item 1 '列出所有快照' 23
    menu_item 2 '创建新快照' 25
    menu_item 3 '删除快照' 27
    menu_item 4 '清理自动快照' 23
    menu_item 5 '更新 GRUB 菜单' 21
    menu_item 0 '退出' 31
    printf '%b║                                        ║%b\n' "$PURPLE" "$NC"
    printf '%b╚════════════════════════════════════════╝%b\n\n' "$PURPLE" "$NC"
}

menu_item() {
    # 按终端显示宽度补齐：中文占两列，边框内部固定为 40 列。
    printf '%b║%b  %b%s%b) %s%*s%b║%b\n' \
        "$PURPLE" "$NC" "$GREEN" "$1" "$NC" "$2" "$3" '' "$PURPLE" "$NC"
}

list_snapshots() {
    local csv
    csv=$(snap --csvout --no-headers list --columns number,type,cleanup,date,description) || return 1
    printf '\n%b═══════════════════════════════════════════════════════════════%b\n' "$BLUE" "$NC"
    printf '%b                    Snapper 快照列表%b\n' "$CYAN" "$NC"
    printf '%b═══════════════════════════════════════════════════════════════%b\n' "$BLUE" "$NC"
    printf '%s\n' "$csv" | python3 -c '
import csv, re, sys, unicodedata
colors = {"single": "\033[0;32m", "pre": "\033[0;36m", "post": "\033[0;34m"}
reset, yellow, green = "\033[0m", "\033[1;33m", "\033[0;32m"
def cell(value, width):
    value = " ".join(value.split())
    value = "".join(c for c in value if not unicodedata.category(c).startswith("C"))
    size = sum(0 if unicodedata.combining(c) else 2 if unicodedata.east_asian_width(c) in "WF" else 1 for c in value)
    return value + " " * max(0, width - size)
try:
    rows = list(csv.reader(sys.stdin, strict=True))
    if not rows or any(len(row) != 5 or not re.fullmatch(r"[0-9]+[-+*]?", row[0].strip()) for row in rows):
        raise ValueError("快照列表格式异常")
    widths = (8, 12, 12, 26)
    def line(values):
        return " ".join(cell(value, width) for value, width in zip(values, widths)) + " " + cell(values[4], 0)
    print(yellow + line(("编号", "类型", "清理策略", "创建时间", "描述")) + reset)
    print("─" * 96)
    for num, kind, cleanup, date, desc in rows:
        print(colors.get(kind, reset) + line((num, kind, cleanup or "manual", date, desc)) + reset)
    print("─" * 96)
    total = sum(int(re.sub(r"[-+*]$", "", row[0])) != 0 for row in rows)
    print(green + f"总计: {total} 个快照（不含当前系统）" + reset)
except (ValueError, csv.Error) as error:
    print(f"读取快照列表失败：{error}", file=sys.stderr)
    sys.exit(1)
'
}

create_snapshot() {
    local description snapshot_id
    section_title '创建新快照'
    read -r -p "$(prompt '请输入快照描述（可选，直接回车使用默认）: ')" description || return 1
    description=${description:-"手动备份 $(date '+%Y-%m-%d %H:%M:%S')"}
    printf '\n%b正在创建快照...%b\n' "$YELLOW" "$NC"
    printf '描述: %b%s%b\n' "$GREEN" "$description" "$NC"
    if ! snapshot_id=$(snap create --type single --print-number \
        --cleanup-algorithm '' --description "$description"); then
        error_message '创建失败。' >&2
        return 1
    fi
    if [[ ! $snapshot_id =~ ^[1-9][0-9]*$ ]]; then
        error_message 'Snapper 返回了异常编号；请检查快照列表，不要猜测最新编号。' >&2
        return 1
    fi
    printf '\n'
    success_message '快照创建成功！'
    printf '快照编号: %b#%s%b\n' "$YELLOW" "$snapshot_id" "$NC"
    message '可选择菜单 5 同步快照启动菜单。'
}

# CSV 会引用包含逗号的 userdata；Bash IFS 还会吞掉空 cleanup，因此用 CSV 解析器。
# 只限制当前/默认快照，不用清理策略或旧保护标签阻止用户明确删除。
# 输出：编号、是否当前/默认快照。读取或解析失败时拒绝删除。
snapshot_metadata() {
    local csv
    csv=$(snap --csvout --no-headers list --columns number,cleanup,userdata) || return 1
    printf '%s\n' "$csv" | python3 -c '
import csv, re, sys
try:
    rows = []
    seen = set()
    for row in csv.reader(sys.stdin, strict=True):
        if len(row) != 3:
            raise ValueError("快照 CSV 列数异常")
        match = re.fullmatch(r"([0-9]+)([-+*]?)", row[0].strip())
        if not match:
            raise ValueError("快照编号异常")
        num = int(match[1])
        if num in seen:
            raise ValueError("快照编号重复")
        seen.add(num)
        reserved = num == 0 or bool(match[2])
        rows.append(f"{num}\t{int(reserved)}")
    if not rows:
        raise ValueError("快照列表为空")
    print("\n".join(rows))
except (ValueError, csv.Error) as error:
    print(f"拒绝删除：{error}", file=sys.stderr)
    sys.exit(1)
'
}

normalize_id() {
    [[ $1 =~ ^[0-9]{1,10}$ ]] || return 1
    NORMALIZED_ID=$((10#$1))
    (( NORMALIZED_ID > 0 && NORMALIZED_ID <= 4294967295 ))
}

# 限制 ID 长度、范围长度和总量；10# 确保 008 不会作为八进制解释。
parse_snapshot_selection() {
    local normalized=${1//,/ } token start end id
    local -a tokens=()
    local -A seen=()
    PARSED_SNAPSHOT_IDS=()
    INVALID_SNAPSHOT_TOKENS=()
    read -r -a tokens <<< "$normalized"
    for token in "${tokens[@]}"; do
        if [[ $token =~ ^([0-9]+)-([0-9]+)$ ]]; then
            local first=${BASH_REMATCH[1]} last=${BASH_REMATCH[2]}
            if ! normalize_id "$first"; then
                INVALID_SNAPSHOT_TOKENS+=("$token"); continue
            fi
            start=$NORMALIZED_ID
            if ! normalize_id "$last"; then
                INVALID_SNAPSHOT_TOKENS+=("$token"); continue
            fi
            end=$NORMALIZED_ID
        elif normalize_id "$token"; then
            start=$NORMALIZED_ID
            end=$NORMALIZED_ID
        else
            INVALID_SNAPSHOT_TOKENS+=("$token"); continue
        fi
        if (( start > end || end - start + 1 > MAX_SELECTION )); then
            INVALID_SNAPSHOT_TOKENS+=("$token"); continue
        fi
        for ((id = start; id <= end; id++)); do
            if [[ ! ${seen[$id]+present} ]]; then
                if (( ${#PARSED_SNAPSHOT_IDS[@]} >= MAX_SELECTION )); then
                    INVALID_SNAPSHOT_TOKENS+=("超出 $MAX_SELECTION 个编号限制")
                    return 1
                fi
                PARSED_SNAPSHOT_IDS+=("$id")
                seen[$id]=1
            fi
        done
    done
    (( ${#INVALID_SNAPSHOT_TOKENS[@]} == 0 && ${#PARSED_SNAPSHOT_IDS[@]} > 0 ))
}

read_selection() {
    local selection
    read -r -p "$(prompt '快照编号（支持 12 15 18-25 或 12,15,18-25）: ')" selection || return 1
    if ! parse_snapshot_selection "$selection"; then
        error_message "编号无效：${INVALID_SNAPSHOT_TOKENS[*]:-未输入编号}。未执行修改。" >&2
        return 1
    fi
}

validate_deletion() {
    local metadata id reserved chosen
    local -A allowed=()
    metadata=$(snapshot_metadata) || return 1
    while IFS=$'\t' read -r id reserved; do
        if [[ $reserved == 0 ]]; then allowed[$id]=1; fi
    done <<< "$metadata"
    for chosen in "$@"; do
        if [[ ! ${allowed[$chosen]+present} ]]; then
            error_message "拒绝删除 #$chosen：不存在，或是当前/默认快照。" >&2
            return 1
        fi
    done
}

delete_snapshot() {
    local reply
    section_title '删除快照'
    list_snapshots || return 1
    read_selection || return 1
    validate_deletion "${PARSED_SNAPSHOT_IDS[@]}" || return 1
    message "将删除：${PARSED_SNAPSHOT_IDS[*]}"
    read -r -p "$(prompt '确认删除这些快照？(y/n): ')" reply || return 1
    [[ $reply =~ ^[Yy]$ ]] || { message '已取消删除。'; return 0; }
    # 确认期间当前/默认快照可能变化，重新检查。
    validate_deletion "${PARSED_SNAPSHOT_IDS[@]}" || return 1
    snap delete --sync "${PARSED_SNAPSHOT_IDS[@]}" || return 1
    success_message "已删除 ${#PARSED_SNAPSHOT_IDS[@]} 个快照: ${PARSED_SNAPSHOT_IDS[*]}"
    message '请选择菜单 5 更新快照启动菜单。'
}

cleanup_auto_snapshots() {
    local reply
    section_title '清理自动快照'
    message '按 Snapper 的自动快照保留策略清理。'
    snap get-config || return 1
    message '将按上方配置执行 timeline 和 number 清理。'
    read -r -p "$(prompt '确认清理自动快照？(y/n): ')" reply || return 1
    [[ $reply =~ ^[Yy]$ ]] || { message '已取消清理。'; return 0; }
    snap cleanup timeline || return 1
    snap cleanup number || return 1
    success_message '已按保留策略清理。'
}

update_grub_menu() {
    local cfg=/boot/grub/grub.cfg candidate
    section_title '更新 GRUB 菜单'
    printf '%b正在更新快照启动菜单...%b\n' "$YELLOW" "$NC"
    if [[ -d /boot/grub2 ]]; then cfg=/boot/grub2/grub.cfg; fi
    command -v grub-mkconfig >/dev/null && command -v grub-script-check >/dev/null || {
        error_message '缺少 grub-mkconfig / grub-script-check。' >&2; return 1;
    }
    candidate=$(mktemp "${cfg}.manager.XXXXXX") || return 1
    if ! grub-mkconfig -o "$candidate" || ! grub-script-check "$candidate"; then
        rm -f -- "$candidate"
        error_message '菜单生成或语法检查失败，未替换主 grub.cfg。' >&2
        return 1
    fi
    chmod 600 "$candidate" && mv -f -- "$candidate" "$cfg" && sync -f "${cfg%/*}" || return 1
    success_message 'GRUB 菜单已更新。'
    message '仍需实际启动验证。'
}

main() {
    local dependency choice
    for dependency in snapper python3; do
        command -v "$dependency" >/dev/null || { error_message "缺少依赖：$dependency" >&2; return 1; }
    done
    if (( EUID != 0 )); then
        exec sudo -- env "SNAPPER_CONFIG=$SNAPPER_CONFIG" bash "$(readlink -f "${BASH_SOURCE[0]}")" "$@"
    fi
    check_config || return 1
    while true; do
        show_menu
        read -r -p "$(prompt '请选择操作 [0-5]: ')" choice || break
        case "$choice" in
            1) list_snapshots ;;
            2) create_snapshot ;;
            3) delete_snapshot ;;
            4) cleanup_auto_snapshots ;;
            5) update_grub_menu ;;
            0) printf '\n'; success_message '再见！'; return 0 ;;
            *) error_message '无效选项，请重新选择。' ;;
        esac
        pause_menu
    done
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then main "$@"; fi
