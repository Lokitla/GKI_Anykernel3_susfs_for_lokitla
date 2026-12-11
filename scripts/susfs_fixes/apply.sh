#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-or-later
# 应用 SUSFS 补丁及各内核版本所需的上下文修复
#
# 依赖环境变量：
#   ANDROID_VERSION KERNEL_VERSION KSU_VARIANT OS_PATCH_LEVEL SUB_LEVEL
#   KERNEL_ROOT SUSFS4KSU KERNEL_PATCHES LEGACY_SUKISU_CONFIG
#   SUSFS_RAW_PROBE  原始补丁探测：只把上游补丁原样打进去，不做任何适配修复
#   SUSFS_SIDE_FIXES 探测时保留与子版本无关的 SUSFS 侧修复（5.10 侧两处编译缺陷）
#   SUSFS_PROBE_DIR  探测结论写出目录（apply.json），默认当前目录
# 调用前必须将工作目录设为 $KERNEL_ROOT
set -eo pipefail

# 列出当前目录下不属于上游的 .rej（相对路径，已排序）。
# 上游分支可能自带已提交的 .rej（如 android15-6.6-2026-04 的 mm/rmap.c.rej，
# 是上游解决合并冲突时的残留），那不是本补丁的冲突；但 patch 失败时会覆盖同名文件，
# 所以只有「被 git 跟踪且未改动」的才视为上游自带。
# 不在 git 仓库里（本地 verify_context.sh）时 git 命令为空，退回全部 .rej
list_upstream_rej() {
  git ls-files -- '*.rej' 2>/dev/null | while IFS= read -r f; do
    git diff --quiet -- "$f" 2>/dev/null && echo "$f"
  done
}
list_untracked_rej() {
  comm -23 \
    <(find . -type f -name '*.rej' | sed 's|^\./||' | sort) \
    <(list_upstream_rej | sort)
}

# ---- FinaSU 原生 SUSFS 集成结构校验（跟随上游 LingLuo17/AnyKernel3 6fdf84c93）----
# FinaSU 自 cdf8711a + 5b83330b（2026-10-23）起在树内原生集成 SUSFS，官方
# docs/builtin-integration.md 明确要求**不要**应用 susfs4ksu 的
# 10_enable_susfs_for_ksu.patch。代价是内核侧 50_add 主补丁会直接内联调用驱动
# 侧的入口点（ksu_handle_execveat* / ksu_setup_preinit_file / my_* 等），一旦
# 上游结构漂移，就是 vmlinux 链接期 undefined symbol 或者静默丢掉 SELinux 钩子。
# 这里在打补丁之前把结构核一遍，漂移就当场失败，而不是编到最后才报。
verify_finasu_native_susfs() {
  local FINASU_KSU="$KERNEL_ROOT/KernelSU/kernel"
  local OPT SYM

  if [ ! -f "$FINASU_KSU/extension/susfs.c" ]; then
    echo "::error::FinaSU 未包含原生 SUSFS 集成（缺少 KernelSU/kernel/extension/susfs.c）。" >&2
    echo "::error::当前检出的 FinaSU 早于 5b83330b（2026-10-23），或上游结构再次变化；" >&2
    echo "::error::旧的 10_enable 驱动侧补丁方案已随上游原生集成废弃，请确认 ksuCommit 指向最新 Release。" >&2
    exit 1
  fi

  # Kconfig 自带完整 KSU_SUSFS 菜单（「添加 SUSFS 配置」写入的 CONFIG_KSU_SUSFS*
  # 必须全部有对应定义，否则 olddefconfig 会静默丢弃）
  for OPT in KSU_SUSFS KSU_SUSFS_SUS_PATH KSU_SUSFS_SUS_MOUNT KSU_SUSFS_SUS_KSTAT \
             KSU_SUSFS_SPOOF_UNAME KSU_SUSFS_ENABLE_LOG KSU_SUSFS_HIDE_KSU_SUSFS_SYMBOLS \
             KSU_SUSFS_SPOOF_CMDLINE_OR_BOOTCONFIG KSU_SUSFS_OPEN_REDIRECT KSU_SUSFS_SUS_MAP; do
    grep -q "^config $OPT\$" "$FINASU_KSU/Kconfig" \
      || { echo "::error::FinaSU Kconfig 缺少 config $OPT（上游结构可能已变化）" >&2; exit 1; }
  done

  # extension/susfs.c 提供 50_add 主补丁在 fs/exec.c 内联调用的入口点；
  # preinit 入口在较新 FinaSU 中已移到 kernel/preinit/preinit.c，兼容旧布局。
  for SYM in ksu_handle_execveat ksu_handle_execveat_sucompat ksu_handle_post_execveat_sucompat; do
    grep -qE "^(int|void) $SYM\(" "$FINASU_KSU/extension/susfs.c" \
      || { echo "::error::FinaSU extension/susfs.c 缺少全局入口点: $SYM" >&2; exit 1; }
  done

  for SYM in ksu_setup_preinit_file ksu_preinit_handle_post_execveat; do
    if grep -qE "^(int|void) $SYM\(" "$FINASU_KSU/preinit/preinit.c" 2>/dev/null; then
      continue
    fi
    grep -qE "^(int|void) $SYM\(" "$FINASU_KSU/extension/susfs.c" \
      || { echo "::error::FinaSU 缺少全局入口点: $SYM（已检查 preinit/preinit.c 与 extension/susfs.c）" >&2; exit 1; }
  done

  # 三参数 SUSFS 实现（内核侧 kernel/sys.c 的 3 参调用依赖该签名）
  grep -q '^int ksu_handle_setresuid(uid_t ruid, uid_t euid, uid_t suid)$' "$FINASU_KSU/hook/setuid_hook.c" \
    || { echo "::error::FinaSU setuid_hook.c 缺少三参数 ksu_handle_setresuid（上游结构可能已变化）" >&2; exit 1; }

  # my_* 符号已全局导出（6.6/6.12 主补丁在 security/selinux/{hooks,selinuxfs}.c 内联调用）
  for SYM in my_write_context my_write_access my_setprocattr; do
    grep -qE "^(ssize_t|int) $SYM\(" "$FINASU_KSU/feature/selinux_hide.c" \
      || { echo "::error::FinaSU selinux_hide.c 未全局导出 $SYM（SUSFS 内联 SELinux 钩子将无法链接）" >&2; exit 1; }
  done

  # susfs_init() 由驱动 init 原生调用
  grep -q 'susfs_init();' "$FINASU_KSU/core/init.c" \
    || { echo "::error::FinaSU init.c 未调用 susfs_init()（上游结构可能已变化）" >&2; exit 1; }

  echo "FinaSU 原生 SUSFS 集成校验通过"
}
# ---- priority uid filter 的 Kconfig 开关归一化（跟随上游 LingLuo17/AnyKernel3 2026-11-03）----
# 上游 susfs4ksu 2026-11-02 起把 getpriority/priority uid filter 整套代码（含
# susfs_switch_to_ksu_domain / susfs_restore_creds 两个辅助函数）收进
# CONFIG_KSU_SUSFS_PRIORITY_UID_FILTER 开关，但 SukiSU(builtin)/BakaSU/FinaSU 的
# 原生驱动 Kconfig 都没有这个选项，而 SukiSU 驱动侧又无条件调用
# susfs_set_priority_uid_filter / susfs_parse_priority_app_strings，于是：
#   - 声明被裁掉，驱动侧报 -Wimplicit-function-declaration；
#   - 定义没人调用，clang -Werror,-Wunused-function 又中断编译。
# 把开关上提为 CONFIG_KSU_SUSFS（启用 SUSFS 时恒为 y），特性完整可用；
# 只改预处理指令行，susfs.c 里 copy_config_to_buf() 的字符串字面量保持原名，
# 管理器仍能按 CONFIG_KSU_SUSFS_PRIORITY_UID_FILTER 识别该特性。
normalize_priority_uid_filter_guard() {
  local f
  if [ -f "$SUSFS_PATCH" ] \
    && grep -q 'CONFIG_KSU_SUSFS_PRIORITY_UID_FILTER' "$SUSFS_PATCH"; then
    sed -i -E '/^[+ ]*#[[:space:]]*(ifdef|ifndef|endif).*CONFIG_KSU_SUSFS_PRIORITY_UID_FILTER/ s/CONFIG_KSU_SUSFS_PRIORITY_UID_FILTER/CONFIG_KSU_SUSFS/' "$SUSFS_PATCH"
  fi
  for f in fs/susfs.c include/linux/susfs.h common/fs/susfs.c common/include/linux/susfs.h; do
    [ -f "$f" ] || continue
    grep -q 'CONFIG_KSU_SUSFS_PRIORITY_UID_FILTER' "$f" || continue
    sed -i -E '/^#[[:space:]]*(ifdef|ifndef|endif).*CONFIG_KSU_SUSFS_PRIORITY_UID_FILTER/ s/CONFIG_KSU_SUSFS_PRIORITY_UID_FILTER/CONFIG_KSU_SUSFS/' "$f"
  done
}

# patch 退出码：0=全部应用，1=部分/全部 hunk 被跳过（--forward 下表示已应用过），
# >=2=真正的失败。把「已应用过」当成成功，其余一律终止构建。
apply_patch_checked() {
  local desc="$1" patch_file="$2"
  shift 2
  local rc=0
  patch -p1 --forward "$@" < "$patch_file" || rc=$?
  if [ "$rc" -ge 2 ]; then
    echo "::error title=$desc::补丁 $patch_file 应用失败（patch 退出码 $rc），构建终止"
    exit 1
  fi
  return 0
}

