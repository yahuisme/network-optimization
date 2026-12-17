#!/usr/bin/env bash

# ==============================================================================
# Linux TCP/IP & BBR 智能优化脚本
#
# 版本: v26.12.17
# ==============================================================================

# --- 脚本版本号定义 ---
SCRIPT_VERSION="v26.12.17"

set -Eeuo pipefail

# --- 颜色定义 ---
GREEN=$'\033[0;32m'
RED=$'\033[0;31m'
YELLOW=$'\033[1;33m'
BOLD=$'\033[1m'
NC=$'\033[0m'
BBR_AVAILABLE=false

# --- 统一输出样式 ---

success() { printf '  %b✔%b %s\n' "$GREEN" "$NC" "$1"; }
warning() { printf '  %b⚠%b %s\n' "$YELLOW" "$NC" "$1" >&2; }
error() { printf '  %b✗%b %s\n' "$RED" "$NC" "$1" >&2; }

section() {
    printf '\n%b%s%b\n' "$BOLD" "$1" "$NC"
}
step() { printf '  ▸ %s/%s %s\n' "$1" "$2" "$3"; }


# --- 配置文件路径 ---
CONF_FILE="/etc/sysctl.d/99-network-optimization.conf"
SYSCTL_DIRS=(/etc/sysctl.d /run/sysctl.d /usr/local/lib/sysctl.d /usr/lib/sysctl.d /lib/sysctl.d)
SYSCTL_MAIN="/etc/sysctl.conf"
SWAP_FILE="/swapfile"

# --- 系统信息检测函数 ---
get_system_info() {
    if ! TOTAL_MEM=$(LC_ALL=C free -m | awk '/^Mem:/{print $2}') ||
       ! CPU_CORES=$(nproc) || [[ ! "$TOTAL_MEM" =~ ^[1-9][0-9]*$ || ! "$CPU_CORES" =~ ^[1-9][0-9]*$ ]]; then
        error "无法读取有效的系统内存或 CPU 核心数，未应用优化。"
        return 1
    fi
    
    if command -v systemd-detect-virt >/dev/null 2>&1; then
        VIRT_TYPE=$(systemd-detect-virt) || VIRT_TYPE=${VIRT_TYPE:-unknown}
    elif grep -q -i "hypervisor" /proc/cpuinfo; then
        VIRT_TYPE="KVM/VMware"
    else
        VIRT_TYPE="Physical/Unknown"
    fi

    section "系统信息检测"
    printf '%b\n' "  内存大小：${TOTAL_MEM}MB"
    printf '%b\n' "  CPU 核心数：${CPU_CORES}"
    printf '%b\n' "  虚拟化类型：${VIRT_TYPE}"
    calculate_parameters
    printf '%b\n' "  优化档位：${VM_TIER}"
}

# --- 动态参数计算函数 (针对转发业务调整) ---
calculate_parameters() {
    # 基础连接数设置 - 代理服务器需要更多的连接跟踪
    if [ "$TOTAL_MEM" -le 512 ]; then
        VM_TIER="入门级(≤512MB)"
        BUFFER_MAX="8388608"    # 8MB
        SOMAXCONN="4096"
        FILE_MAX="131072"
        CONNTRACK_MAX="32768"
    elif [ "$TOTAL_MEM" -le 1024 ]; then
        VM_TIER="基础级(1GB)"
        BUFFER_MAX="16777216"   # 16MB
        SOMAXCONN="8192"
        FILE_MAX="262144"
        CONNTRACK_MAX="65536"
    elif [ "$TOTAL_MEM" -le 4096 ]; then
        VM_TIER="进阶级(1GB-4GB)"
        BUFFER_MAX="33554432"   # 32MB
        SOMAXCONN="16384"
        FILE_MAX="524288"
        CONNTRACK_MAX="131072"
    else
        VM_TIER="专业级(>4GB)"
        # 限制最大缓冲区，避免单连接吃光内存，注重并发总量
        BUFFER_MAX="67108864"    # 64MB
        SOMAXCONN="32768"
        FILE_MAX="1048576"
        CONNTRACK_MAX="262144"
    fi
}

# --- 预检查函数 ---
require_root() {
    if [[ $(id -u) -ne 0 ]]; then
        error "必须使用 root 权限运行。"
        exit 1
    fi
}

sysctl_supported() {
    [[ -e "/proc/sys/${1//./\/}" ]]
}

pre_flight_checks() {
    require_root
    # 加载必要的内核模块 (尤其是连接跟踪和BBR)
    modprobe nf_conntrack >/dev/null 2>&1 || true
    modprobe tcp_bbr >/dev/null 2>&1 || true
    if grep -qw bbr /proc/sys/net/ipv4/tcp_available_congestion_control 2>/dev/null; then
        BBR_AVAILABLE=true
    else
        warning "当前内核不支持 BBR，将跳过 BBR 配置。"
    fi
}

# --- 配置写入函数 ---
add_conf() {
    local key="$1"
    local value="$2"
    local comment="$3"
    if ! sysctl_supported "$key"; then
        return 0
    fi
    {
        printf '# %s\n' "$comment" || return 1
        printf '%s = %s\n\n' "$key" "$value"
    } >> "$CONF_WRITE_FILE"
}

# --- 备份管理 ---
list_backups() {
    find "${CONF_FILE%/*}" -maxdepth 1 -type f \
        -name "${CONF_FILE##*/}.bak_*" -printf '%T@ %p\0' \
        | sort -z -nr | cut -z -d' ' -f2-
}

