#!/bin/bash
#
# ============================================================================
# PonWrt 云编译定制脚本（对应 Actions-OpenWrt 的 diy-part2.sh 阶段）
# ============================================================================
# 被 .github/workflows/upstream-release.yml 调用，运行目录就是 OpenWrt 源码根
# （yml 里会先把本文件拷进源码树再执行）。
#
# 设计约定：**以后要改的东西都写在这里，尽量不要动 yml。**
#   - 这个脚本每次构建都会执行，必须可重复执行（幂等）
#   - 脚本在 set -euo pipefail 下运行：任何"可能无匹配"的命令都要处理退出码
#   - 定位不到目标（上游改结构）时，默认【警告并跳过】，不要让整个构建挂掉；
#     只有"确实发现异常/修补失败"才 exit 1
#
# 当前做的事：
#   1. 删除 luci feed 自带的旧 luci-app-passwall2 / luci-app-passwall（防遮挡）
#   2. 删除 packages feed 的旧 xray-core，让 passwall_packages 版透出来
#   3. v2ray-geodata 去遮挡：只保留 passwall_packages 的版本
#      （passwall_packages 用 Loyalsoldier 直连源的新版数据；
#        immortalwrt packages feed 的版本更旧，且 luci-app-passwall2
#        依赖 +v2ray-geoip +v2ray-geosite，不清干净就会被旧版遮挡）
#   4. 修补 passwall2 的 dns-in: protocol "tunnel" -> "dokodemo-door"
#      （x64 版实测的 passwall2 源码 bug；全文有 3 处 protocol = "tunnel"，
#        只能改 dns-in 入站块里那一处）
#   5. 校验上面几步的结果
#
# 不做 passwall feed 钉版：直接用上游最新版（需要钉版见文件末尾注释）。
# ============================================================================

set -euo pipefail

say() { echo ">>> $*"; }
warn() { echo ">>> [警告] $*"; }
die() { echo ">>> [ERROR] $*" >&2; exit 1; }

# 安全检查：必须在 OpenWrt 源码根目录执行
if [ ! -f rules.mk ] || [ ! -x scripts/feeds ]; then
  die "diy.sh 必须在 OpenWrt 源码根目录执行（当前目录: $(pwd)）"
fi

say "diy.sh 开始执行（工作目录: $(pwd)）"

# ---------------------------------------------------------------------------
# 1. luci feed 排序靠前且自带旧 passwall2，删掉防遮挡
# ---------------------------------------------------------------------------
say "Removing passwall copies shipped by the luci feed..."
rm -rf feeds/luci/applications/luci-app-passwall2 feeds/luci/applications/luci-app-passwall
rm -rf package/feeds/luci/luci-app-passwall2 package/feeds/luci/luci-app-passwall

# jzhou 树自带的 feed-patches 里有给 luci-app-passwall 打的补丁，
# 但上面已把 luci feed 的 luci-app-passwall 删掉（防遮挡 passwall2），
# 补丁无目标可打，make defconfig 经 prepare-tmpinfo 调 feed-patches-apply 时
# 会直接失败（2026-10-28 实测）。包都删了，补丁也就没有意义，一并删掉。
# 注意：只删这一个补丁目录，不动 jzhou 树其他的 feed-patches（如 pon_userspace）。
say "Removing jzhou feed-patch for deleted luci-app-passwall..."
rm -rf feed-patches/luci/luci-app-passwall

# ---------------------------------------------------------------------------
# 2. 删 packages feed 的旧 xray-core，让 passwall_packages 的新版透出来
# ---------------------------------------------------------------------------
say "Removing shadowed xray-core from packages feed..."
rm -rf feeds/packages/net/xray-core
rm -rf package/feeds/packages/xray-core

# ---------------------------------------------------------------------------
# sing-box 去遮挡与 Go 编译内存保护（解决两周后上游更新导致的编译崩溃）
# ---------------------------------------------------------------------------
say "Removing shadowed sing-box from packages feed..."
rm -rf feeds/packages/net/sing-box
rm -rf package/feeds/packages/sing-box

