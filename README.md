# 微信定时发送

一个本地 macOS 工具，可以在指定的多伦多时间，通过 Mac 微信向选定的聊天发送一条消息。版本 1.3 使用回车键发送。运行时请保持 Mac 唤醒，将光标留在目标聊天的输入框中。

## 使用现成的 App

1. 下载并解压 [微信定时发送 1.3](dist/WeChatTimedSend-1.3-macOS-arm64.zip)。该版本适用于 Apple Silicon 和 macOS 14 或更高版本。
2. 打开 App，根据提示在「系统设置 → 隐私与安全性 → 辅助功能」中授权。
3. 在微信打开文件传输助手，然后在 App 点「十秒预演」。十秒后检查是否出现一条 `test message`。
4. 正式使用时，打开目标聊天，在 App 点「读取微信当前聊天」，核对收件人、日期、时间和正文，点「设定发送」并确认。

时间和正文可编辑。App 记录本机触发时间。对方实际收件时间取决于微信和网络。

## 从源码构建

在安装了 Xcode 或 Xcode Command Line Tools 的 Mac 上运行以下命令。

```sh
./build.sh
```

生成的应用位于 `build/微信定时发送.app`。仓库中附带的压缩包保留了原版 App 的本地签名。

## 定时器测试

```sh
mkdir -p build
swiftc Sources/Timing.swift Tests/TimingTest.swift -o build/timing-test
./build/timing-test
```