manage_backups() {
    local source="$1" staged backup inventory rc=0
    staged=$(mktemp "${CONF_FILE}.archive.XXXXXX") || return 1
    backup="${CONF_FILE}.bak_${staged##*.}"
    # Publish only complete backups, without clobbering an older copy.
    if ! cp -- "$source" "$staged" || ! ln -T -- "$staged" "$backup"; then
        rm -f -- "$staged"
        return 1
    fi
    rm -f -- "$staged" || return 1
    inventory=$(mktemp "${CONF_FILE}.inventory.XXXXXX") || return 1
    # Complete the inventory before deleting anything; pipefail alone would
    # still let xargs delete records produced by a failing find.
    if list_backups > "$inventory"; then
        # NUL-delimited names tolerate whitespace; keep the newest three.
        tail -z -n +4 -- "$inventory" | xargs -0 -r rm -f -- || rc=1
    else
        rc=1
    fi
    rm -f -- "$inventory" || rc=1
    return "$rc"
}

# Rewrite exact assignments only. procps swaps dots/slashes when dot comes first.
# Preserve all unmatched assignments, including globs, without expanding them.
neutralize_sysctl() {
    awk -v targets="$targets" '
    function canonical(k, first) {
        first=match(k, /[.\/]/)
        if (first && substr(k,first,1)==".") {
            gsub(/\//, "@", k); gsub(/\./, "/", k); gsub(/@/, ".", k)
        }
        return k
    }
    BEGIN {
        n=split(targets, a, "\n")
        for (i=1;i<=n;i++) { split(a[i], b, "="); managed[canonical(b[1])]=1 }
    }
    {
        line=$0; key=line
        sub(/^[[:space:]]+/, "", key)
        if (key !~ /^[#;]/ && index(key,"=")) {
            sub(/=.*/, "", key); sub(/[[:space:]]+$/, "", key)
            sub(/^-/, "", key)
            if (canonical(key) in managed) { line="# network-optimization disabled: " line; changed=1 }
        }
        print line
    }
    END { if (!changed) exit 3 }' "$1"
}

# Stage all *.conf inputs before touching originals, regardless of basename.
# Real paths deduplicate aliases (including sysctl.conf).
stage_sysctl_takeover() {
    local dir file real output backup
    local -a candidates=()
    local -A seen=()
    for dir in "${SYSCTL_DIRS[@]}"; do
        [[ -d "$dir" ]] || continue
        [[ -r "$dir" && -x "$dir" ]] || return 1
        for file in "$dir"/*.conf; do
            [[ -e "$file" || -L "$file" ]] || continue
            candidates+=("$file")
        done
    done
    if [[ -e "$SYSCTL_MAIN" || -L "$SYSCTL_MAIN" ]]; then candidates+=("$SYSCTL_MAIN"); fi
    for file in "${candidates[@]}"; do
        # A dangling alias has no assignments. Keep the link and scan the rest.
        if [[ -L "$file" && ! -e "$file" ]]; then continue; fi
        real=$(realpath -e -- "$file") || return 1
        [[ "$real" = /dev/null || "$real" = "$config_real" ]] && continue
        [[ ${seen[$real]+yes} ]] && continue
        seen[$real]=1
        [[ -f "$real" && -r "$real" ]] || return 1
        # Unrelated vendor files may live on a read-only mount. Stage in our
        # writable config directory; only changed originals need adjacent backups.
        output=$(mktemp "${CONF_FILE%/*}/${real##*/}.network-stage.XXXXXX") || return 1
        takeover_staged+=("$output")
        local parse_rc=0
        neutralize_sysctl "$real" > "$output" || parse_rc=$?
        [[ "$parse_rc" -eq 3 ]] && continue
        if [[ "$parse_rc" -ne 0 ]]; then
            error "无法解析配置：$file；未接管参数。"
            return 1
        fi
        # awk prints a final newline; retain an original unterminated last line.
        local last_byte
        last_byte=$(tail -c 1 -- "$real") || return 1
        if [[ -n "$last_byte" ]]; then truncate -s -1 -- "$output" || return 1; fi
        backup=$(mktemp "${real}.network-backup.XXXXXX") || return 1
        takeover_backups+=("$backup")
        cp -p -- "$real" "$backup" || return 1
        takeover_files+=("$real")
        takeover_outputs+=("$output")
    done
}

append_swap_fstab_entry() {
    local staged="$1" last_byte
    last_byte=$(tail -c 1 -- "$staged") || return 1
    { { [[ -z "$last_byte" ]] || printf '\n'; } &&
      printf '%s\n' "$SWAP_FILE none swap sw 0 0"; } >> "$staged" || return 1
    # Also reject a retained non-Swap entry with this source.
    awk -v path="$SWAP_FILE" '$1 == path {
        found++; if ($2 != "none" || $3 != "swap" || $4 != "sw" || $5 != 0 || $6 != 0 || NF != 6) invalid=1
    } END { exit (invalid || found != 1) }' "$staged"
}

ensure_swap_fstab_entry() {
    local fstab_real status=0
    fstab_real=$(realpath -e -- /etc/fstab) && [[ -f "$fstab_real" ]] || return 1
    awk -v path="$SWAP_FILE" '
        $1 == path { found++; if ($3 != "swap" || NF < 4 || $4 ~ /(^|,)noauto(,|$)/) invalid=1 }
        END { if (invalid || found > 1) exit 2; if (!found) exit 3 }
    ' "$fstab_real" || status=$?
    case "$status" in
        0) return 0 ;;
        3)
            local staged before after current
            # Detect edits during staging; the final check and rename are not atomic.
            before=$(stat -c '%d:%i:%f:%u:%g:%s:%z' -- "$fstab_real") || return 1
            staged=$(mktemp "${fstab_real}.network.XXXXXX") || return 1
            if ! cp -p -- "$fstab_real" "$staged" || ! append_swap_fstab_entry "$staged" ||
               ! after=$(stat -c '%d:%i:%f:%u:%g:%s:%z' -- "$fstab_real") || [[ "$before" != "$after" ]] ||
               ! current=$(realpath -e -- /etc/fstab) || [[ "$current" != "$fstab_real" ]] ||
               ! mv -fT -- "$staged" "$fstab_real"; then
                error "fstab 已变更或无法写入，未完成 Swap 启动条目修复"
                rm -f -- "$staged"
                return 1
            fi ;;
        *) error "Swap 启动条目冲突或无法读取 /etc/fstab，未修改。"; return 1 ;;
    esac
}