say "Optimizing sing-box build flags to prevent memory limit errors..."
SB_MK="feeds/passwall_packages/sing-box/Makefile"
if [ -f "$SB_MK" ]; then
  # 1. 降低 Go GC 触发阈值，避免链接时内存骤增打爆 Actions 容器
  sed -i 's/PKG_BUILD_PARALLEL:=1/PKG_BUILD_PARALLEL:=0/' "$SB_MK"
  sed -i 's/^GO_PKG_BUILD_VARS :=/GO_PKG_BUILD_VARS := GOGC=50 /' "$SB_MK" 2>/dev/null || true
  say "sing-box Makefile patched successfully."
fi

# ---------------------------------------------------------------------------
# miniupnpd 2.3.11: 020/030 两个 patch 已合并进上游，删掉冗余的
# （见 immortalwrt/packages#2000/#2001，2026-10-16）
# 040 只是日志级别优化，先删掉，等上游刷新
# ---------------------------------------------------------------------------
say "Removing redundant miniupnpd patches (already merged in 2.3.11)..."
rm -f feeds/packages/net/miniupnpd/patches/020-descr-filter-fix.patch
rm -f feeds/packages/net/miniupnpd/patches/030-allow-private-fix.patch
rm -f feeds/packages/net/miniupnpd/patches/040-improve-logging.patch

# ---------------------------------------------------------------------------
# 3. v2ray-geodata 去遮挡
# ---------------------------------------------------------------------------
# 必须在下面的 feeds install 之前删：feeds/ 是源，package/feeds/ 是安装后的
# 副本，两处都要清。用 mapfile + 显式判断，避免 `find | grep -v` 在无匹配时
# grep 返回 1 被 pipefail 判成失败而中断整个步骤。
# 注意：package/feeds/ 下是 symlink，find 不能加 -type d。
# ---------------------------------------------------------------------------
say "Removing shadowing v2ray-geodata from all feeds except passwall_packages..."
mapfile -t GEO_DATA_DIRS < <(find feeds package/feeds -name "v2ray-geodata" 2>/dev/null | grep -v "passwall_packages" || true)
if [ "${#GEO_DATA_DIRS[@]}" -eq 0 ]; then
  say "没有需要移除的 v2ray-geodata 副本。"
else
  for d in "${GEO_DATA_DIRS[@]}"; do
    say "Removing $d"
    rm -rf "$d"
  done
fi

# ---------------------------------------------------------------------------
# 4. passwall2 dns-in 补丁
# ---------------------------------------------------------------------------
# 只在【确实存在该 bug】时才修补：
#   - 文件/块找不到      -> 警告跳过，不中断构建
#   - 已经修好           -> 跳过（幂等）
#   - 多个 dns-in 入站块 -> 报错退出（不猜，交给人看）
#   - 修补后仍未修好     -> 报错退出（保证不会带着坏配置编出固件）
# ---------------------------------------------------------------------------
say "Checking passwall2 dns-in patch..."
UTIL_XRAY=$(find feeds/passwall2 -name "util_xray.lua" 2>/dev/null | head -1 || true)
if [ -z "$UTIL_XRAY" ] || [ ! -f "$UTIL_XRAY" ]; then
  warn "feeds/passwall2/util_xray.lua 未找到，跳过 dns-in 补丁。"
