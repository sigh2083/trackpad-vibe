# Trackpad Vibe

一个轻量的 macOS 菜单栏工具：用 Magic Trackpad 多指手势触发键盘操作，同时保留系统原生滑动手势。

## 当前手势

- 四指轻点：发送一次右侧 Option。
- 四指静止约 0.35 秒：按住右侧 Option，抬手后松开。
- 四指明显移动：不发送按键，继续交给 macOS 处理。
- 五指快速轻点：发送一次回车。
- 五指移动或长按：不发送按键。

## 菜单栏

点击菜单栏图标可以看到：

- **当前触点** 与 **上次收到触控：N 秒前**。后者用于判断触控监听是否还活着——刚碰过触控板但这里显示很久以前，说明与触控板的绑定已失效。
- **重新连接触控板**：立即重新绑定触控设备。绑定失效时用这一项恢复，无需退出重开。
- 测试一次右 Option / 回车、请求辅助功能权限、退出。

## 断连恢复

`MTDeviceCreateDefault()` 只绑定调用那一刻的触控设备。蓝牙触控板断连重连后，旧句柄既不报错也不再送帧——菜单、图标、权限、手动测试按键全部正常，只有手势永远不再触发，是一种没有界面征兆的静默失效。

因此本程序提供三条恢复手段：

1. 菜单里的「重新连接触控板」（手动，立即生效）。
2. IOKit 设备通知：`AppleMultitouchDevice` 消失或重新出现时自动重新绑定。
3. `NSWorkspaceDidWakeNotification`：系统唤醒后自动重新绑定。

重新绑定会先松开可能按下的修饰键并清空识别器状态，避免残留按键。

## 构建与使用

当前版本面向本机自用和源码备份，已在 Apple Silicon、macOS 15.2 或更高版本验证。启动时用文件锁保证只有一份实例运行。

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
- 断连重连与睡眠唤醒恢复已实现，但**尚未在真实断连场景下验证**；菜单里的手动重连已在实际使用中验证有效。
- 不含登录自动启动、自动更新或日志轮转。自动启动需自行配置 LaunchAgent。
- 修改辅助功能授权后**必须重启本程序**才能生效，菜单里的「重新连接触控板」不能代替。
- 五指轻点在实际测试中偶尔漏识别，但未再复现五指同时误发右 Option 的问题。
- 当前使用本地 ad-hoc 签名，不是面向公众分发的 Developer ID 公证版本。
- 不联网、无订阅、无遥测。

运行日志写入 `/private/tmp/TrackpadVibe.log`。

## 许可证

MIT License，详见 [LICENSE](LICENSE)。