configure_swap() {
    local swap_mb
    if [ "$TOTAL_MEM" -le 512 ]; then
        swap_mb=512
    elif [ "$TOTAL_MEM" -le 1024 ]; then
        swap_mb=1024
    else
        swap_mb=2048
    fi

    # 计算当前总 Swap（含分区与 swapfile）
    local total_bytes=0 current_total_mb size_bytes swap_line swap_sizes managed_active=false
    swap_sizes=$(swapon --show=NAME,SIZE --bytes --noheadings --raw) || return 1
    while IFS= read -r swap_line; do
        [[ -n "$swap_line" ]] || continue
        size_bytes=${swap_line##* }
        [[ "$size_bytes" =~ ^[0-9]+$ ]] || { error "无法读取有效的 Swap 容量，未修改。"; return 1; }
        total_bytes=$((total_bytes + 10#$size_bytes))
        if [[ "${swap_line% *}" = "$SWAP_FILE" ]]; then managed_active=true; fi
    done <<< "$swap_sizes"
    current_total_mb=$(((total_bytes + 524288) / 1048576))

    if [[ "$current_total_mb" -eq "$swap_mb" ]]; then
        if [[ "$managed_active" = true ]]; then ensure_swap_fstab_entry || return 1; fi
        success "现有 Swap 与目标一致（${current_total_mb}MB），保留。"
        return
    fi
    if [[ "$current_total_mb" -gt 0 ]]; then
        warning "Swap 当前 ${current_total_mb}MB，目标 ${swap_mb}MB；将停用全部现有 Swap（含分区），统一改用 /swapfile 及其启动条目。"
    else
        printf '  未检测到 Swap，将创建 %sMiB。\n' "$swap_mb"
    fi

    local available_mb
    available_mb=$(df -Pm / | awk 'NR==2 {print $4}')
    if [[ -z "$available_mb" || "$available_mb" -lt $((swap_mb + 100)) ]]; then
        warning "磁盘空间不足，跳过创建 ${swap_mb}MB Swap。"
        return
    fi

    section "创建 Swap"
    step 1 2 "正在准备 ${swap_mb}MB Swap..."
    # Refuse symlinks, including dangling ones, before creating replacement files.
    if [[ -L "$SWAP_FILE" ]]; then
        error "拒绝替换符号链接：$SWAP_FILE"
        return 1
    fi
    # 保护：/swapfile 存在但未启用时视为用户文件，不覆盖
    if [[ -e "$SWAP_FILE" && "$managed_active" = false ]]; then
        warning "${SWAP_FILE} 已存在但未启用，为避免覆盖用户文件，跳过创建。"
        return
    fi
    local new_swap
    new_swap=$(mktemp "${SWAP_FILE}.new.XXXXXX") || return 1
    # fallocate 失败（如文件系统不支持）时回退 dd
    if ! { command -v fallocate &>/dev/null && fallocate -l "${swap_mb}M" "$new_swap" 2>/dev/null; } && \
       ! dd if=/dev/zero of="$new_swap" bs=1M count="$swap_mb" status=none 2>/dev/null; then
        rm -f -- "$new_swap"
        error "Swap 文件创建失败。"
        return 1
    fi
    if ! chmod 600 "$new_swap"; then
        rm -f -- "$new_swap"
        error "无法设置 Swap 文件权限，已清理残留文件。"
        return 1
    fi
    if ! mkswap "$new_swap" >/dev/null; then
        rm -f -- "$new_swap"
        error "Swap 初始化失败，已清理残留文件。"
        return 1
    fi

    step 2 2 "替换并启用 Swap..."
    local old_swap="" fstab_real fstab_copy fstab_staged fstab_before fstab_now
    local active_list raw_name active_swap failed=0 installed=false
    local priority options entry_source entry_type entry_options option fstab_entries find_rc=0
    local -A swap_options=()
    if ! fstab_real=$(realpath -e -- /etc/fstab) || [[ ! -f "$fstab_real" ]] ||
       ! fstab_before=$(stat -c '%d:%i:%f:%u:%g:%s:%z' -- "$fstab_real"); then
        rm -f -- "$new_swap"
        return 1
    fi
    fstab_copy=$(mktemp "${fstab_real}.network.XXXXXX") || { rm -f -- "$new_swap"; return 1; }
    fstab_staged=$(mktemp "${fstab_real}.network-stage.XXXXXX") || { rm -f -- "$new_swap" "$fstab_copy"; return 1; }
    # Sort lowest priority first; Linux compacts automatic negative priorities
    # on swapoff, so they must be reactivated in reverse order.
    if ! cp -p -- "$fstab_real" "$fstab_copy" || ! cp -p -- "$fstab_copy" "$fstab_staged" ||
       ! sed -E '\|^[[:space:]]*[^#[:space:]][^[:space:]]*[[:space:]]+[^[:space:]]+[[:space:]]+swap([[:space:]]\|$)|d' "$fstab_copy" > "$fstab_staged" ||
       ! append_swap_fstab_entry "$fstab_staged" ||
       ! active_list=$(swapon --show=NAME,PRIO --noheadings --raw | LC_ALL=C sort -k2,2n); then
        rm -f -- "$new_swap" "$fstab_copy" "$fstab_staged"
        error "无法准备 Swap 启动配置或读取活动优先级，未修改。"
        return 1
    fi
    # Resolve fstab UUID/LABEL aliases without activating any inactive entries.
    fstab_entries=$(findmnt --fstab --tab-file "$fstab_copy" --evaluate --noheadings --raw --output SOURCE,FSTYPE,OPTIONS) || find_rc=$?
    if [[ "$find_rc" -gt 1 || ( "$find_rc" -ne 0 && -n "$fstab_entries" ) ]]; then
        rm -f -- "$new_swap" "$fstab_copy" "$fstab_staged"
        return 1
    fi
    while read -r raw_name priority; do
        [[ -n "$raw_name" ]] || continue
        if [[ ! "$priority" =~ ^-?[0-9]+$ ]]; then
            rm -f -- "$new_swap" "$fstab_copy" "$fstab_staged"
            return 1
        fi
        options=""
        while read -r entry_source entry_type entry_options; do
            [[ "$entry_source" = "$raw_name" && "$entry_type" = swap ]] || continue
            local -a entry_parts=()
            IFS=, read -r -a entry_parts <<< "$entry_options"
            for option in "${entry_parts[@]}"; do
                case "$option" in
                    discard|discard=once|discard=pages) options+="${options:+,}$option" ;;
                esac
            done
        done <<< "$fstab_entries"
        swap_options["$raw_name"]=$options
    done <<< "$active_list"
    local signal_rc=0 saved_int saved_term
    saved_int=$(trap -p INT); saved_term=$(trap -p TERM)
    # Defer recovery until the current command's outcome has been recorded.
    trap 'signal_rc=130; failed=1' INT
    trap 'signal_rc=143; failed=1' TERM
    while read -r raw_name priority; do
        [[ -n "$raw_name" ]] || continue
        [[ "$failed" -eq 0 ]] || break
        # Raw output escapes unsafe bytes as \xHH. Decode only for argv.
        printf -v active_swap '%b' "$raw_name"
        if ! swapoff "$active_swap"; then
            failed=1
            break
        fi
    done <<< "$active_list"
    if [[ "$failed" -eq 0 && -e "$SWAP_FILE" ]]; then
        old_swap=$(mktemp "${SWAP_FILE}.old.XXXXXX") || failed=1
        if [[ "$failed" -eq 0 ]]; then
            if ! mv -f -- "$SWAP_FILE" "$old_swap"; then
                # A completed rename may still report interruption. Keep its
                # destination if the original path has already disappeared.
                if [[ -e "$SWAP_FILE" ]]; then rm -f -- "$old_swap"; old_swap=""; fi
                failed=1
            fi
        else
            rm -f -- "$old_swap"
            old_swap=""
        fi
    fi
    if [[ "$failed" -eq 0 ]]; then
        if mv -f -- "$new_swap" "$SWAP_FILE"; then
            installed=true
        else
            [[ -e "$new_swap" || ! -e "$SWAP_FILE" ]] || installed=true
            failed=1
        fi
    fi
    if [[ "$failed" -eq 0 ]] && ! swapon "$SWAP_FILE"; then failed=1; fi
    if [[ "$failed" -eq 0 ]]; then
        local final_swap
        if ! final_swap=$(swapon --show=NAME --noheadings --raw) || [[ "$final_swap" != "$SWAP_FILE" ]]; then failed=1; fi
    fi
    # Check metadata too: cmp misses chmod, chown and identical-content replacements.
    # The final check and rename are not atomic.
    if [[ "$failed" -eq 0 ]] &&
       { [[ "$(realpath -e -- /etc/fstab)" != "$fstab_real" ]] ||
         ! fstab_now=$(stat -c '%d:%i:%f:%u:%g:%s:%z' -- "$fstab_real") || [[ "$fstab_now" != "$fstab_before" ]] ||
         ! cmp -s -- "$fstab_copy" "$fstab_real"; }; then
        warning "fstab 已被其他操作修改或无法读取，保留其内容并恢复活动 Swap。"
        failed=1
    fi
    if [[ "$failed" -eq 0 ]]; then mv -fT -- "$fstab_staged" "$fstab_real" || failed=1; fi
    if [[ "$failed" -ne 0 ]]; then
        # Never unlink a file that may still be active; recover independent items.
        local now_active swap_path_safe=true recovery_failed=false
        if [[ "$installed" = true ]]; then
            if ! now_active=$(swapon --show=NAME --noheadings --raw); then
                error "无法确认 Swap 状态；保留恢复文件：$old_swap $fstab_copy"
                swap_path_safe=false
            elif grep -Fxq "$SWAP_FILE" <<< "$now_active" && ! swapoff "$SWAP_FILE" &&
                 { ! now_active=$(swapon --show=NAME --noheadings --raw) || grep -Fxq "$SWAP_FILE" <<< "$now_active"; }; then
                # swapoff may have completed despite returning nonzero.
                error "无法关闭新 Swap；保留恢复文件：$old_swap $fstab_copy"
                swap_path_safe=false
            fi
            if [[ "$swap_path_safe" = true ]] && ! rm -f -- "$SWAP_FILE"; then
                swap_path_safe=false
            fi
        fi
        if [[ "$swap_path_safe" = true && -n "$old_swap" ]] && ! mv -f -- "$old_swap" "$SWAP_FILE"; then
            error "旧 Swap 文件恢复失败，保留：$old_swap $fstab_copy"
            swap_path_safe=false
        fi
        [[ "$swap_path_safe" = true ]] || recovery_failed=true
        # A completed rename may have returned nonzero due to interruption.
        if [[ ! -e "$fstab_staged" ]] &&
           ! { cp -p -- "$fstab_copy" "$fstab_staged" && mv -fT -- "$fstab_staged" "$fstab_real"; }; then
            error "fstab 恢复失败，保留：$fstab_copy"
            recovery_failed=true
        fi
        local attempt reverse_snapshot recovered_list
        local -A active_names=()
        # A failed swapoff may have completed. Retry readback, not activation.
        for ((attempt=0; attempt<3; attempt++)); do
            now_active=$(swapon --show=NAME,PRIO --noheadings --raw) && break
        done
        if (( attempt == 3 )) || ! reverse_snapshot=$(tac <<< "$active_list"); then
            warning "无法确认旧 Swap 状态，跳过重新启用。"
            recovery_failed=true
        else
            while read -r raw_name _; do
                [[ -z "$raw_name" ]] || active_names["$raw_name"]=1
            done <<< "$now_active"
            while read -r raw_name priority; do
                [[ -n "$raw_name" && -z "${active_names[$raw_name]:-}" ]] || continue
                printf -v active_swap '%b' "$raw_name"
                if [[ "$active_swap" = "$SWAP_FILE" && "$swap_path_safe" = false ]]; then continue; fi
                local -a restore_args=()
                if [[ "$priority" -ge 0 ]]; then restore_args+=(-p "$priority"); fi
                if [[ -n "${swap_options[$raw_name]}" ]]; then restore_args+=(-o "${swap_options[$raw_name]}"); fi
                if ! swapon "${restore_args[@]}" "$active_swap"; then
                    warning "无法重新启用旧 Swap：$active_swap"
                    recovery_failed=true
                fi
            done <<< "$reverse_snapshot"
            if ! recovered_list=$(swapon --show=NAME,PRIO --noheadings --raw | LC_ALL=C sort -k2,2n); then
                recovery_failed=true
            elif [[ "$recovered_list" != "$active_list" ]]; then
                warning "旧 Swap 活动优先级未恢复；预期活动列表：${active_list:-无}；实际：${recovered_list:-无}"
                recovery_failed=true
            fi
        fi
        rm -f -- "$new_swap" "$fstab_staged" || recovery_failed=true
        if [[ "$recovery_failed" = false ]]; then
            rm -f -- "$fstab_copy" || warning "无法清理 fstab 备份：$fstab_copy"
        else
            warning "Swap 恢复不完整；保留 fstab 备份：$fstab_copy"
        fi
        error "Swap 替换失败，已尝试恢复旧文件、fstab 和活动状态。"
        trap - INT TERM
        if [[ -n "$saved_int" ]]; then eval "$saved_int"; fi
        if [[ -n "$saved_term" ]]; then eval "$saved_term"; fi
        if [[ "$signal_rc" -ne 0 ]]; then return "$signal_rc"; fi
        return 1
    fi
    # Commit point: files, fstab and active readback agree; cleanup is not rollback.
    trap - INT TERM
    if [[ -n "$saved_int" ]]; then eval "$saved_int"; fi
    if [[ -n "$saved_term" ]]; then eval "$saved_term"; fi
    rm -f -- "$fstab_copy" "$new_swap" || return 1
    if [[ -n "$old_swap" ]]; then rm -f -- "$old_swap" || return 1; fi
    success "Swap 已启用：${swap_mb}MiB"
}

show_optimization_plan() {
    local bbr_status="跳过" conntrack_status="跳过" swap_status="按内存配置"
    [[ "$BBR_AVAILABLE" = true ]] && bbr_status="启用"
    [[ -e /proc/sys/net/netfilter/nf_conntrack_max ]] && conntrack_status="${CONNTRACK_MAX}"
    if swapon --show=NAME --noheadings 2>/dev/null | grep -q .; then
        swap_status="容量一致时保留，否则停用全部（含分区）并替换为 /swapfile"
    else
        swap_status="将按内存创建"
    fi
    printf '%b\n' "${BOLD}  优化参数规划：${NC}"
    printf '  %s：%s\n' "BBR" "$bbr_status"
    printf '  %s：%s\n' "队列算法" "fq（内核支持时配置）"
    printf '  %s：%s\n' "缓冲区上限" "$((BUFFER_MAX / 1048576)) MiB"
    printf '  %s：%s\n' "连接队列" "$SOMAXCONN"
    printf '  %s：%s\n' "网卡积压" "$SOMAXCONN"
    printf '  %s：%s\n' "文件句柄" "至少 $FILE_MAX（保留现有更高上限）"
    printf '  %s：%s\n' "Conntrack" "$conntrack_status"
    printf '  %s：%s\n' "Swap" "$swap_status"
}

apply_optimizations() {
    section "应用网络优化配置：${VM_TIER}"
    # The caller owns the staging file and its cleanup.
    if ! cat > "$CONF_WRITE_FILE" << EOF

# ==========================================================
# Linux Network Tuning (Proxy/Forwarding Optimized)
# 生成时间: $(date)
# 硬件环境: ${TOTAL_MEM}MB RAM, ${CPU_CORES} CPU
# ==========================================================
EOF
    then return 1; fi

    # 1. BBR 与 队列算法
    add_conf "net.core.default_qdisc" "fq" "FQ 队列算法" || return 1
    if [[ "$BBR_AVAILABLE" = true ]]; then
        add_conf "net.ipv4.tcp_congestion_control" "bbr" "开启 BBR" || return 1
    fi

    # 2. 缓冲区优化 (TCP & UDP) - 这对 Hysteria/QUIC 很重要
    add_conf "net.core.rmem_max" "$BUFFER_MAX" "系统最大接收缓存" || return 1
    add_conf "net.core.wmem_max" "$BUFFER_MAX" "系统最大发送缓存" || return 1
    add_conf "net.core.rmem_default" "262144" "默认接收缓存 (256k)" || return 1
    add_conf "net.core.wmem_default" "262144" "默认发送缓存 (256k)" || return 1
    # TCP 自动调优窗口
    add_conf "net.ipv4.tcp_rmem" "8192 262144 $BUFFER_MAX" "TCP读缓存 (min default max)" || return 1
    add_conf "net.ipv4.tcp_wmem" "8192 262144 $BUFFER_MAX" "TCP写缓存 (min default max)" || return 1
    add_conf "net.ipv4.udp_rmem_min" "16384" "UDP读缓存下限 (优化QUIC)" || return 1
    add_conf "net.ipv4.udp_wmem_min" "16384" "UDP写缓存下限 (优化QUIC)" || return 1

    # 3. 连接与队列上限
    add_conf "net.core.somaxconn" "$SOMAXCONN" "最大监听队列" || return 1
    add_conf "net.core.netdev_max_backlog" "$SOMAXCONN" "网卡积压队列" || return 1
    add_conf "net.ipv4.tcp_max_syn_backlog" "$SOMAXCONN" "SYN半连接队列" || return 1
    add_conf "net.ipv4.tcp_notsent_lowat" "16384" "降低缓冲区未发送数据阈值 (降低延迟)" || return 1

    # 4. TIME_WAIT 与 端口复用 (代理服务器的关键)
    add_conf "net.ipv4.tcp_tw_reuse" "1" "开启 TIME_WAIT 复用 (关键优化)" || return 1
    add_conf "net.ipv4.tcp_timestamps" "1" "开启时间戳 (配合 reuse 必须)" || return 1
    add_conf "net.ipv4.tcp_fin_timeout" "30" "缩短 FIN_WAIT 时间" || return 1
    add_conf "net.ipv4.ip_local_port_range" "10000 65535" "扩大本地端口范围" || return 1
    add_conf "net.ipv4.tcp_max_tw_buckets" "500000" "允许更多 TIME_WAIT socket 存在" || return 1

    # 5. TCP Keepalive (快速剔除死链)
    add_conf "net.ipv4.tcp_keepalive_time" "600" "TCP保活时间 (10分钟)" || return 1
    add_conf "net.ipv4.tcp_keepalive_intvl" "15" "探测间隔" || return 1
    add_conf "net.ipv4.tcp_keepalive_probes" "5" "探测次数" || return 1

    # 6. 连接跟踪 (Conntrack，add_conf 会自动跳过不支持的键)
    add_conf "net.netfilter.nf_conntrack_max" "$CONNTRACK_MAX" "最大连接跟踪数" || return 1
    add_conf "net.netfilter.nf_conntrack_tcp_timeout_established" "7200" "连接跟踪超时 (2小时)" || return 1
    add_conf "net.netfilter.nf_conntrack_tcp_timeout_time_wait" "120" "减少 TIME_WAIT 跟踪时间" || return 1
    [[ -e /proc/sys/net/netfilter/nf_conntrack_max ]] || warning "当前内核不支持 conntrack，跳过相关参数。"

    # 7. 其他系统级优化
    if sysctl_supported "fs.file-max"; then
        local current_file_max
        if ! current_file_max=$(sysctl -n fs.file-max) ||
           ! file_max_at_least "$current_file_max" 0; then
            error "无法读取有效的 fs.file-max，未生成配置。"
            return 1
        fi
        if file_max_at_least "$current_file_max" "$FILE_MAX"; then
            FILE_MAX=$current_file_max
        fi
    fi
    add_conf "fs.file-max" "$FILE_MAX" "最大文件句柄（保留现有更高上限）" || return 1
    add_conf "vm.swappiness" "10" "减少 Swap 使用" || return 1
    add_conf "net.ipv4.tcp_mtu_probing" "1" "开启 MTU 探测 (解决部分网络卡顿)" || return 1
    add_conf "net.ipv4.tcp_syncookies" "1" "防 SYN Flood" || return 1
    return 0
}

# --- 应用与验证 ---
config_targets() {
    awk -F= '/^[[:space:]]*[^#[:space:]][^=]*=/ {
        key=$1; gsub(/[[:space:]]/, "", key)
        value=substr($0,index($0,"=")+1); gsub(/^[[:space:]]+|[[:space:]]+$/, "", value)
        print key "=" value
    }' "$1"
}

same_value() {
    local IFS=$' \t'
    local -a actual_fields target_fields
    [[ $1 != *$'\n'* && $2 != *$'\n'* ]] &&
        read -r -a actual_fields <<< "$1" && read -r -a target_fields <<< "$2" &&
        [[ ${actual_fields[*]} == "${target_fields[*]}" ]]
}

# Compare decimal strings exactly, including Linux's 9223372036854775807 default.
file_max_at_least() {
    local LC_ALL=C actual=$1 target=$2
    [[ $actual =~ ^[0-9]+$ && $target =~ ^[0-9]+$ ]] || return 1
    actual=${actual#"${actual%%[!0]*}"}
    target=${target#"${target%%[!0]*}"}
    (( ${#actual} > ${#target} )) ||
        { (( ${#actual} == ${#target} )) && [[ $actual > "$target" || $actual == "$target" ]]; }
}

apply_and_verify() {
    section "应用并验证"
    step 1 2 "正在加载 sysctl 配置..."
    local rc=0 key target actual targets
    local -A verified=()
    if ! targets=$(config_targets "$CONF_FILE") || [[ -z "$targets" ]]; then
        error "配置目标解析失败或为空，未加载 sysctl 配置。"
        return 1
    fi
    sysctl -p "$CONF_FILE" >/dev/null 2>&1 || rc=$?
    step 2 2 "正在逐项读回生成的配置..."
    while IFS='=' read -r key target; do
        if ! actual=$(sysctl -n "$key" 2>/dev/null) ||
           ! { if [[ "$key" = fs.file-max ]]; then
                   file_max_at_least "$actual" "$target"
               else
                   same_value "$actual" "$target"
               fi; }; then
            warning "参数未达到目标：$key（目标：$target；实际：${actual:-无法读取}）"
            [[ "$rc" -ne 0 ]] || rc=1
        else
            verified["$key"]=$actual
        fi
    done <<< "$targets"
    if [[ "$rc" -eq 0 ]]; then
        success "生成的配置已逐项验证生效。"
        printf '  %s：%s\n' "拥塞控制" "${verified[net.ipv4.tcp_congestion_control]-$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo '无法读取')}"
        printf '  %s：%s\n' "队列算法" "${verified[net.core.default_qdisc]-$(sysctl -n net.core.default_qdisc 2>/dev/null || echo '无法读取')}"
        printf '  %s：%s\n' "TCP 复用" "${verified[net.ipv4.tcp_tw_reuse]-$(sysctl -n net.ipv4.tcp_tw_reuse 2>/dev/null || echo '无法读取')}"
        printf '  %s：%s\n' "配置文件" "$CONF_FILE"
    fi
    return "$rc"
}

configure_network() {
    # restore shares the same file/runtime transaction, without takeover/rotation.
    local restore_source="${1:-}"
    local staged previous="" snapshot key target actual targets rc=0
    local committed=false config_restore_failed=false
    local config_real i touched=0
    local -a takeover_files=() takeover_outputs=() takeover_backups=() takeover_staged=()
    if [[ -L "$CONF_FILE" && ! -f "$CONF_FILE" ]]; then
        error "配置符号链接未指向普通文件，未修改：$CONF_FILE"
        return 1
    fi
    config_real=$(realpath -m -- "$CONF_FILE") || return 1
    if [[ -e "$config_real" && ! -f "$config_real" ]]; then return 1; fi
    staged=$(mktemp "${CONF_FILE}.tmp.XXXXXX") || return 1
    local CONF_WRITE_FILE="$staged"
    if ! { if [[ -n "$restore_source" ]]; then
               cp -- "$restore_source" "$staged"
           else
               apply_optimizations
           fi; }; then
        rm -f -- "$staged"
        error "配置生成失败，原配置未停用。"
        return 1
    fi
    if ! targets=$(config_targets "$staged") || [[ -z "$targets" ]]; then
        rm -f -- "$staged"
        error "配置目标解析失败或为空，原配置未停用。"
        return 1
    fi
    snapshot=$(mktemp "${CONF_FILE}.runtime.XXXXXX") || { rm -f -- "$staged"; return 1; }
    while IFS='=' read -r key target; do
        if ! actual=$(sysctl -n "$key") || ! printf '%s=%s\n' "$key" "$actual" >> "$snapshot"; then rc=1; break; fi
    done <<< "$targets"
    if [[ "$rc" -eq 0 && -f "$CONF_FILE" ]]; then
        previous=$(mktemp "${CONF_FILE}.previous.XXXXXX") || rc=1
        if [[ "$rc" -eq 0 ]] && ! cp -p -- "$CONF_FILE" "$previous"; then rc=1; fi
    fi
    if [[ -z "$restore_source" && "$rc" -eq 0 ]] && ! stage_sysctl_takeover; then rc=1; fi
    if [[ "$rc" -ne 0 ]]; then
        rm -f -- "$staged" "$snapshot" "${takeover_staged[@]}" "${takeover_backups[@]}"
        [[ -z "$previous" ]] || rm -f -- "$previous"
        return 1
    fi
    local network_signal_rc=0 saved_int saved_term
    saved_int=$(trap -p INT); saved_term=$(trap -p TERM)
    trap 'network_signal_rc=130; rc=130' INT
    trap 'network_signal_rc=143; rc=143' TERM
    # Write through resolved targets: retain symlinks, inode permissions and owners.
    if [[ -e "$config_real" ]]; then
        if ! cat -- "$staged" > "$config_real" || ! cmp -s -- "$staged" "$config_real"; then rc=1; fi
    else
        mv -f -- "$staged" "$config_real" || rc=1
    fi
    if [[ "$rc" -eq 0 ]]; then
        for ((i=0; i<${#takeover_files[@]}; i++)); do
            [[ "$rc" -eq 0 ]] || break
            touched=$((i + 1))
            if ! cat -- "${takeover_outputs[i]}" > "${takeover_files[i]}" ||
               ! cmp -s -- "${takeover_outputs[i]}" "${takeover_files[i]}"; then rc=1; break; fi
        done
    fi
    if [[ "$rc" -eq 0 ]]; then apply_and_verify || rc=$?; fi
    if [[ "$network_signal_rc" -ne 0 ]]; then rc=$network_signal_rc; fi
    if [[ "$rc" -ne 0 ]]; then
        if [[ -n "$previous" ]]; then
            if ! cp -p -- "$previous" "$config_real" || ! cmp -s -- "$previous" "$config_real"; then
                config_restore_failed=true
                error "配置恢复失败，保留：$previous"
            fi
        else
            if ! rm -f -- "$config_real"; then
                config_restore_failed=true
                error "无法撤销新配置"
            fi
        fi
        for ((i=0; i<touched; i++)); do
            if ! cp -p -- "${takeover_backups[i]}" "${takeover_files[i]}" ||
               ! cmp -s -- "${takeover_backups[i]}" "${takeover_files[i]}"; then
                config_restore_failed=true
                error "配置恢复失败，保留：${takeover_backups[i]}"
            fi
        done
        local restore_failed=false
        while IFS='=' read -r key target; do
            if ! actual=$(sysctl -n "$key" 2>/dev/null) || ! same_value "$actual" "$target"; then
                if ! sysctl -w "$key=$target" >/dev/null ||
                   ! actual=$(sysctl -n "$key") ||
                   ! same_value "$actual" "$target"; then
                    warning "运行值恢复失败：$key"
                    restore_failed=true
                fi
            fi
        done < "$snapshot"
        if [[ "$restore_failed" = true ]]; then
            config_restore_failed=true
            warning "保留运行值快照及配置备份：$snapshot"
        else
            rm -f -- "$snapshot"
        fi
        error "应用失败，已尝试恢复本次修改的配置及目标运行值；不是全系统回滚，Swap 不受此恢复影响。"
    else
        committed=true
    fi
    # Restore the caller's handlers before post-commit cleanup. After verified
    # apply, a cleanup failure must not discard external recovery backups.
    trap - INT TERM
    if [[ -n "$saved_int" ]]; then eval "$saved_int"; fi
    if [[ -n "$saved_term" ]]; then eval "$saved_term"; fi
    if [[ "$network_signal_rc" -ne 0 ]]; then rc=$network_signal_rc; fi
    if [[ "$committed" = true ]]; then
        for i in "${takeover_backups[@]}"; do warning "同名参数已停用，原文件备份：$i"; done
        if [[ -z "$restore_source" && -n "$previous" ]]; then
            # Do not evict useful recovery points on reruns that only refresh the timestamp.
            local diff_rc=0
            diff -I '^# 生成时间: ' -- "$previous" "$staged" >/dev/null || diff_rc=$?
            if [[ "$diff_rc" -gt 1 ]] || { [[ "$diff_rc" -eq 1 ]] && ! manage_backups "$previous"; }; then
                warning "已应用配置，但备份管理失败；保留原配置：$previous"
                config_restore_failed=true
                rc=1
            fi
        fi
        rm -f -- "$snapshot" || rc=1
    elif [[ "$config_restore_failed" = false ]]; then
        rm -f -- "${takeover_backups[@]}" || return 1
    fi
    rm -f -- "$staged" "${takeover_staged[@]}" || return 1
    if [[ -n "$previous" && "$config_restore_failed" = false ]]; then rm -f -- "$previous"; fi
    return "$rc"
}

# --- 主逻辑 ---
usage() {
    local out=1
    [[ "${1:-0}" -eq 0 ]] || out=2
    cat >&"$out" <<EOF
VPS 网络优化 ${SCRIPT_VERSION}

用法：
  $0             应用网络优化并按内存调整 Swap（需要 root）
  $0 uninstall   仅删除本脚本配置，保持当前运行参数
  $0 restore     恢复最近一次本脚本配置备份并加载验证
  $0 --help      显示帮助（无需 root）

restore/uninstall 需要 root；不撤销 Swap 或其他配置中的同名参数接管。
默认执行不另行确认；Swap 容量不一致时停用全部现有 Swap（含分区）并替换为 /swapfile。
EOF
}

main() {
    case "${1:-}" in
        -h|--help)
            if [[ $# -ne 1 ]]; then
                error "选项 $1 不接受多余参数"
                usage 1
                exit 2
            fi
            usage 0
            exit 0
            ;;
        restore|uninstall)
            if [[ $# -ne 1 ]]; then
                error "选项 $1 不接受多余参数"
                usage 1
                exit 2
            fi
            require_root
            if [[ "$1" == "restore" ]]; then
                local backup="" restore_rc inventory
                inventory=$(mktemp "${CONF_FILE}.inventory.XXXXXX") || exit 1
                if ! list_backups > "$inventory"; then
                    rm -f -- "$inventory"
                    error "无法读取完整备份列表，未恢复配置。"
                    exit 1
                fi
                IFS= read -r -d '' backup < "$inventory" || true
                rm -f -- "$inventory"
                if [[ -z "$backup" ]]; then
                    warning "未找到可恢复的备份。"
                    exit 1
                fi
                section "恢复备份"
                step 1 2 "正在恢复：$backup"
                step 2 2 "正在加载并验证恢复的配置..."
                if configure_network "$backup"; then
                    success "已恢复并验证配置：$backup"
                else
                    restore_rc=$?
                    error "备份恢复失败；已尝试保留或恢复原配置及目标运行值。"
                    exit "$restore_rc"
                fi
                exit 0
            fi
            section "卸载网络优化"
            warning "仅删除优化配置；当前运行参数保持不变，不撤销 Swap 或参数接管。"
            step 1 1 "正在删除：$CONF_FILE"
            rm -f "$CONF_FILE"
            success "网络优化配置已删除；当前运行参数保持不变。"
            exit 0
            ;;
        "")
            if [[ $# -ne 0 ]]; then
                error "不接受空参数或多余参数"
                usage 1
                exit 2
            fi
            ;;
        *)
            error "未知参数：$1"
            usage 1
            exit 2
            ;;
    esac

    printf '%b\n' "${BOLD}VPS 网络优化 ${SCRIPT_VERSION}${NC}"
    pre_flight_checks
    get_system_info
    show_optimization_plan
    configure_swap
    configure_network
}

main "$@"