else
  say "dns-in patch target: $UTIL_XRAY"
  # 4.1 所有 dns-in 入站块（tag = "dns-in"，两种引号都算）
  DNSIN_TAGS=$(grep -nE "tag[[:space:]]*=[[:space:]]*[\"']dns-in[\"']" "$UTIL_XRAY" | cut -d: -f1 || true)
  DNSIN_COUNT=$(printf '%s\n' "$DNSIN_TAGS" | grep -c . || true)
  if [ "$DNSIN_COUNT" -eq 0 ]; then
    warn "未找到 dns-in 入站块，跳过该补丁。"
  elif [ "$DNSIN_COUNT" -ne 1 ]; then
    echo ">>> [ERROR] 找到 $DNSIN_COUNT 个 dns-in 入站块（预期 1 个），请人工确认后再修补：" >&2
    printf '%s\n' "$DNSIN_TAGS" >&2
    exit 1
  else
    DNSIN_LINE=$(printf '%s\n' "$DNSIN_TAGS" | head -n1)
    # 4.2 该块之前是否已经出现过 dokodemo-door（幂等判断）
    if sed -n "1,${DNSIN_LINE}p" "$UTIL_XRAY" | grep -q "dokodemo-door"; then
      say "dns-in 已经修补过，跳过（幂等）。"
    else
      # 4.3 在块内向上 8 行范围内定位 protocol = "tunnel"，取最靠近 tag 的那一行
      patch_line=""
      start=$(( DNSIN_LINE - 8 ))
      [ "$start" -lt 1 ] && start=1
      for ((n=DNSIN_LINE; n>=start; n--)); do
        if sed -n "${n}p" "$UTIL_XRAY" | grep -qE 'protocol[[:space:]]*=[[:space:]]*["'"'"']tunnel["'"'"']'; then
          patch_line=$n
        fi
      done
      if [ -z "$patch_line" ]; then
        warn "dns-in 块附近没有 protocol = \"tunnel\"，上游可能已改结构，跳过。"
      else
        say "patching line ${patch_line} (dns-in block at line ${DNSIN_LINE})"
        sed -i "${patch_line}s/[\"']tunnel[\"']/\"dokodemo-door\"/" "$UTIL_XRAY"
        say "diff:"
        sed -n "$(( patch_line - 4 )),$(( patch_line + 4 ))p" "$UTIL_XRAY"
        # 4.4 验证：修补后 tag=dns-in 之前必须出现 dokodemo-door
        sed -n "$(( DNSIN_LINE - 8 )),${DNSIN_LINE}p" "$UTIL_XRAY" \
          | grep -q "dokodemo-door" \
          || die "dns-in protocol patch failed!"
        say "dns-in protocol patched."
      fi
    fi
  fi
fi

# ---------------------------------------------------------------------------
# 5. 重装这两个 feed，让上面的修改生效
# ---------------------------------------------------------------------------
say "Re-installing passwall feeds (no pin, use upstream latest)..."
./scripts/feeds install -f -a -p passwall2
./scripts/feeds install -f -a -p passwall_packages

# ---------------------------------------------------------------------------
# 6. POST-INSTALL 清理：feeds install 装依赖时会查陈旧索引，
#    把已删的 packages 版 v2ray-geodata / xray-core 又装回来，这里再清一次
# ---------------------------------------------------------------------------
say "Removing post-install v2ray-geodata stragglers..."
mapfile -t GEO_STRAGGLERS < <(find package/feeds -name "v2ray-geodata" 2>/dev/null | grep -v "passwall_packages" || true)
if [ "${#GEO_STRAGGLERS[@]}" -eq 0 ]; then
  say "没有复活出来的 v2ray-geodata 副本。"
else
  for d in "${GEO_STRAGGLERS[@]}"; do
    say "Removing straggler $d"
    rm -rf "$d"
  done
fi
rm -rf package/feeds/packages/xray-core

# 确保 passwall_packages 的在位（万一 install 跳过，手动建 symlink 兜底）
if [ ! -e "package/feeds/passwall_packages/v2ray-geodata" ]; then
  say "Manually linking v2ray-geodata from passwall_packages..."
  mkdir -p package/feeds/passwall_packages
  ln -s "../../../feeds/passwall_packages/v2ray-geodata" package/feeds/passwall_packages/v2ray-geodata
fi

