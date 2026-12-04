#!/bin/bash
# 不用 xcodebuild 的自动签名，直接装真机。
#
# 为什么要这条路径：这台机器上 `xcodebuild -allowProvisioningUpdates` 会报
# "No Accounts: Add a new account in Accounts settings"，但 Xcode GUI 里账号明明是好的。
# 原因是 GUI 与 CLI 访问钥匙串令牌的 ACL 路径不同，CLI 拿不到令牌也没法弹窗授权。
#
# 所以流程拆成两半：
#   1. 编译：CODE_SIGNING_ALLOWED=NO，完全不碰账号。
#   2. 签名：用本机已有的证书 + 已落盘的 profile 自己 codesign。
#
# 前提（只需做一次）：
#   - Xcode GUI 里 ⌘R 跑成功过一次，让 profile 落到
#     ~/Library/Developer/Xcode/UserData/Provisioning Profiles/
#   - 之后 7 天内本脚本可以随便重装，不再需要 GUI，也不再需要账号。
#
# 用法: tools/install_manual.sh [设备 UDID]
set -uo pipefail

cd "$(dirname "$0")/.." || exit 1

PROJ="YEMusicPlus.xcodeproj"
SCHEME="YEMusicPlus"
BUNDLE_ID="com.zed.yemusicplus"
DD="build_device"
APP="$DD/Build/Products/Debug-iphoneos/FlowMusic.app"
PROFILE_DIR="$HOME/Library/Developer/Xcode/UserData/Provisioning Profiles"

UDID="${1:-00008150-00144DCA2244401C}"

step() { echo ""; echo "=== $* ==="; }

# ── 1. 找 profile ────────────────────────────────────────────────
step "1/5 找描述文件"
PROF=$(ls -t "$PROFILE_DIR"/*.mobileprovision 2>/dev/null | head -1)
if [ -z "$PROF" ]; then
  echo "!! 没有描述文件。先在 Xcode GUI 里打开项目按 ⌘R 跑一次（只需一次），"
  echo "   让 Xcode 去 Apple 换一份 profile 下来，再回来运行本脚本。"
  exit 2
fi
# PlistBuddy 用冒号分隔层级；plutil 会把 key 里的点当分隔符，不能用来读这些键。
security cms -D -i "$PROF" > /tmp/_prof.plist 2>/dev/null
EXP=$(/usr/libexec/PlistBuddy -c "Print :ExpirationDate" /tmp/_prof.plist 2>/dev/null)
echo "   profile: $(basename "$PROF")"
echo "   过期:    ${EXP:-未知}（免费账号 7 天，过期就回 Xcode 按一次 ⌘R）"

# ── 2. 选证书 ────────────────────────────────────────────────────
# 钥匙串里可能有两张同名证书：一张被 Apple 吊销过、一张有效。
# codesign 用名字会报 "ambiguous"，所以这里直接取哈希，并排除 REVOKED。
step "2/5 选签名证书"
IDENTITY=$(security find-identity -p codesigning 2>/dev/null \
           | grep "Apple Development" | grep -v "REVOKED" \
           | head -1 | awk '{print $2}')
if [ -z "$IDENTITY" ]; then
  echo "!! 没找到可用的开发证书（可能都已吊销）。"
  echo "   在 Xcode → Settings → Accounts → Manage Certificates 里重新生成一张。"
  exit 3
fi
echo "   证书: $IDENTITY"

# ── 3. 编译（不签名）────────────────────────────────────────────
# ENABLE_DEBUG_DYLIB=NO 很关键：iOS 26 的 Debug 构建会拆出 FlowMusic.debug.dylib，
# 手工 codesign 只签主包时那个 dylib 是裸的，安装后 dyld 直接报
# "Library not loaded ... missing code signature" 然后闪退。
step "3/5 编译（不签名）"
rm -rf "$APP"
xcodebuild -project "$PROJ" -scheme "$SCHEME" -configuration Debug \
  -destination 'generic/platform=iOS' \
  -derivedDataPath "$DD" \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO \
  ENABLE_DEBUG_DYLIB=NO \
  build 2>&1 | grep -E "error:|BUILD " | head -10
if [ ! -d "$APP" ]; then echo "!! 编译失败，产物不存在"; exit 4; fi

# ── 4. 签名 ─────────────────────────────────────────────────────
step "4/5 签名"
TEAM=$(/usr/libexec/PlistBuddy -c "Print :Entitlements:com.apple.developer.team-identifier" /tmp/_prof.plist 2>/dev/null)
[ -z "$TEAM" ] && TEAM="A86RJ2Q4F6"

cat > /tmp/_flowmusic_ent.plist <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>application-identifier</key><string>$TEAM.$BUNDLE_ID</string>
    <key>com.apple.developer.team-identifier</key><string>$TEAM</string>
    <key>get-task-allow</key><true/>
</dict>
</plist>
PLIST

cp "$PROF" "$APP/embedded.mobileprovision"
codesign -f -s "$IDENTITY" --entitlements /tmp/_flowmusic_ent.plist --generate-entitlement-der "$APP" 2>&1 | head -2

if ! codesign --verify --strict "$APP" 2>/dev/null; then
  echo "!! 签名校验失败："
  codesign --verify --strict "$APP" 2>&1 | head -3
  exit 5
fi
echo "   签名校验通过"

# ── 5. 安装并启动 ───────────────────────────────────────────────
step "5/5 安装并启动"
xcrun devicectl device install app --device "$UDID" "$APP" 2>&1 \
  | grep -E "App installed|bundleID|error|Error" | head -6
xcrun devicectl device process launch --terminate-existing --device "$UDID" "$BUNDLE_ID" 2>&1 | tail -2

echo ""
echo "完成。若手机上闪退，用这条看原因："
echo "  xcrun devicectl device process launch --console --terminate-existing --device $UDID $BUNDLE_ID"
