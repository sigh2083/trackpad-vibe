#!/bin/zsh
# Trackpad Vibe 更新脚本
# 做的事：自测 → 编译 → 查杂散副本 → 备份现装版 → 装机 → 拉起 → 报告下一步
# 不做的事：tccutil reset 和辅助功能授权（属系统安全设置，由你本人执行，脚本最后会打印命令）
set -euo pipefail

proj="${0:A:h}"
label="com.sigh2083.TrackpadVibe"
app="/Applications/Trackpad Vibe.app"
uid=$(id -u)
stamp=$(date +%Y-%m-%d-%H%M)

echo "==> 1/6 编译"
"$proj/build.sh" >/dev/null

echo "==> 2/6 自测"
if ! "$proj/build/Trackpad Vibe.app/Contents/MacOS/TrackpadVibe" --self-test; then
  echo "❌ 自测未通过，已中止，未改动任何已装文件"; exit 1
fi

echo "==> 3/6 查杂散副本（2026-08-27 踩过：/tmp 里的旧副本会把授权绑错）"
# 必须用 find 不能用 mdfind —— Spotlight 不索引 /tmp
strays=$(find / -maxdepth 8 -name "Trackpad Vibe.app" -not -path "*/Volumes/*" \
         -not -path "$app" -not -path "$proj/build/*" 2>/dev/null || true)
if [[ -n "$strays" ]]; then
  echo "⚠️  发现杂散副本，授权可能绑错，建议先删掉："
  echo "$strays" | sed 's/^/     /'
  echo -n "     现在删除它们吗？[y/N] "; read -r ans
  [[ "$ans" == "y" ]] && echo "$strays" | while read -r s; do rm -rf "$s"; done && echo "     已删除"
else
  echo "    干净，只有 /Applications 和 build/"
fi

echo "==> 4/6 备份现装版本（同签名副本，回滚不需重新授权）"
if [[ -d "$app" ]]; then
  mkdir -p "$HOME/Developer/MagicTrackpadGesture/rollback-$stamp"
  ditto -c -k --sequesterRsrc --keepParent "$app" \
    "$HOME/Developer/MagicTrackpadGesture/rollback-$stamp/TrackpadVibe-rollback.app.zip"
  echo "    → rollback-$stamp/"
fi

echo "==> 5/6 装机"
launchctl bootout "gui/$uid/$label" 2>/dev/null || true
sleep 1
rm -rf "$app"
cp -R "$proj/build/Trackpad Vibe.app" /Applications/
codesign --verify "$app" || { echo "❌ 装完签名校验失败"; exit 1; }

echo "==> 6/6 拉起"
launchctl bootstrap "gui/$uid" "$HOME/Library/LaunchAgents/$label.plist" 2>/dev/null || \
  launchctl kickstart -k "gui/$uid/$label"
sleep 2

echo
if tail -20 /private/tmp/TrackpadVibe.log | grep -q "accessibility=1"; then
  echo "✅ 授权仍然有效，不用做任何事，直接用。"
else
  echo "⚠️  授权已失效（换签名的正常现象）。依次执行："
  echo
  echo "    tccutil reset All $label"
  echo "    launchctl kickstart -k gui/$uid/$label"
  echo "    # 弹窗点「允许」，然后："
  echo "    launchctl kickstart -k gui/$uid/$label"
  echo "    tail -3 /private/tmp/TrackpadVibe.log     # 看到 accessibility=1 就好了"
fi