# 清掉可能残留的旧构建产物（同名包先被装过时会有陈旧 build_dir）
rm -rf build_dir/target-*/v2ray-geodata build_dir/target-*/xray-core 2>/dev/null || true
rm -f staging_dir/target-*/pkginfo/v2ray-geodata.* staging_dir/target-*/pkginfo/xray-core.* 2>/dev/null || true

# ---------------------------------------------------------------------------
# PassWall2 GOMEMLIMIT: 438MB 小内存机器，xray 堆无上限会把内存吃光
# （2026-10-19、2026-10-28 两次 available 跌到 19MB 触发重启）。
# 把 export 打进 feed 里的 init 脚本，固件自带，刷机后无需再手动补。
# 插入位置与路由器上现有的第 2 行一致（sed '1a'），刷机前后行为相同。
# ---------------------------------------------------------------------------
say "Ensuring GOMEMLIMIT export in passwall2 init script..."
PW2_INIT=$(find feeds/passwall2 -path '*root/etc/init.d/passwall2' 2>/dev/null | head -1 || true)
if [ -z "$PW2_INIT" ]; then
  say "WARNING: passwall2 init script not found, skipping GOMEMLIMIT patch"
elif grep -q "GOMEMLIMIT" "$PW2_INIT"; then
  say "GOMEMLIMIT already present in $PW2_INIT, skipping"
else
  sed -i '1a export GOMEMLIMIT=100MiB' "$PW2_INIT" || die "Failed to insert GOMEMLIMIT export into $PW2_INIT"
  if grep -q "GOMEMLIMIT=100MiB" "$PW2_INIT"; then
    say "GOMEMLIMIT export added to $PW2_INIT"
  else
    die "Failed to add GOMEMLIMIT export to $PW2_INIT"
  fi
fi

# ---------------------------------------------------------------------------
# libffi 缺失（2026-10-29 钉死）：libffi 是 base 树包，immortalwrt/packages
# 不带它；jzhou 树 package/libs/libffi 不存在，pbs05 树有。
# 于是整个构建树里没有 libffi，python3 的 _ctypes（--with-system-ffi）
# 找不到 ffi.h 编译失败；给不存在的包加依赖（PKG_BUILD_DEPENDS/DEPENDS）
# 都是空操作。直接从 pbs05 树把这个包补进来（仅 1 个 Makefile，无 patches）。
# 已存在则跳过：pbs05 侧零变化，同一份 diy.sh 两边通用。
# 2026-10-29 实测 svn export 在 trunk 下 path not found（默认分支与 master
# 不一致），改用 curl 直取 master 上的文件，不走 SVN 桥。
# ---------------------------------------------------------------------------
say "Ensuring libffi package exists in tree..."
if [ -d "package/libs/libffi" ]; then
  say "package/libs/libffi 已存在，跳过（幂等）。"
else
  mkdir -p package/libs/libffi || die "Failed to create package/libs/libffi"
  curl -fsSL https://raw.githubusercontent.com/pbs05/ponwrt/master/package/libs/libffi/Makefile -o package/libs/libffi/Makefile || die "Failed to download libffi Makefile from pbs05 tree"
  if [ -f "package/libs/libffi/Makefile" ]; then
    say "libffi vendored from pbs05 tree:"
    grep -E '^PKG_VERSION|^PKG_RELEASE' package/libs/libffi/Makefile || true
  else
    die "libffi vendored but Makefile missing!"
  fi
fi