# 判断当前补丁的 hunk 上下文是否真的引用了某个 include 行。
# 上游 SUSFS 补丁在不同代际对 include 的假设不同：旧代际（自带 static my_*）
# 只假设 mm/memory.c 有 trace/hooks/mm.h；新代际（接管式）才额外假设
# fs/namespace.c 有 trace/hooks/blk.h、fs/proc/task_mmu.c 有 trace/hooks/mm.h。
# 所以补 include 必须以“这个补丁自己要不要”为准，不能无条件补——
# 多补一行反而会让该文件的 hunk 上下文失配（a13 gen1 即如此）。
patch_needs_context_include() {
  local inc="$1" target="$2"
  awk -v want="#include <$inc>" -v tgt="+++ b/$target" '
    index($0, "+++ b/") == 1 { cur = ($0 == tgt); next }
    cur && (substr($0, 1, 1) == " " || substr($0, 1, 1) == "+") && substr($0, 2) == want { found = 1 }
    END { exit found ? 0 : 1 }' \
    "$SUSFS_PATCH"
}

# 同一目标还有第三种差异：补丁自己把这一行当"新增行"写进 hunk（=树里不必须有它）。
patch_adds_context_include() {
  local inc="$1" target="$2"
  awk -v want="#include <$inc>" -v tgt="+++ b/$target" '
    index($0, "+++ b/") == 1 { cur = ($0 == tgt); next }
    cur && substr($0, 1, 1) == "+" && substr($0, 2) == want { found = 1 }
    END { exit found ? 0 : 1 }' \
    "$SUSFS_PATCH"
}

# 在 anchor 行（整行字面量）的下一行插入 line。
insert_line_after() {
  local file="$1" anchor="$2" line="$3" esc
  esc=$(printf '%s' "$anchor" | sed 's/[][\.^$*\/&]/\\&/g')
  sed -i "/^$esc\$/a $line" "$file"
}

# 按整行字面量删除，写回原文件（保留 inode 与权限）。
delete_line_literal() {
  local file="$1" line="$2" tmp
  tmp=$(mktemp)
  grep -vxF "$line" "$file" > "$tmp" || true
  cat "$tmp" > "$file"
  rm -f "$tmp"
}

# 打补丁前把"补丁代际与月度树不一致"的 include 摆平，打完补丁再逐条还原。
# 少一行 → hunk 上下文失配；多一行 → 同样整段失配
# （a14 6.1 的 fs/namespace.c hunk1 就是这个形态：月度树里有 trace/hooks/blk.h，
#  而钉住的补丁代际生成时还没有它，于是 hunk1 因多出一行被拒）。
# 两个方向都要处理，且必须是临时改动（编译前还原），不能改变树的行为。
CONTEXT_INC_UNDO=()

adjust_context_include() {
  local file="$1" inc="$2" anchor="$3" line
  line="#include <$inc>"
  local wants_ctx=0 wants_add=0 has=0
  patch_needs_context_include "$inc" "$file" && wants_ctx=1
  patch_adds_context_include "$inc" "$file" && wants_add=1
  grep -qF "$line" "$file" && has=1
  if [ "$wants_ctx" = "1" ] && [ "$has" = "0" ]; then
    echo "临时补入 $file 的 $line（补丁以它作 hunk 上下文，树里缺这一行）"
    insert_line_after "$file" "$anchor" "$line"
    CONTEXT_INC_UNDO+=("add|$file|$anchor|$line")
  elif [ "$wants_ctx" = "0" ] && [ "$wants_add" = "0" ] && [ "$has" = "1" ]; then
    echo "临时移除 $file 的 $line（补丁代际不认识它，留着会让 hunk 上下文多一行而失配）"
    delete_line_literal "$file" "$line"
    CONTEXT_INC_UNDO+=("del|$file|$anchor|$line")
  else
    echo "上下文 include 无需调整：$file 的 $line（补丁上下文=${wants_ctx} 补丁新增=${wants_add} 树里有=${has}）"
  fi
}

restore_context_includes() {
  local rec mode file anchor line
  [ "${#CONTEXT_INC_UNDO[@]}" -gt 0 ] || return 0
  for rec in "${CONTEXT_INC_UNDO[@]}"; do
    IFS='|' read -r mode file anchor line <<< "$rec"
    case "$mode" in
      add) echo "还原 $file 的临时 include（删除 $line）"; delete_line_literal "$file" "$line" ;;
      del) echo "还原 $file 被临时移除的 include（补回 $line）"; insert_line_after "$file" "$anchor" "$line" ;;
    esac
  done
  CONTEXT_INC_UNDO=()
}

echo "应用 SUSFS 补丁..."

SUSFS_PATCH="50_add_susfs_in_gki-$ANDROID_VERSION-$KERNEL_VERSION.patch"
# SUSFS 上游按内核版本分分支，分支名对不上时补丁文件根本不存在。
# 直接 cp 只会丢一句 "No such file"，看不出是"分支名错了"还是"这个内核版本没有 SUSFS"，
# 而这两者的排查方向完全不同，所以先显式判一次。
if [ ! -f "$SUSFS4KSU/kernel_patches/$SUSFS_PATCH" ]; then
  echo "::error::SUSFS 补丁不存在: $SUSFS4KSU/kernel_patches/$SUSFS_PATCH"
  echo "::error::SUSFS 源（$(git -C "$SUSFS4KSU" remote get-url origin 2>/dev/null || echo 未知)）的 gki-$ANDROID_VERSION-$KERNEL_VERSION 分支未提供该内核版本的补丁"
  echo "::error::请确认该内核版本是否有 SUSFS 支持，或改用 simonpunk/ShirkNeko 中有对应分支的源"
  exit 1
