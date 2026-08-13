# Trackpad Vibe

一个轻量的 macOS 菜单栏工具：用 Magic Trackpad 多指手势触发键盘操作，同时保留系统原生滑动手势。

## 当前手势

- 四指轻点：发送一次右侧 Option。
- 四指静止约 0.35 秒：按住右侧 Option，抬手后松开。
- 四指明显移动：不发送按键，继续交给 macOS 处理。
- 五指快速轻点：发送一次回车。
- 五指移动或长按：不发送按键。

## 构建与使用

当前版本面向本机自用和源码备份，已在 Apple Silicon、macOS 15.2 或更高版本验证。

1. 安装 Xcode Command Line Tools：`xcode-select --install`。
2. 在项目目录运行：`./build.sh`。
3. 打开 `build/Trackpad Vibe.app`。
4. 在“系统设置 → 隐私与安全性 → 辅助功能”中允许 Trackpad Vibe 控制电脑。

也可以运行识别器自测：

```bash
"build/Trackpad Vibe.app/Contents/MacOS/TrackpadVibe" --self-test
```

## 当前边界

- 触控读取依赖 Apple 未公开的 `MultitouchSupport.framework`，macOS 更新后可能需要重新验证。
- 当前构建为 Apple Silicon `arm64`，尚未验证 Intel Mac。
- 尚未实现登录自动启动、触控板断开重连、睡眠唤醒恢复、自动更新或日志轮转。
- 五指轻点在实际测试中偶尔漏识别，但未再复现五指同时误发右 Option 的问题。
- 当前使用本地 ad-hoc 签名，不是面向公众分发的 Developer ID 公证版本。
- 不联网、无订阅、无遥测。

运行日志写入 `/private/tmp/TrackpadVibe.log`。