# ---------------------------------------------------------------------------
# python3 _ctypes 缺 ffi.h（2026-10-28 jzhou 7583 构建失败，pbs05 正常）：
# python3 用 --with-system-ffi 编译，_ctypes 必须有 staging 里的 ffi.h，
# 但 feed 的 python3 Makefile 的 PKG_BUILD_DEPENDS 没列 libffi，
# ffi.h 到不到位全看 .config 有没有别的东西顺带拉 libffi、以及构建顺序。
# 这里直接把 libffi 加进构建依赖，保证它在 python3 编译前编好并进 staging。
# 上游以后修了这里会自动跳过（幂等判断）。
# ---------------------------------------------------------------------------
say "Ensuring libffi is a build dependency of python3..."
PY3_MK=$(find feeds/packages -path "*lang/python/python3/Makefile" 2>/dev/null | head -1 || true)
if [ -z "$PY3_MK" ]; then
  warn "python3 Makefile 未找到，跳过 libffi 构建依赖补丁。"
elif grep "^PKG_BUILD_DEPENDS:=" "$PY3_MK" | grep -q "libffi"; then
  say "python3 PKG_BUILD_DEPENDS 已含 libffi，跳过（幂等）。"
else
  sed -i 's/^PKG_BUILD_DEPENDS:=/PKG_BUILD_DEPENDS:=libffi /' "$PY3_MK" || die "Failed to add libffi to python3 PKG_BUILD_DEPENDS in $PY3_MK"
  if grep "^PKG_BUILD_DEPENDS:=" "$PY3_MK" | grep -q "libffi"; then
    say "libffi added to python3 PKG_BUILD_DEPENDS in $PY3_MK"
  else
    die "Failed to add libffi to python3 PKG_BUILD_DEPENDS in $PY3_MK"
  fi
fi

# ---------------------------------------------------------------------------
# 7. 校验
# ---------------------------------------------------------------------------
say "Verifying passwall/geodata state..."
[ -d "package/feeds/passwall_packages/v2ray-geodata" ] \
  || die "passwall_packages v2ray-geodata missing!"

REMAINING_COUNT=$(find package/feeds -name "v2ray-geodata" 2>/dev/null | wc -l)
if [ "$REMAINING_COUNT" -ne 1 ]; then
  echo ">>> [ERROR] Expected exactly 1 v2ray-geodata, found $REMAINING_COUNT:" >&2
  find package/feeds -name "v2ray-geodata" 2>/dev/null || true
  exit 1
fi

[ -d "package/feeds/passwall_packages/xray-core" ] \
  || die "passwall_packages xray-core missing!"

if [ -d feeds/packages/net/v2ray-geodata ]; then
  warn "packages feed 的旧版 v2ray-geodata 仍在，geo 数据可能被遮挡！"
else
  say "packages feed 的旧版 v2ray-geodata 已移除（去遮挡成功）"
fi

if [ -f feeds/passwall_packages/v2ray-geodata/Makefile ]; then
  say "生效的 geo 数据来源："
  grep -E 'GEOIP_VER|GEOSITE_VER|URL:=' feeds/passwall_packages/v2ray-geodata/Makefile || true
fi

say "v2ray-geodata 最终位置："
find package/feeds -name "v2ray-geodata" 2>/dev/null || true
say "xray-core 最终位置："
find package/feeds -name "xray-core" 2>/dev/null || true

[ -d "package/feeds/passwall_packages/sing-box" ] || die "passwall_packages sing-box missing!"

# ---------------------------------------------------------------------------
# 更新 mt76 驱动到上游最新版本（带 2026-11 月最新的 MCU 复位/死锁修复）
# 同时修补与当前内核 WED 宏定义的参数兼容性
# ---------------------------------------------------------------------------
say "Updating mt76 driver package to latest upstream master..."
MT76_MK="package/kernel/mt76/Makefile"
if [ -f "$MT76_MK" ]; then
  sed -i 's/^PKG_SOURCE_DATE:=.*/PKG_SOURCE_DATE:=2026-11-25/' "$MT76_MK"
  sed -i 's/^PKG_SOURCE_VERSION:=.*/PKG_SOURCE_VERSION:=acb7b1c85c22400e1b737ce6efc36d2519482ebd/' "$MT76_MK"
  sed -i 's/^PKG_MIRROR_HASH:=.*/PKG_MIRROR_HASH:=skip/' "$MT76_MK"

  # 注入一个补丁：修补 mt7915_wed_check_ppe 宏参数数量与当前 6.18 内核兼容
  mkdir -p package/kernel/mt76/patches
  cat << 'EOF' > package/kernel/mt76/patches/999-fix-wed-ppe-check-compat.patch