fi
cp "$SUSFS4KSU/kernel_patches/$SUSFS_PATCH" ./common/
cp "$SUSFS4KSU"/kernel_patches/fs/* ./common/fs/
cp "$SUSFS4KSU"/kernel_patches/include/linux/* ./common/include/linux/

# 补丁与源码里的 priority uid filter 开关先归一到 CONFIG_KSU_SUSFS，避免驱动侧
# 因 Kconfig 缺项而隐式声明 / 未使用函数（这两个错误在 SukiSU builtin 上是必现的）
normalize_priority_uid_filter_guard

case "$KSU_VARIANT" in
  "Official")
    cd ./KernelSU
    cp "$SUSFS4KSU"/kernel_patches/KernelSU/10_enable_susfs_for_ksu.patch ./
    # 官方 KernelSU 需要这个补丁才有 SUSFS 支持，没打上等于 SUSFS 全程缺席，
    # 但构建仍会跑完并产出能开机的内核，属于必须当场发现的静默降级
    apply_patch_checked "KernelSU Official 的 SUSFS 启用补丁" 10_enable_susfs_for_ksu.patch

    cd ..
    ;;
  "Next"|"SukiSU"|"SukiSU(40726)"|"SukiSU(40548)"|"BakaSU"|"FinaSU")
    echo "$KSU_VARIANT 的 SUSFS KernelSU 侧适配已由上游集成补丁提供"
    ;;
esac

# FinaSU 走的是树内原生集成（与 SukiSU/BakaSU 同形：驱动侧不打补丁），因此不需要
# 打 10_enable_susfs_for_ksu.patch；但它依赖的内核侧入口点、Kconfig 与 my_* 导出
# 必须先核结构，漂移时立刻报错。
if [ "$KSU_VARIANT" = "FinaSU" ]; then
  echo "FinaSU 使用树内原生 SUSFS 集成（驱动侧不打补丁，形态同 SukiSU/BakaSU）"
  verify_finasu_native_susfs
fi

cd "$KERNEL_ROOT/common"
CURRENT_SUB="$SUB_LEVEL"
if [[ ! "$CURRENT_SUB" =~ ^[0-9]+$ ]]; then
  CURRENT_SUB=99999
fi

# ---------------------------------------------------------------- 原始补丁探测
# 探测要回答的是「上游 SUSFS 补丁原样打到未经改动的内核上能不能落地」。
# 本脚本同时负责「应用补丁」和「适配修复」，走常规路径的话测出来的会是
# 「修过之后的补丁能不能编译」，而不是原始兼容线。所以探测模式在这里就短路：
# 只应用原始补丁（外加可选的侧修复），随即写出 apply.json 并结束。
#
# 判定口径：一切由 apply.json 记录，交给 scripts/susfs_probe/write_result.py 汇总。
# 这里刻意不做 verify_susfs_landing / 不因失配而 exit —— 补丁没打上本身就是结论。

# 侧修复之一：针对上游 5.10 补丁自身的编译缺陷（extern 声明晚于使用），
# 与具体子版本无关，所以探测模式下也应用，保证不同分支之间口径可比。
fix_statfs_susfs_decl() {
  # 上游 5.10 补丁把 susfs_sus_kstat_spoof_vfs_statfs 的 extern 声明放在了
  # susfs_statfs_by_dentry 之后，clang -Werror 会报隐式声明；声明晚于使用时前移
  if [[ -f fs/statfs.c ]] && grep -qF 'susfs_sus_kstat_spoof_vfs_statfs(' fs/statfs.c; then
    local statfs_use statfs_decl
    statfs_use=$(grep -n 'if (!susfs_sus_kstat_spoof_vfs_statfs(' fs/statfs.c | head -1 | cut -d: -f1)
    statfs_decl=$(grep -n '^extern int susfs_sus_kstat_spoof_vfs_statfs(' fs/statfs.c | head -1 | cut -d: -f1)
    if [[ -n "$statfs_use" && -n "$statfs_decl" && "$statfs_decl" -gt "$statfs_use" ]] \
      && grep -q '^static int susfs_statfs_by_dentry(' fs/statfs.c; then
      echo "前移 statfs.c 中 susfs_sus_kstat_spoof_vfs_statfs 的声明"
      sed -i '/^static int susfs_statfs_by_dentry(/i extern int susfs_sus_kstat_spoof_vfs_statfs(struct inode *inode, struct kstatfs *buf, bool *is_fuse);' fs/statfs.c
    fi
  fi
}

# 侧修复之二：6.12.69+ 的 show_smap 上下文漂移（vma_pages → vma_data_pages）。
# 同样是上游补丁自身的缺陷，非本仓库的适配调整，故探测模式下同样应用。
# 定位思路参考 LingLuo17/AnyKernel3（GPL-3.0）对同一问题的排查结论，
# 本实现按本仓库的失败处理约定重写，未复制其代码。
fix_show_smap_sus_map() {
  local f="fs/proc/task_mmu.c"

  [ -f "$f.rej" ] || return 0
  grep -qF 'static int show_smap(struct seq_file *m, void *v)' "$f" || return 0

  # 幂等：函数体里已有该检查就不重复插入（重跑 / 断点续建时会再次进入本阶段）
  local body
  body=$(sed -n '/^static int show_smap(struct seq_file \*m, void \*v)/,/^}/p' "$f")
  [ -n "$body" ] || return 0
  case "$body" in
    *SUSFS_IS_INODE_SUS_MAP*) return 0 ;;
  esac

  echo "为 show_smap 手工补入 SUS_MAP 检查（vma_pages → vma_data_pages 上下文漂移）"

  # 只依赖函数签名与 vma 定义两行做锚点，不写死后续的 mem_size_stats 等声明，
  # 免得上游再动函数体就整段失配。插入点必须在 vma 赋值之后：检查要用到 vma->vm_file。
  perl -0pi -e 's/(static int show_smap\(struct seq_file \*m, void \*v\)\n\{\n\tstruct vm_area_struct \*vma = v;\n)/$1\n#ifdef CONFIG_KSU_SUSFS_SUS_MAP\n\tif (vma->vm_file) {\n\t\tif (SUSFS_IS_INODE_SUS_MAP(file_inode(vma->vm_file)))\n\t\t\treturn 0;\n\t}\n#endif\n/' "$f"

  if ! grep -qF 'SUSFS_IS_INODE_SUS_MAP' "$f"; then
    # 保留 .rej：交由下方的冲突检查处理
    echo "::error::show_smap SUS_MAP 检查手工补入失败，保留 $f.rej 交由冲突检查处理"
    return 0
  fi

  rm -f "$f.rej"
  echo "已补入 show_smap SUS_MAP 检查并清除预期冲突文件"
}

if [ "${SUSFS_RAW_PROBE:-false}" = "true" ]; then
  PROBE_DIR="${SUSFS_PROBE_DIR:-.}"
  mkdir -p "$PROBE_DIR"

  _side_applied=""
  if [ "${SUSFS_SIDE_FIXES:-false}" = "true" ]; then
    fix_statfs_susfs_decl
    fix_show_smap_sus_map
    _side_applied="statfs_decl,show_smap_sus_map"
    echo "原始补丁探测 + 侧修复（SUSFS_SIDE_FIXES=true）：$_side_applied"
  else
    echo "原始补丁探测（SUSFS_RAW_PROBE=true）：不做任何适配修复"
  fi

  # --forward 下 rc=1 表示有 hunk 被跳过，正是要测的东西；rc>=2 才是真失败。
  # 与常规路径（apply_patch_checked）不同，这里不因失配而终止构建：
  # 补丁没打上来本身就是这次探测的结论，终止就什么结论都拿不到了。
  _patch_log=""
  _patch_out=$(patch -p1 --forward < "$SUSFS_PATCH" 2>&1) && _rc=0 || _rc=$?
  _patch_log="$_patch_out"

  _rej_files=()
  mapfile -t _rej_files < <(list_untracked_rej)
  _rej_count=${#_rej_files[@]}
  _hunks_failed=$(printf '%s\n' "$_patch_log" | grep -c '^Hunk #[0-9]* FAILED' || true)
  _hunks_ignored=$(printf '%s\n' "$_patch_log" | grep -c 'previously applied, skipping' || true)

  printf '%s\n' "$_patch_log" > "$PROBE_DIR/patch.log"

  # 零 .rej 时不能走 printf 拼接：空展开会得到一个空串，拼进 JSON 就是 [""]
  # （空字符串条目而非空数组），下游按「rej_files 条数 > 0」判断就会把最理想的
  # 零冲突情形误判成有残留。这里显式区分两种情况。
  if [ "${#_rej_files[@]}" -eq 0 ]; then
    _rej_json=""
  else
    _rej_json=$(printf '"%s",' "${_rej_files[@]}" | sed 's/,$//')
  fi

  cat > "$PROBE_DIR/apply.json" <<EOF
{
  "raw_probe": true,
  "susfs_side_fixes": ${SUSFS_SIDE_FIXES:-false},
  "susfs_side_fixes_applied": "$_side_applied",
  "patch_exit": $_rc,
  "rej": $_rej_count,
  "rej_files": [$_rej_json],
  "hunks_failed": $_hunks_failed,
  "hunks_ignored": $_hunks_ignored,
  "hunks_offset": null,
  "hunks_fuzz": null
}
EOF

  echo "原始补丁探测结论：rej=$_rej_count，failed=$_hunks_failed，ignored=$_hunks_ignored，patch 退出码=$_rc"
  echo "结论已写入 $PROBE_DIR/apply.json（构建继续，编译结果由依次的写结果步骤记录）"
  exit 0
fi

# 兼容缺少 VMA padding 接口的 5.10.66～209、5.15.74～144 和 6.1.25～68
if grep -qF 'VMA_PAD_START(vma)' "$SUSFS_PATCH" \
  && ! grep -Rqs 'VMA_PAD_START' ./include/linux; then
  echo "目标内核未提供 VMA_PAD_START，使用 vma->vm_end 兼容 SUSFS OPEN_REDIRECT"
  sed -i 's/VMA_PAD_START(vma)/vma->vm_end/g' "$SUSFS_PATCH"
fi

# Android 12 / 5.10 的 set_nameidata 只有三个参数；SUSFS 上游补丁在
# 兼容修复合入前可能仍带四参数调用。仅在目标 API 与补丁内容同时匹配时改写，
# 上游修复后或其他内核版本均保持原补丁不变。
if [[ "$ANDROID_VERSION" == "android12" && "$KERNEL_VERSION" == "5.10" ]] \
  && grep -qF 'static void set_nameidata(struct nameidata *p, int dfd, struct filename *name)' fs/namei.c \
  && grep -qF 'set_nameidata(nd, old_dfd, fake_filename, NULL);' "$SUSFS_PATCH"; then
  echo "检测到 Android 12 / 5.10 的三参数 set_nameidata API，修正 SUSFS 补丁调用"
  sed -i 's/set_nameidata(nd, old_dfd, fake_filename, NULL);/set_nameidata(nd, old_dfd, fake_filename);/g' "$SUSFS_PATCH"
fi

adjust_legacy_fdinfo_context() {
  sed -i '/^[[:space:]]*\/\*$/,/^[[:space:]]*u32 mask = mark->mask & IN_ALL_EVENTS;$/d' fs/notify/fdinfo.c
  perl -i -pe 's/\bmask,\s*mark->ignored_mask/inotify_mark_user_mask(mark)/g' fs/notify/fdinfo.c
  perl -i -pe 's/ignored_mask:%x/ignored_mask:0/g' fs/notify/fdinfo.c
}

restore_legacy_fdinfo_context() {
  perl -i -pe 's/^(\s+if \(inode\) \{)/$1\n\t\t\/\*\n\t\t * IN_ALL_EVENTS represents all of the mask bits\n\t\t * that we expose to userspace.  There is at\n\t\t * least one bit (FS_EVENT_ON_CHILD) which is\n\t\t * used only internally to the kernel.\n\t\t *\/\n\t\tu32 mask = mark->mask & IN_ALL_EVENTS;/m' fs/notify/fdinfo.c
  perl -i -pe 's/\binotify_mark_user_mask\(mark\)/mask, mark->ignored_mask/g' fs/notify/fdinfo.c
  perl -i -pe 's/ignored_mask:0/ignored_mask:%x/g' fs/notify/fdinfo.c
}

# 临时调整旧内核源码上下文，使 SUSFS 主补丁可以匹配
if [[ "$ANDROID_VERSION" == "android12" && "$KERNEL_VERSION" == "5.10" ]]; then
  if [[ -n "$LEGACY_SUKISU_CONFIG" && "$CURRENT_SUB" -le 43 ]]; then
    echo "临时调整 Android 12 5.10 base.c 上下文"
    perl -i -pe 's/(int|size_t)\s+this_len\s*=\s*min_t\s*\(\s*\1\s*,/size_t this_len = min_t(size_t,/;' fs/proc/base.c
  fi
  if [[ "$CURRENT_SUB" -le 117 ]]; then
    echo "临时调整 Android 12 5.10 fdinfo.c 上下文"
    adjust_legacy_fdinfo_context
  fi
fi

if [[ "$ANDROID_VERSION" == "android13" && "$KERNEL_VERSION" == "5.15" ]]; then
  if [[ "$CURRENT_SUB" -le 41 ]]; then
    echo "临时调整 Android 13 5.15 namespace.c/open.c/fdinfo.c 上下文"
    if ! grep -qF '#include <linux/mnt_idmapping.h>' fs/namespace.c; then
      sed -i '/^#include <linux\/shmem_fs.h>$/a #include <linux/mnt_idmapping.h>' fs/namespace.c
    fi
    if ! grep -qF '#include <linux/mnt_idmapping.h>' fs/open.c; then
      sed -i '/^#include <linux\/compat.h>$/a #include <linux/mnt_idmapping.h>' fs/open.c
    fi
    adjust_legacy_fdinfo_context
  fi
  # namespace.c 的 trace/hooks/blk.h、task_mmu.c 的 trace/hooks/mm.h 在不同
  # 补丁代际里"要/不要"是反的：接管式代际把它们当 hunk 上下文（树里必须有），
  # 旧代际（a13 gen1）的上下文里根本没有它们（树里多一行反而整段失配）。
  # 所以交给 adjust_context_include：按补丁自己说不说，缺了补、多了临时删。
  adjust_context_include fs/namespace.c trace/hooks/blk.h '#include "internal.h"'
  adjust_context_include fs/proc/task_mmu.c trace/hooks/mm.h '#include <linux/pkeys.h>'
fi

if [[ "$ANDROID_VERSION" == "android14" && "$KERNEL_VERSION" == "6.1" ]]; then
  if [[ "$CURRENT_SUB" -le 25 ]] && ! grep -qF '#include <trace/hooks/sched.h>' fs/proc/base.c; then
    echo "临时调整 Android 14 6.1 sched.h 上下文"
    sed -i '/^#include <trace\/events\/oom.h>$/a #include <trace/hooks/sched.h>' fs/proc/base.c
  fi
  if [[ "$CURRENT_SUB" -le 141 ]] && ! grep -qF '#include <linux/dma-buf.h>' fs/proc/base.c; then
    echo "临时调整 Android 14 6.1 dma-buf.h 上下文"
    sed -i '/^#include <linux\/cpufreq_times.h>$/a #include <linux/dma-buf.h>' fs/proc/base.c
  fi
  # 月度树的 namespace.c 里有 trace/hooks/blk.h，而钉住的补丁代际的 hunk1 上下文
  # 生成时还没有它 → 树里多这一行会让 hunk1 整段被拒（a14 39367266799 的失败面）。
  adjust_context_include fs/namespace.c trace/hooks/blk.h '#include "internal.h"'
fi

if [[ "$ANDROID_VERSION" == "android15" && "$KERNEL_VERSION" == "6.6" ]]; then
  if [[ "$CURRENT_SUB" -le 92 ]] && ! grep -qF '#include <linux/dma-buf.h>' fs/proc/base.c; then
    echo "临时调整 Android 15 6.6 base.c 上下文"
    sed -i '/^#include <linux\/cpufreq_times.h>$/a #include <linux/dma-buf.h>' fs/proc/base.c
  fi
  if [[ "$CURRENT_SUB" -le 57 ]] && ! grep -qF '#include <linux/zswap.h>' mm/memory.c; then
    echo "临时调整 Android 15 6.6 memory.c 上下文"
    sed -i '/^#include <linux\/sched\/sysctl.h>$/a #include <linux/zswap.h>' mm/memory.c
  fi
fi

if [[ "$ANDROID_VERSION" == "android16" && "$KERNEL_VERSION" == "6.12" ]]; then
  # 有的补丁代际把 fs/exec.c 的 #include <linux/dma-buf.h> 当 hunk 上下文，
  # 有的代际没有；两个方向都由 adjust_context_include 按补丁自身判定。
  adjust_context_include fs/exec.c linux/dma-buf.h '#include <linux/ksm.h>'
fi

# 新版内核在 super.c 的 internal.h 之后新增了 trace/hooks/fs.h，
# 旧版 SUSFS 主补丁以 thaw_super_locked 为上下文插入 extern 声明，会整段被拒绝；
# 上游 2026-09-15 起已把声明挪到 unnamed_dev_ida 之后，不再依赖这段上下文，
# 但 ShirkNeko fork 尚未同步（固定提交的旧版补丁不改 super.c），只对旧版补丁做临时调整
SUPER_FS_H_REMOVED=""
if grep -q '^ static int thaw_super_locked' "$SUSFS_PATCH" \
  && grep -qF '#include <trace/hooks/fs.h>' fs/super.c; then
  echo "临时调整 super.c 上下文"
  sed -i '/^#include <trace\/hooks\/fs.h>$/,+1d' fs/super.c
  SUPER_FS_H_REMOVED=1
fi

# ---- fs/stat.c vfs_statx 上下文归一化（移植自 LingLuo17/AnyKernel3 80b6a20，
# 与 zzh20188/GKI_KernelSU_SUSFS 6b2edd0 的 stat 适配同主题，取按源码实际
# 内容补齐上下文的形态）----
# 5.10.275+ / 5.15.226+ LTS 在 vfs_statx() 的 vfs_getattr() 后新增了
# `if (error) goto out_path;`，导致 SUSFS 主补丁中 vfs_statx() 的整段 hunk
# 上下文失配被拒，进而让前一个 hunk 声明的 `fname` 触发 -Werror,-Wunused-variable，
# 同时丢失 ksu_handle_stat 与 SUS_KSTAT 逻辑。按源码实际内容补齐该上下文行并重算 hunk 行数。
normalize_stat_vfs_statx_hunk() {
  python3 - "$SUSFS_PATCH" <<'PYEOF'
import re
import sys

patch_path = sys.argv[1]
try:
    src = open("fs/stat.c", encoding="utf-8", errors="surrogateescape").read()
except OSError:
    raise SystemExit(0)

m_src = re.search(
    r"\terror = vfs_getattr\(&path, stat, request_mask, flags\);\n"
    r"((?:[ \t]*\n|\tif \(error\)\n\t\tgoto [A-Za-z0-9_]+;\n)+)"
    r"\tstat->mnt_id = real_mount\(path\.mnt\)->mnt_id;\n",
    src,
)
if not m_src or "if (error)" not in m_src.group(1):
    print("fs/stat.c vfs_statx 不含 vfs_getattr 错误早退，补丁无需归一化")
    raise SystemExit(0)

ctx_lines = [" " + l for l in m_src.group(1).splitlines()]

with open(patch_path, encoding="utf-8", errors="surrogateescape") as f:
    lines = f.read().splitlines()

hdr = re.compile(r"^@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@")
out = []
cur_file = None
updated = 0
i = 0

while i < len(lines):
    line = lines[i]
    if line.startswith("+++ b/"):
        cur_file = line[6:].split("\t")[0].strip()
        out.append(line)
        i += 1
        continue

    m = hdr.match(line)
    if not m:
        out.append(line)
        i += 1
        continue

    j = i + 1
    body = []
    while j < len(lines) and not lines[j].startswith(("@@", "diff --git")):
        body.append(lines[j])
        j += 1

    if cur_file == "fs/stat.c":
        getattr_idx = next(
            (k for k, l in enumerate(body)
             if l == " \terror = vfs_getattr(&path, stat, request_mask, flags);"),
            None,
        )
        mnt_idx = next(
            (k for k, l in enumerate(body)
             if l == " \tstat->mnt_id = real_mount(path.mnt)->mnt_id;"),
            None,
        )
        if getattr_idx is not None and mnt_idx is not None and getattr_idx < mnt_idx:
            between = body[getattr_idx + 1 : mnt_idx]
            if not any(l[:1] == " " and "if (error)" in l for l in between):
                k = getattr_idx + 1
                while k < mnt_idx and body[k][:1] == " " and body[k][1:].strip() == "":
                    k += 1
                new_body = body[: getattr_idx + 1] + ctx_lines + body[k:]
                old_cnt = sum(1 for l in new_body if l[:1] in (" ", "-"))
                new_cnt = sum(1 for l in new_body if l[:1] in (" ", "+"))
                tail = line[m.end() :]
                line = "@@ -%s,%d +%s,%d @@%s" % (m.group(1), old_cnt, m.group(3), new_cnt, tail)
                body = new_body
                updated += 1

    out.append(line)
    out.extend(body)
    i = j

if updated:
    with open(patch_path, "w", encoding="utf-8", errors="surrogateescape", newline="\n") as f:
        f.write("\n".join(out) + "\n")
    print("fs/stat.c vfs_statx 补丁上下文已归一化（补入 %d 行 vfs_getattr 错误检查上下文）" % len(ctx_lines))
else:
    print("fs/stat.c vfs_statx 补丁上下文无需归一化")
PYEOF
}



# ---- scripts/kallsyms.c --lto-clang 上下文归一化（移植自
# LingLuo17/AnyKernel3 e82625b，与 zzh20188/GKI_KernelSU_SUSFS 6b2edd0
# 的 lto 适配同主题）----
# 旧版 android14-6.1（如 6.1.25）的 scripts/kallsyms.c 尚未合入 AOSP 的 --lto-clang，
# 导致 SUSFS 6.1 主补丁中 usage() 与 long_options[] 两个 hunk 上下文失配被拒，
# 进而缺失 ksu_susfs_symbol_hide 声明与 --ksu-susfs-symbol-hide 选项。
normalize_kallsyms_lto_hunks() {
  python3 - "$SUSFS_PATCH" <<'PYEOF'
import re
import sys

patch_path = sys.argv[1]
try:
    src = open("scripts/kallsyms.c", encoding="utf-8", errors="surrogateescape").read()
except OSError:
    raise SystemExit(0)

if "--lto-clang" in src:
    raise SystemExit(0)

with open(patch_path, encoding="utf-8", errors="surrogateescape") as f:
    lines = f.read().splitlines()

hdr = re.compile(r"^@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@")
out = []
cur_file = None
updated = 0
i = 0

while i < len(lines):
    line = lines[i]
    if line.startswith("+++ b/"):
        cur_file = line[6:].split("\t")[0].strip()
        out.append(line)
        i += 1
        continue

    m = hdr.match(line)
    if not m:
        out.append(line)
        i += 1
        continue

    j = i + 1
    body = []
    while j < len(lines) and not lines[j].startswith(("@@", "diff --git")):
        body.append(lines[j])
        j += 1

    if cur_file == "scripts/kallsyms.c":
        new_body = []
        changed = False
        for l in body:
            if l[:1] == " " and '"lto-clang"' in l:
                changed = True
                continue
            if "[--base-relative] [--lto-clang]" in l:
                new_body.append(l.replace("[--base-relative] [--lto-clang]", "[--base-relative]"))
                changed = True
                continue
            new_body.append(l)
        if changed:
            old_cnt = sum(1 for l in new_body if l[:1] in (" ", "-"))
            new_cnt = sum(1 for l in new_body if l[:1] in (" ", "+"))
            tail = line[m.end() :]
            line = "@@ -%s,%d +%s,%d @@%s" % (m.group(1), old_cnt, m.group(3), new_cnt, tail)
            body = new_body
            updated += 1

    out.append(line)
    out.extend(body)
    i = j

if updated:
    with open(patch_path, "w", encoding="utf-8", errors="surrogateescape", newline="\n") as f:
        f.write("\n".join(out) + "\n")
    print("scripts/kallsyms.c 补丁上下文已归一化（移除 %d 个 hunk 中的 --lto-clang 上下文）" % updated)
PYEOF
}



echo "归一化 fs/stat.c vfs_statx 上下文"
normalize_stat_vfs_statx_hunk
echo "归一化 scripts/kallsyms.c --lto-clang 上下文"
normalize_kallsyms_lto_hunks

# SUSFS 主补丁必须完整应用。默认遇到补丁拒绝即终止构建；只有显式设置
# ALLOW_SUSFS_REJ=1 时才允许保留 .rej 并继续。
apply_patch_checked "SUSFS 主补丁" "$SUSFS_PATCH"

# 主补丁落地后再归一一次（此时 fs/susfs.c 与 include/linux/susfs.h 已在树里）
normalize_priority_uid_filter_guard
# 这里刻意不加 __maybe_unused（zzh 74d069a5b 的做法）：归一之后 priority uid filter
# 的整段实现与调用点受同一个 CONFIG_KSU_SUSFS 控制，两个 cred 辅助函数一定有调用方，
# 不会被 -Wunused-function 抓到。反过来给它们前插 __maybe_unused 反而有坑：11-11 移植时
# 用 python 字符串写这条 sed，\1\2 在生成脚本时被吃成 0x01/0x02 控制字符，a15 的
# fs/susfs.c:185 与 :219 于是变成 static __maybe_unused <控制字符>(...)，报
# expected identifier or '('。要写这条 sed 请用逐字符字面量，别用反向引用。

# ---- kallsyms 符号隐藏循环修复（移植自 LingLuo17/AnyKernel3 e82625b；
# zzh20188/GKI_KernelSU_SUSFS 6b2edd0 只在补丁侧补 p 声明，这里同时修
# 裸前缀匹配误剔 g* 符号的问题）----
# 上游 2026-12-05 将 KSU_SUSFS_HIDE_KSU_SUSFS_SYMBOLS 重构到 scripts/kallsyms.c 编译期剔除，
# 存在两处问题：
# 1) 6.6 / 6.12 上游内核已移除 is_ignored_symbol() 内的 ignored_symbols 与指针变量 p，
#    SUSFS 主补丁直接写入 `for (p = ksu_susfs_prefixes; *p; p++)` 导致未声明标识符编译失败；
# 2) ksu_susfs_prefixes[] 含单字符符号名 "g"，裸前缀匹配 !strncmp(name, *p, strlen(*p))
#    会在全版本内核（5.10~6.12）把所有 g 开头内核符号（如 getname_flags）从 kallsyms 误剔。
# 仅在 is_ignored_symbol() 前文未声明 p 时于块内补声明（避免与 5.10/5.15/6.1 及上游后续修复
# 冲突），并改为按符号边界（精确名、.llvm/.cfi/$ 后缀及显式下划线前缀）匹配。
if [[ -f scripts/kallsyms.c ]] && grep -qF 'ksu_susfs_prefixes' scripts/kallsyms.c; then
  python3 - <<'PYEOF'
import re
import sys

path = "scripts/kallsyms.c"
src = open(path, encoding="utf-8", errors="surrogateescape").read()

start = src.find("static bool is_ignored_symbol(")
if start < 0:
    print("::error::scripts/kallsyms.c: 未找到 is_ignored_symbol()")
    sys.exit(1)
end = src.find("\n}\n", start)
if end < 0:
    print("::error::scripts/kallsyms.c: 未找到 is_ignored_symbol() 结束位置")
    sys.exit(1)

body = src[start:end]
if "(*p)[len - 1] == '_'" in body:
    print("scripts/kallsyms.c: is_ignored_symbol() 已完成 SUSFS 符号隐藏修复，跳过")
    sys.exit(0)

pat = re.compile(
    r"(?P<indent>[ \t]*)if\s*\(\s*ksu_susfs_symbol_hide\s*\)\s*(?:"
    r"for\s*\(\s*(?:const\s+char\s*\*\s*const\s*\*)?p\s*=\s*ksu_susfs_prefixes\s*;\s*\*p\s*;\s*p\+\+\s*\)\s*"
    r"if\s*\(\s*!strncmp\s*\(\s*name\s*,\s*\*p\s*,\s*strlen\s*\(\s*\*p\s*\)\s*\)\s*\)\s*"
    r"return\s+true\s*;"
    r"|"
    r"\{\s*(?:const\s+char\s*\*\s*const\s*\*p\s*;\s*)?"
    r"for\s*\(\s*(?:const\s+char\s*\*\s*const\s*\*)?p\s*=\s*ksu_susfs_prefixes\s*;\s*\*p\s*;\s*p\+\+\s*\)\s*(?:"
    r"if\s*\(\s*!strncmp\s*\(\s*name\s*,\s*\*p\s*,\s*strlen\s*\(\s*\*p\s*\)\s*\)\s*\)\s*"
    r"return\s+true\s*;"
    r"|"
    r"\{\s*if\s*\(\s*!strncmp\s*\(\s*name\s*,\s*\*p\s*,\s*strlen\s*\(\s*\*p\s*\)\s*\)\s*\)\s*"
    r"return\s+true\s*;\s*\}"
    r")\s*\}"
    r")"
)

m = pat.search(body)
if not m:
    has_any_p = bool(re.search(r"\bchar\s*\*\s*(?:const\s+)?\*p\b", body))
    if not has_any_p and "for (p = ksu_susfs_prefixes" in body:
        print("::error::scripts/kallsyms.c: is_ignored_symbol() 缺少变量 p 且循环形态已变化")
        sys.exit(1)
    print("scripts/kallsyms.c: ksu_susfs_symbol_hide 循环形态已更新，跳过改写")
    sys.exit(0)

has_outer_p = bool(re.search(r"\bchar\s*\*\s*(?:const\s+)?\*p\s*;", body[: m.start()]))
ind = m.group("indent")
decl = "" if has_outer_p else f"{ind}\tconst char * const *p;\n"
replacement = (
    f"{ind}if (ksu_susfs_symbol_hide) {{\n"
    f"{decl}"
    f"{ind}\tfor (p = ksu_susfs_prefixes; *p; p++) {{\n"
    f"{ind}\t\tsize_t len = strlen(*p);\n"
    f"{ind}\t\tif (len > 0 && !strncmp(name, *p, len) &&\n"
    f"{ind}\t\t    ((*p)[len - 1] == '_' || name[len] == '\\0' ||\n"
    f"{ind}\t\t     name[len] == '.' || name[len] == '$'))\n"
    f"{ind}\t\t\treturn true;\n"
    f"{ind}\t}}\n"
    f"{ind}}}"
)

new_body = body[: m.start()] + replacement + body[m.end() :]
new_src = src[:start] + new_body + src[end:]
with open(path, "w", encoding="utf-8", errors="surrogateescape", newline="\n") as f:
    f.write(new_src)

mode = "复用外层 p" if has_outer_p else "补入块内 p 声明"
print(f"scripts/kallsyms.c: 已修复 SUSFS 符号隐藏循环（{mode}，启用边界匹配）")
PYEOF
fi


# ---- SELinux sandbox uid 收窄与 access seqno 固定（移植自
# LingLuo17/AnyKernel3 1099c03 与 48afab8）----
# ==================== SUSFS：SELinux 钩子不再拦截 sandbox uid ====================
# 背景：susfs4ksu 主补丁的 SELinux 钩子条件写成 current_uid().val >= 10000，
#   把 Android 的 isolated / webview sandbox（90000~99999，WebView 渲染进程是
#   99000+）也纳入拦截。zygote 创建渲染进程时用 setcontext 设定 sandbox 域，
#   一旦走 SUSFS 的伪装策略校验就返回 EINVAL（bugreport 实测：
#   "selinux_android_setcontext: Error setting context for app with uid 99000 ...
#   Invalid argument"），渲染进程直接 abort → 管理器里的模块 WebUI 白屏。
# 处理：把拦截范围收窄到普通应用 uid（10000~89999），sandbox 进程一律走原生
#   selinux_setprocattr / sel_write_context；检测软件都在 10xxx，隐藏不受影响。
for f in security/selinux/hooks.c security/selinux/selinuxfs.c; do
  [ -f "$f" ] || continue
  if grep -q 'current_uid()\.val < 90000' "$f"; then
    echo "$f: SELinux 钩子已排除 sandbox uid，跳过"
    continue
  fi
  n=$(grep -c 'current_uid()\.val >= 10000' "$f" 2>/dev/null || true)
  if [ "${n:-0}" -gt 0 ]; then
    sed -i 's/current_uid()\.val >= 10000/current_uid().val >= 10000 \&\& current_uid().val < 90000/g' "$f"
    echo "$f: SELinux 钩子已排除 sandbox uid（$n 处）"
  fi
done

# 守护：上游 2026-11-14/15 起把 SELinux 钩子抽成 handle_selinux_* 分发函数并
# 注册进 selinux_hooks[]（同时保留旧的内联形态），门控条件写法有
#   likely(current_uid().val >= 10000 && ksu_selinux_hide_running)
#   (likely(...))、多行 && 续行 等多种变体；未来还可能改用 AID_APP_START 别名。
# 上面 sed 按字面 "current_uid().val >= 10000" 全局替换，正常应全部命中；
# 若上游再改写法导致漏网，sandbox uid（90000~99999）会被 SELinux 隐藏钩子
# 拦截，WebView 渲染进程 setcontext 失败、模块 WebUI 白屏。
# 这里按 SELinux 语义断言：文件里凡出现 ksu_selinux_hide_running 门控，必须
# 同时存在 < 90000 收窄；否则立即报错，避免静默退化。
for f in security/selinux/hooks.c security/selinux/selinuxfs.c; do
  [ -f "$f" ] || continue
  if grep -q 'ksu_selinux_hide_running' "$f" \
    && ! grep -q 'current_uid()\.val < 90000' "$f"; then
    echo "::error::$f 存在 SELinux 隐藏门（ksu_selinux_hide_running）但未收窄 sandbox uid（< 90000），上游写法已变化，请人工核对"
    exit 1
  fi
done


# SUSFS 隐藏路径用自己的 AV 判定辅助函数。把上报的 seqno 固定为 1，
# 避免 /selinux/access 泄漏真实策略代际；不改内核自身的 avd_init()。
for f in security/selinux/ss/services.c security/selinux/hooks.c; do
  [ -f "$f" ] || continue
  if grep -q 'void susfs_security_compute_av_user' "$f" \
    && ! grep -q 'avd->seqno = 1;' "$f"; then
    python3 - "$f" <<'PYEOF'
import re
import sys

path = sys.argv[1]
with open(path, encoding="utf-8", errors="surrogateescape") as f:
    text = f.read()

match = re.search(r"void susfs_security_compute_av_user\(", text)
if not match:
    raise SystemExit("SUSFS AV helper not found")
end = text.find("\n}\n", match.start())
if end < 0:
    raise SystemExit("SUSFS AV helper is incomplete")
body = text[match.start():end]
needle = "\tavd_init(policy, avd);"
if body.count(needle) != 1:
    raise SystemExit("unexpected SUSFS AV initialization")
body = body.replace(needle, needle + "\n\tavd->seqno = 1;", 1)
text = text[:match.start()] + body + text[end:]
with open(path, "w", encoding="utf-8", errors="surrogateescape") as f:
    f.write(text)
PYEOF
    echo "$f: SUSFS access 结果已固定上报 SELinux seqno 1"
  fi
done


# 为尚未提供 SU 会话 FD 接口的 SukiSU/BakaSU 恢复旧版 exec hook 行为
EXEC_HELPER=""
if [[ "$KSU_VARIANT" == SukiSU* || "$KSU_VARIANT" == "BakaSU" ]]; then
  if grep -qF 'ksu_install_su_fd();' fs/exec.c; then
    EXEC_HELPER="ksu_install_su_fd"
  elif grep -qF 'ksu_handle_post_execveat_sucompat(' fs/exec.c; then
    EXEC_HELPER="ksu_handle_post_execveat_sucompat"
  fi
fi
if [[ -n "$EXEC_HELPER" ]] \
  && ! grep -RqsE --include='*.c' "^[[:space:]]*int[[:space:]]+${EXEC_HELPER}[[:space:]]*\(" "$KERNEL_ROOT/KernelSU/kernel"; then
  echo "$KSU_VARIANT 尚未提供 $EXEC_HELPER，恢复旧版 exec hook"
  sed -i '/^extern int ksu_install_su_fd(void);$/d' fs/exec.c
  sed -i '/^extern int ksu_handle_post_execveat_sucompat(/,+1d' fs/exec.c
  sed -i 's/is_su_session = !\(ksu_handle_execveat[^;]*;\)/\1/' fs/exec.c
  sed -i '/^[[:space:]]*bool is_su_session = false;$/d' fs/exec.c
  sed -i '/^[[:space:]]*if (unlikely(is_su_session && retval >= 0))$/,+1d' fs/exec.c
  sed -i '/^[[:space:]]*if (unlikely(is_su_session))$/,+1d' fs/exec.c
  sed -i '/^#ifdef CONFIG_KSU_SUSFS$/N;/^#ifdef CONFIG_KSU_SUSFS\n#endif \/\/ #ifdef CONFIG_KSU_SUSFS$/d' fs/exec.c
  if grep -qE 'ksu_install_su_fd|ksu_handle_post_execveat_sucompat|is_su_session' fs/exec.c; then
    echo "::error::$KSU_VARIANT exec hook 结构已变化，无法完成兼容修复"
    exit 1
  fi
fi

# 上游 5.10 补丁把 susfs_sus_kstat_spoof_vfs_statfs 的 extern 声明放在了
# susfs_statfs_by_dentry 之后，clang -Werror 会报隐式声明；声明晚于使用时前移。
# 实现已提升为顶层函数（见上方「原始补丁探测」段）：探测模式也要用它做侧修复，
# 放在这里复用同一份，免得这段逻辑存在两份、日后各自漂移。
fix_statfs_susfs_decl

# 原此处有一段「给 fs/susfs.c 补 #include <linux/security.h>」的兜底，可追溯为
# 三仓融合时从 zzh20188 继承的原样代码（zzh20188 已在 613a8f0 删除同款实现）。当时保留它
# 是因为上游 susfs.c 未包含该头文件、5.10 上会 clang -Werror 报隐式声明；而
# 实测 kernel_patches/fs/susfs.c 的两个分支现已自带该 include，判断恒为假、属
# 死代码，故此处一并移除。

# 6.12.69+ 的 show_smap 上下文漂移：上游把 show_smap 里的 vma_pages() 换成了
# vma_data_pages()，SUSFS 补丁中「smaps 隐藏 sus_map 文件」的那段 hunk 因此失配被拒，
# 留下 fs/proc/task_mmu.c.rej。
#
# 这与「上游已含同款修改」那类可忽略冲突**性质相反**：不补回来的话，
# 被标记 sus_map 的文件会从 /proc/<pid>/smaps 里暴露出来，而构建看起来是成功的。
# 所以这里手工补入检查，并且补入失败就**不删 .rej** —— 交由下方的冲突检查照常终止，
# 与全脚本的 fail-closed 约定保持一致。
#
# 定位思路参考 LingLuo17/AnyKernel3（GPL-3.0）对同一问题的排查结论，
# 本实现按本仓库的失败处理约定重写，未复制其代码。
# 同 fix_statfs_susfs_decl：实现已提升到「原始补丁探测」段，这里只调用。
fix_show_smap_sus_map

# 从补丁里取出它针对某个目标文件「新增」的代码行（去行首 +，排除 +++ 文件头），去重后输出。
# 输出保留原始缩进：补丁是按行逐字节插入的，只有「整行（含缩进）完全相同」才算真的落进去了。
# 去缩进后再比会把「A 行是 B 行的子串」算成命中 —— 实测（android12-5.10 主补丁：
# 只把候选行的前 1/4 拼进基线）会拿到 50%~58% 的假高分，把没打完的补丁判成通过，属漏报。
# 长度过滤按去缩进后的字符数算（>= 15），避免把 "}"、"#endif" 这类行算进分母。
patch_added_lines_for() {
  local patch="$1" target="$2"
  # CR 用 -v 传进去再当正则用：awk 正则字面量里的 \r 不可移植
  # （mawk 会把它当成字母 r），而变量里的真 \r 一定匹配自身。
  awk -v target="$target" -v CR="$(printf '\r')" '
    /^diff --git / { cur = ""; next }
    /^\+\+\+ / {
      cur = substr($0, 7)
      sub(CR "$", "", cur)
      sub(/[ \t].*$/, "", cur)
      next
    }
    cur != target { next }
    /^\+\+\+/ { next }
    /^\+/ {
      line = substr($0, 2)
      sub(CR "$", "", line)
      probe = line
      sub(/^[ \t]+/, "", probe)
      sub(/[ \t]+$/, "", probe)
      if (length(probe) >= 15) print line
    }
  ' "$patch" | LC_ALL=C sort -u
}

# 核对补丁对某个文件的新增代码行是否真的落到源码树里。
# 判据来源＝补丁自身，证据来源＝源码树，两者是不同产物，因此不是「写什么就 grep 什么」
# 的同义反复；上游改名、换 SELinux 模型、换注入方式时判据自动跟随补丁更新，
# 不会像写死的 my_setprocattr / my_sel_open_handle_status 那样腐烂成假阳性。
# 判别力实测（android12-5.10 主补丁 vs AOSP 未打补丁基线）：命中 0 条。
# 阈值取一半：全部应用时应为 100%，低于 50% 说明 hunk 被跳过、SELinux 隐藏没进去。
verify_susfs_landing_file() {
  local target="$1" srcfile="$2" label="$3"
  if [ ! -f "$srcfile" ]; then
    echo "::error title=SUSFS 未完整落地::${label} 不存在（$srcfile），补丁对它的注入无处可落"
    return 1
  fi
  if [ ! -f "$SUSFS_PATCH" ]; then
    echo "::error title=SUSFS 未完整落地::判据补丁 $SUSFS_PATCH 不在当前目录（$(pwd)），无法核对 ${label} 的新增代码是否落地"
    return 1
  fi

  local total=0 matched=0 line
  # 比对前把源码树的 CR 去掉：候选行已统一去掉行尾 CR，若补丁以 CRLF 形态被 patch 应用，
  # 树里插入的行会带 \r，直接 -x 比对会全数落空 → 把完好的构建误判成失败（假阳性）。
  local srccmp
  srccmp="$(mktemp)"
  tr -d '\r' < "$srcfile" > "$srccmp"

  while IFS= read -r line; do
    [ -n "$line" ] || continue
    total=$((total + 1))
    # -x 整行比对（含缩进），-F 走字面量避免补丁代码里的正则元字符被解释；
    # 不用管道所以没有 pipefail + SIGPIPE 的假阳性。
    if grep -qxF -- "$line" "$srccmp" 2>/dev/null; then
      matched=$((matched + 1))
    fi
  done < <(patch_added_lines_for "$SUSFS_PATCH" "$target")
  rm -f "$srccmp"

  # 补丁对该文件没有新增行（只改上下文/只删行）时无从判定，不误报
  if [ "$total" -eq 0 ]; then
    return 0
  fi

  local pct=$((matched * 100 / total))
  if [ "$pct" -lt 50 ]; then
    echo "::error title=SUSFS 未完整落地::${label} 仅 ${matched}/${total} 行（${pct}%）新增代码进入源码树，SELinux 隐藏未完整生效"
    echo "::error::判据取自补丁自身对 $target 的新增行，全部应用时应为 100%"
    return 1
  fi
  echo "${label} 落地校验通过：补丁新增代码 ${matched}/${total} 行（${pct}%）已在源码树"
  return 0
}

# patch 退出码 1 也可能只是「部分 hunk 被跳过」而不留 .rej，所以不能只看返回值，
# 必须核对产物：SUSFS 是否真的进了编译、SELinux 钩子是否真的注入
verify_susfs_landing() {
  local missing=()

  grep -q 'susfs' fs/Makefile 2>/dev/null \
    || missing+=("fs/Makefile 没有引入 susfs.o，SUSFS 不会被编译")
  [ -f fs/susfs.c ] \
    || missing+=("fs/susfs.c 不存在，SUSFS 源文件未落地")

  if [ "${#missing[@]}" -gt 0 ]; then
    echo "::error title=SUSFS 未完整落地::检测到 ${#missing[@]} 处缺失，内核会假装正常但 SUSFS 实际不生效"
    printf '  - %s\n' "${missing[@]}"
    exit 1
  fi

  # 只在补丁确实要改该文件时才校验，避免补丁改版后误报。
  # 判据不写死符号名：旧版这里查 my_setprocattr / my_sel_open_handle_status，
  # 而 5.10 的补丁早已换成 ksu_selinux_hide_running、should_check_current、
  # fake_state 这套新模型，写死的名字必然查不到 → 假阳性把正常构建判死。
  # 现在改成「补丁对该文件的新增代码行是否真的进了源码树」。
  local target
  for target in security/selinux/hooks.c security/selinux/selinuxfs.c security/selinux/ss/services.c; do
    grep -qF "b/$target" "$SUSFS_PATCH" 2>/dev/null || continue
    verify_susfs_landing_file "$target" "$target" "$(basename "$target")" || exit 1
  done

  echo "SUSFS 落地校验通过：susfs.o 已进编译、SELinux 补丁新增代码已进入源码树"
}

# 在编译前核对 SUSFS 主补丁的冲突文件，上游自带的 .rej 不计入
mapfile -t SUSFS_REJ_FILES < <(list_untracked_rej)
SUSFS_REJ_COUNT=${#SUSFS_REJ_FILES[@]}
if [ "$SUSFS_REJ_COUNT" -gt 0 ]; then
  if [ "${ALLOW_SUSFS_REJ:-0}" = "1" ]; then
    echo "::warning title=SUSFS 补丁冲突::产生了 ${SUSFS_REJ_COUNT} 个 .rej（ALLOW_SUSFS_REJ=1，继续构建；详见 Rejects 产物）"
    printf '%s\n' "${SUSFS_REJ_FILES[@]}"
  else
    echo "::error title=SUSFS 补丁冲突::有 ${SUSFS_REJ_COUNT} 处 hunk 未应用（列出如下）。确认可忽略时设 ALLOW_SUSFS_REJ=1"
    printf '%s\n' "${SUSFS_REJ_FILES[@]}"
    # 月度树与补丁代际的差异常常只落在一行 include 上，而日志里只有补丁期望的样子、
    # 看不到树实际的样子，失败一次就得再猜一轮。这里把现场直接打出来：
    # 冲突文件自身的 include 列表 + 补丁期望的 hunk 内容（.rej 原样）。
    for rej_src in "${SUSFS_REJ_FILES[@]}"; do
      dump_src="${rej_src%.rej}"
      echo "--- 冲突现场：$dump_src 的 include 列表 ---"
      if [ -f "$dump_src" ]; then
        grep -n '^#include' "$dump_src" | head -40
      else
        echo "（$dump_src 不存在）"
      fi
      echo "--- 补丁期望的该文件 hunk（$rej_src）---"
      head -60 "$rej_src"
    done
    exit 1
  fi
fi

verify_susfs_landing
# ---------------------------------------------------------------------------
# FinaSU/BakaSU 新 selinux_hide 模型适配：fake_state -> backup_sepolicy
#
# BakaSU（d7260ca1 起）把 fake_state 换成了自有的 struct selinux_policy
# *backup_sepolicy 与 security_*_with_policy() 系列（kernel/feature/selinux_hide.c），
# 而 SUSFS 主补丁仍按旧模型声明 extern struct selinux_state fake_state，
# 链接期必然 undefined symbol: fake_state。这里按新模型改写补丁落地的引用。
# 31eb14add 起补丁新增 services.c 段，my_security_context_to_sid_core 里也引用 fake_state，
# 故改写范围必须同时覆盖 security/selinux/ss/services.c，否则链接期同样 undefined。
#
# 触发条件（三条同时成立才适配，否则原样放行）：
#   1) KernelSU/kernel/feature/selinux_hide.c 存在；
#   2) 该文件不含 fake_state（上游已切到 backup_sepolicy 新模型）；
#   3) 源码树 security/selinux/{hooks.c,selinuxfs.c,ss/services.c} 里含 &fake_state。
#
# 定位思路参考 LingLuo17/GKI_KernelSU_SUSFS（GPL-2.0）与 BakaSU
# kernel/feature/selinux_hide.c 的调用范例；本实现按本仓库的失败处理约定重写，
# 未复制其代码：每个待替换串必须恰好命中一次，替换后残留 fake_state 即报错退出。
adapt_finasu_selinux_hide_model() {
  local hide_c="$KERNEL_ROOT/KernelSU/kernel/feature/selinux_hide.c"
  local hooks_c="security/selinux/hooks.c"
  local selinuxfs_c="security/selinux/selinuxfs.c"
  local services_c="security/selinux/ss/services.c"

  if [ ! -f "$hide_c" ]; then
    echo "SELinux 模型适配：无 KernelSU/kernel/feature/selinux_hide.c，跳过"
    return 0
  fi
  if grep -q "fake_state" "$hide_c"; then
    echo "SELinux 模型适配：上游 selinux_hide.c 仍是 fake_state 旧模型，跳过"
    return 0
  fi
  if ! grep -q "&fake_state" "$selinuxfs_c" 2>/dev/null \
    && ! grep -q "&fake_state" "$hooks_c" 2>/dev/null \
    && ! grep -q "&fake_state" "$services_c" 2>/dev/null; then
    echo "SELinux 模型适配：源码树未引用 fake_state，跳过"
    return 0
  fi

  echo "SELinux 模型适配：BakaSU 新 selinux_hide 模型，改写 SUSFS 补丁的 fake_state 引用"
  local PY=""
  local cand
  for cand in python3 python; do
    if command -v "$cand" >/dev/null 2>&1; then PY="$cand"; break; fi
  done
  if [ -z "$PY" ]; then
    echo "::error title=SELinux 模型适配::既无 python3 也无 python，无法改写 fake_state 引用"
    return 1
  fi

  "$PY" - "$hooks_c" "$selinuxfs_c" "$services_c" <<'PY'
import io
import sys

DECL = (
    "extern struct selinux_policy *backup_sepolicy;\n"
    "extern int security_context_to_sid_with_policy(struct selinux_policy *policy, const char *scontext, u32 scontext_len, u32 *sid, u32 def_sid, gfp_t gfp_flags, u32 *orig_sid_p, int *orig_rc_p);\n"
    "extern int security_sid_to_context_with_policy(struct selinux_policy *policy, u32 sid, char **scontext, u32 *scontext_len);\n"
    "extern void security_compute_av_user_with_policy(struct selinux_policy *policy, u32 ssid, u32 tsid, u16 tclass, struct av_decision *avd);"
)

TOSID = "security_context_to_sid_with_policy(backup_sepolicy, %s, %s, %s, SECSID_NULL, GFP_KERNEL, NULL, NULL)"

RULES = [
    ("extern struct selinux_state fake_state;", DECL),
    ("fake_policy = rcu_dereference((&fake_state)->policy);", "fake_policy = backup_sepolicy;"),
    ("security_context_to_sid(&fake_state, buf, size, &sid, GFP_KERNEL)", TOSID % ("buf", "size", "&sid")),
    ("security_context_to_sid(&fake_state, value, size, &tmp_sid, GFP_KERNEL)", TOSID % ("value", "size", "&tmp_sid")),
    ("security_sid_to_context(&fake_state, sid, &canon, &len)", "security_sid_to_context_with_policy(backup_sepolicy, sid, &canon, &len)"),
    ("security_context_str_to_sid(&fake_state, scon, &ssid, GFP_KERNEL)", TOSID % ("scon", "strlen(scon)", "&ssid")),
    ("security_context_str_to_sid(&fake_state, tcon, &tsid, GFP_KERNEL)", TOSID % ("tcon", "strlen(tcon)", "&tsid")),
    ("security_compute_av_user(&fake_state, ssid, tsid, tclass, &avd)", "security_compute_av_user_with_policy(backup_sepolicy, ssid, tsid, tclass, &avd)"),
]

replaced = 0
for path in sys.argv[1:]:
    with io.open(path, "r", encoding="utf-8", errors="surrogateescape", newline="") as fh:
        src = fh.read()
    out = src
    for old, new in RULES:
        hits = out.count(old)
        if hits == 0:
            continue
        if hits != 1:
            print("::error title=SELinux 模型适配::" + path + " 中待替换串出现 %d 次（期望 1 次）：" % hits + old)
            sys.exit(1)
        out = out.replace(old, new)
        replaced += 1
    with io.open(path, "w", encoding="utf-8", errors="surrogateescape", newline="") as fh:
        fh.write(out)

leftover = []
for path in sys.argv[1:]:
    with io.open(path, "r", encoding="utf-8", errors="surrogateescape", newline="") as fh:
        if "fake_state" in fh.read():
            leftover.append(path)

if leftover:
    print("::error title=SELinux 模型适配::改写后仍有 fake_state 残留：" + " ".join(leftover))
    sys.exit(1)

print("SELinux 模型适配：完成 " + str(replaced) + " 处改写，无 fake_state 残留")
PY
}

adapt_finasu_selinux_hide_model

# 还原仅用于补丁匹配的临时源码调整
if [[ "$ANDROID_VERSION" == "android12" && "$KERNEL_VERSION" == "5.10" ]]; then
  if [[ -n "$LEGACY_SUKISU_CONFIG" && "$CURRENT_SUB" -le 43 ]]; then
    echo "还原 Android 12 5.10 base.c 临时调整"
    sed -i 's/^size_t this_len = min_t(size_t, count, PAGE_SIZE);$/int this_len = min_t(int, count, PAGE_SIZE);/' fs/proc/base.c
  fi
  if [[ "$CURRENT_SUB" -le 117 ]]; then
    echo "还原 Android 12 5.10 fdinfo.c 临时调整"
    restore_legacy_fdinfo_context
  fi
fi

# 打补丁前的临时 include 调整（补入或移除）在这里统一还原；
# 必须在补丁落地之后、编译之前，保证源码树最终与月度树一致。
restore_context_includes

if [[ "$ANDROID_VERSION" == "android13" && "$KERNEL_VERSION" == "5.15" ]]; then
  if [[ "$CURRENT_SUB" -le 41 ]]; then
    echo "还原 Android 13 5.15 临时调整"
    sed -i '/#include <linux\/mnt_idmapping.h>$/d' fs/namespace.c
    sed -i '/#include <linux\/mnt_idmapping.h>$/d' fs/open.c
    restore_legacy_fdinfo_context
    sed -i 's|i_uid_into_mnt(i_user_ns(&fi->inode), &fi->inode).val|i_uid_into_mnt(\&init_user_ns, \&fi->inode).val|g' fs/susfs.c
    sed -i 's|i_uid_into_mnt(i_user_ns(inode), inode).val|i_uid_into_mnt(\&init_user_ns, inode).val|g' fs/susfs.c
  fi
fi

if [[ "$ANDROID_VERSION" == "android14" && "$KERNEL_VERSION" == "6.1" ]]; then
  if [[ "$CURRENT_SUB" -le 25 ]]; then
    sed -i '/^#include <trace\/hooks\/sched.h>$/d' fs/proc/base.c
  fi
  if [[ "$CURRENT_SUB" -le 141 ]]; then
    echo "还原 Android 14 6.1 base.c 临时调整"
    sed -i '/^#include <linux\/dma-buf.h>$/d' fs/proc/base.c
  fi
fi

if [[ "$ANDROID_VERSION" == "android15" && "$KERNEL_VERSION" == "6.6" ]]; then
  if [[ "$CURRENT_SUB" -le 92 ]]; then
    echo "还原 Android 15 6.6 base.c 临时调整"
    sed -i '/^#include <linux\/dma-buf.h>$/d' fs/proc/base.c
  fi
  if [[ "$CURRENT_SUB" -le 57 ]]; then
    echo "还原 Android 15 6.6 memory.c 临时调整"
    sed -i '/^#include <linux\/zswap.h>$/d' mm/memory.c
  fi
fi

if [[ -n "$SUPER_FS_H_REMOVED" ]] \
  && ! grep -qF '#include <trace/hooks/fs.h>' fs/super.c; then
  echo "还原 super.c 临时调整"
  sed -i '/^#include "internal.h"$/a #include <trace/hooks/fs.h>' fs/super.c
fi

fix_missing_vm_flags_clear() {
  if [[ "$OS_PATCH_LEVEL" == "2024-11" ]] && grep -qF 'vm_flags_clear(new_vma, VM_PAD_MASK);' ./mm/mmap.c; then
    sed -i 's/vm_flags_clear(new_vma, VM_PAD_MASK);/new_vma->vm_flags \&= ~VM_PAD_MASK;/' ./mm/mmap.c
  fi
}

fix_task_mmu_show_pad() {
  local max_sub="$1"
  local excluded_patch_level="${2:-}"

  # 仅固定旧版 SUSFS 补丁会引入 goto show_pad，最新版已不再包含该代码
  if [[ -n "$LEGACY_SUKISU_CONFIG" && "$CURRENT_SUB" -le "$max_sub" ]] \
    && { [[ -z "$excluded_patch_level" ]] || [[ "$OS_PATCH_LEVEL" != "$excluded_patch_level" ]]; }; then
    sed -i -e 's/goto show_pad;/return 0;/' ./fs/proc/task_mmu.c
  fi
}

# Android 12 - 5.10 修复
if [[ "$ANDROID_VERSION" == "android12" && "$KERNEL_VERSION" == "5.10" ]]; then
  # 修复 2024-11 分支: mmap.c 调用了 vm_flags_clear()，但同分支 mm.h 未提供 helper
  fix_missing_vm_flags_clear
  fix_task_mmu_show_pad 209
fi

# Android 13 - 5.15 修复
  if [[ "$ANDROID_VERSION" == "android13" && "$KERNEL_VERSION" == "5.15" ]]; then
  # 修复 2024-11 分支: mmap.c 调用了 vm_flags_clear()，但同分支 mm.h 未提供 helper
  fix_missing_vm_flags_clear
  fix_task_mmu_show_pad 148 "2024-05"
fi

# Android 14 - 6.1 修复
if [[ "$ANDROID_VERSION" == "android14" && "$KERNEL_VERSION" == "6.1" ]]; then
  fix_task_mmu_show_pad 75 "2024-05"
fi

# Android 15 - 6.6 修复
if [[ "$ANDROID_VERSION" == "android15" && "$KERNEL_VERSION" == "6.6" ]]; then
  # 修复老版 SukiSU 6.6.50~6.6.58: task_mmu.c 打入 SUSFS 后使用 vma，但旧源码没有对应声明
  if [[ -n "$LEGACY_SUKISU_CONFIG" && "$CURRENT_SUB" -ge 50 && "$CURRENT_SUB" -le 58 ]] \
    && grep -qF 'vma = find_vma(mm, start_vaddr);' ./fs/proc/task_mmu.c; then
    TASK_MMU_PATCH="$KERNEL_PATCHES/wild/archived/susfs_fix_patches/v2.1.0/a15-6.6/task_mmu.c.patch"
    if [ ! -f "$TASK_MMU_PATCH" ]; then
      echo "::error::补丁不存在: $TASK_MMU_PATCH"
      exit 1
    fi
    cp "$TASK_MMU_PATCH" ./
    if patch -p1 --dry-run < task_mmu.c.patch >/dev/null 2>&1; then
      patch -p1 --no-backup-if-mismatch < task_mmu.c.patch
      echo "已应用 Android 15 6.6.50~6.6.58 task_mmu.c 归档修复补丁"
    else
      echo "Android 15 6.6.50~6.6.58 task_mmu.c 归档修复补丁已应用或当前上下文不匹配，跳过"
    fi
  fi
fi

# Android 16 - 6.12 修复
if [[ "$ANDROID_VERSION" == "android16" && "$KERNEL_VERSION" == "6.12" ]]; then
  # 固定旧版 SukiSU 在 6.12 上会重复定义 setresuid hook
  SETUID_HOOK="$KERNEL_ROOT/common/drivers/kernelsu/setuid_hook.c"
  if [[ -n "$LEGACY_SUKISU_CONFIG" && -f "$SETUID_HOOK" ]] \
    && grep -qF 'defined(CONFIG_KSU_MANUAL_HOOK))' "$SETUID_HOOK"; then
    sed -i 's/defined(CONFIG_KSU_MANUAL_HOOK))/!defined(CONFIG_KSU_SUSFS) \&\& defined(CONFIG_KSU_MANUAL_HOOK))/' "$SETUID_HOOK"
    echo "已修复 setuid_hook.c 重复定义问题"
  fi

  # 移植自 LingLuo17/GKI_KernelSU_SUSFS patch-1 73fe0336c（GPL-2.0）：
  # 修复 6.12 getname_flags 三参数调用（ACK 6.12 声明为 2 参数，do_faccessat 传了 3 参数导致编译失败）
  if grep -qF 'getname_flags(filename, lookup_flags, NULL)' fs/open.c; then
    sed -i 's/getname_flags(filename, lookup_flags, NULL)/getname_flags(filename, lookup_flags)/' fs/open.c
    echo "已修复 fs/open.c getname_flags 三参数问题"
  fi
fi