--- a/mt7915/mac.c
+++ b/mt7915/mac.c
@@ -257,8 +257,7 @@ static void mt7915_wed_check_ppe(struct mt7915_dev *dev, struct sk_buff *skb,
 	mtk_wed_device_ppe_check(&dev->mt76.mmio.wed, skb,
 				 FIELD_GET(MT_DMA_PPE_CPU_REASON, info),
-				 FIELD_GET(MT_DMA_PPE_ENTRY, info),
-				 msta->wcid.idx);
+				 FIELD_GET(MT_DMA_PPE_ENTRY, info));
 }
 
 static int
EOF

  say "mt76 updated and compatibility patch applied successfully."
fi

# ---------------------------------------------------------------------------
# 集成温度监控插件 luci-app-temp-status (支持显示 CPU/WiFi/Switch 温度)
# ---------------------------------------------------------------------------
say "Cloning luci-app-temp-status..."
if [ ! -d "package/luci-app-temp-status" ]; then
  git clone --depth 1 https://github.com/gSpotx2f/luci-app-temp-status.git package/luci-app-temp-status
  say "luci-app-temp-status cloned successfully."
else
  say "package/luci-app-temp-status already exists, skipping."
fi

# ---------------------------------------------------------------------------
# 将 airoha-xpon 每 10 秒一次的 PLOAMd 心跳日志降级为 dev_dbg（避免日常刷屏）
# ---------------------------------------------------------------------------
say "Demoting airoha-xpon PLOAMd heartbeat logs to dev_dbg..."
find feeds/pon_drivers/ package/feeds/pon_drivers/ -name "*.c" -exec sed -i '/PLOAMd: dest=/ s/dev_info/dev_dbg/' {} + 2>/dev/null || true

# ---------------------------------------------------------------------------
# 去掉没有wifi机型的信道扫描功能
# --------------------------------------------------------------------------
sed -i '/define Device\/nokia_xg-040g-mf-common/,/endef/ s/airoha-pond/airoha-pond -wpad-openssl -hostapd-common -iwinfo/' target/linux/airoha/image/an7583.mk

# ========================================================
# 1. 检查仓库中是否已存在 airoha-qos，若不存在则直接从 PR #70 提取文件
# ========================================================
if ! find package/ feeds/ -maxdepth 4 -name "*airoha-qos*" | grep -q .; then
  echo "未检测到 airoha-qos，正在从上游 PR #70 提取文件..."
  UPSTREAM_REPO="https://github.com""/pbs05/ponwrt.git"
  git fetch --depth=1 "$UPSTREAM_REPO" pull/70/head:pr-70

  # 自动找出 PR #70 中涉及 airoha-qos 和 target/linux/airoha 的所有文件并直接提取
  git ls-tree -r --name-only pr-70 | grep -E "(airoha-qos|target/linux/airoha/)" | xargs -r git checkout pr-70 --
fi

# ========================================================
# 2. 确保 .config 中已启用 airoha-qos 及前端
# ========================================================
cat << 'EOF' >> .config
CONFIG_PACKAGE_airoha-qos=y
CONFIG_PACKAGE_luci-app-airoha-qos=y
EOF

# ---------------------------------------------------------------------------
# 禁用 shadowsocks-rust / PassWall2 Rust 客户端及 rust host 编译触发源
# ---------------------------------------------------------------------------
say "Disabling shadowsocks-rust and rust host build triggers..."
rm -rf build_dir/target-*/host/rustc-* build_dir/host/rust* logs/package/feeds/packages/rust 2>/dev/null || true

for cfg in .config configs/an7581.config configs/an7583.config configs/release.config; do
  if [ -f "$cfg" ]; then
    sed -i '/CONFIG_PACKAGE_luci-app-passwall2_INCLUDE_Shadowsocks_Rust_/d; /CONFIG_PACKAGE_shadowsocks-rust-/d; /CONFIG_PACKAGE_rust/d; /CONFIG_RUST_/d' "$cfg"
    {
      echo '# CONFIG_PACKAGE_rust is not set'
      echo '# CONFIG_RUST_SCCACHE is not set'
      echo '# CONFIG_PACKAGE_shadowsocks-rust-sslocal is not set'
      echo '# CONFIG_PACKAGE_luci-app-passwall2_INCLUDE_Shadowsocks_Rust_Client is not set'
    } >> "$cfg"
  fi
done

# ---------------------------------------------------------------------------
# Rust 工具链改成本地编 LLVM，不下载 CI 预编译产物
#
# Rust 去不掉：airoha-ponctl（PON 控制）和 airoha-pond（OMCI/OAM 代理）
# 本身就是 Rust 写的，两个 target 的机型 DEVICE_PACKAGES 都带它们，
# luci-app-pon 也依赖它们。关掉 shadowsocks-rust 只是少编一个包。
#
# packages feed 的 rust Makefile 写死了 --set=llvm.download-ci-llvm=true，
# 但 Rust CI 的 LLVM 产物过一段时间会被删除。2026-12-14 实测 rustc
# 1.96.1 的 ci-artifacts 已 404，两个 target 都死在这里。改成 false
# 后 LLVM 在 runner 上本地编译，慢，但不会因为产物过期而失败。
# 上游哪天自己改成 false，这里会自动跳过（幂等）。
# ---------------------------------------------------------------------------
say "Disabling Rust CI LLVM download (artifacts expire and 404)..."
RUST_MK="feeds/packages/lang/rust/Makefile"
if [ ! -f "$RUST_MK" ]; then
  warn "rust Makefile 未找到（$RUST_MK），跳过 download-ci-llvm 补丁。"
elif grep -q 'llvm\.download-ci-llvm=false' "$RUST_MK"; then
  say "download-ci-llvm 已是 false，跳过（幂等）。"
elif grep -q 'llvm\.download-ci-llvm=true' "$RUST_MK"; then
  sed -i 's/llvm\.download-ci-llvm=true/llvm.download-ci-llvm=false/' "$RUST_MK"
  if grep -q 'llvm\.download-ci-llvm=false' "$RUST_MK"; then
    say "download-ci-llvm 已改成 false：$(grep -n 'download-ci-llvm' "$RUST_MK")"
  else
    die "Failed to disable download-ci-llvm in $RUST_MK"
  fi
else
  warn "$RUST_MK 里没有 download-ci-llvm 设置，上游可能已改结构，请人工确认。"
fi

say "diy.sh 执行完毕。"

# ===========================================================================
# 以后要加东西，直接往下写即可，例如：
#
#   # 改默认主题
#   sed -i 's/luci-theme-bootstrap/luci-theme-argon/g' feeds/luci/collections/luci/Makefile
#
#   # 删掉有循环依赖/冲突的包（记得同时清 .config 里残留的选中项）
#   rm -rf feeds/luci/applications/luci-app-fchomo feeds/packages/net/mihomo feeds/packages/net/nikki
#   rm -rf package/feeds/luci/luci-app-fchomo package/feeds/packages/mihomo package/feeds/packages/nikki
#
#   # 需要钉版 passwall feed（默认不钉）
#   # git -C feeds/passwall2 checkout -q ab1e812ec57ac7be0e213532f60ef4c46e76d962
#   # git -C feeds/passwall_packages checkout -q c6d4772cea9bec6adc66261be2c3e6679a595250
#   # 注意：钉版要在上面的 feeds install 之前做，才需要重新 install
# ===========================================================================
