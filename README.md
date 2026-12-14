# 微信定时发送

一个本地 macOS 工具，可以在指定的多伦多时间，通过 Mac 微信向选定的聊天发送一条消息。版本 1.3 使用回车键发送。运行时请保持 Mac 唤醒，将光标留在目标聊天的输入框中。

## 使用现成的 App

1. 下载并解压 [微信定时发送 1.4](dist/WeChatTimedSend-1.4-macOS-arm64.zip)。该版本适用于 Apple Silicon 和 macOS 14 或更高版本。
2. 打开 App，根据提示在「系统设置 → 隐私与安全性 → 辅助功能」中授权。
3. 在微信打开文件传输助手，然后在 App 点「十秒预演」。十秒后检查是否出现一条 `test message`。
4. 正式使用时，打开目标聊天，在 App 点「读取微信当前聊天」，核对收件人、日期、时间和正文，点「设定发送」并确认。

时间和正文可编辑。App 记录本机触发时间。对方实际收件时间取决于微信和网络。

## 提前量与校准（源码版本 1.4）

对方看到的时间由微信服务器收到消息的时刻决定。从按下回车到服务器收到需要一段时间，所以可以设置「提前量」：在整点前若干毫秒按回车，让消息尽早、但不早于整点被记录。

App 会连接 `time.apple.com` 测量本机时钟偏差（只测量，不修改系统时间），并据此校正按回车的时刻：设定发送时测量一次，等待超过两分钟时在按回车前 30 秒再测一次；校准时每条消息前都测一次。窗口中的「时钟偏差」显示最近一次结果，点「测量」可随时重测。如果连不上时间服务器，App 会询问是否沿用上次测量或按本机时钟继续；校准则会停止。

提前量需要实测，不要估算：

1. 在微信打开一个你能查看的测试联系人（不要用正式收件人），在 App 点「读取微信当前聊天」。
2. 展开「提前量校准」，填入要测试的提前量（如 `300, 250, 200, 150, 100`），点「开始校准」。App 每分钟发送一条「校准 #n 提前XXXms」，并记录实际按键时刻。
3. 全部发完后，在微信查看每条消息显示的分钟，在 App 中逐条标记为「整点」或「上一分钟」。
4. App 会显示「显示整点的最大提前」和「显示上一分钟的最小提前」。网络延迟每次不同，建议在临界值附近多测几轮，再在最小的「上一分钟」值以下留出余量，填入「提前量」。由于时钟误差已被校正，测得的提前量只反映微信和网络的延迟。

注意：微信不一定给每条消息显示时间，请先确认你查看时间的位置与对方看到的一致；需要时可加大「每条间隔」。

## 从源码构建

在安装了 Xcode 或 Xcode Command Line Tools 的 Mac 上运行以下命令。

```sh
./build.sh
```

生成的应用位于 `build/微信定时发送.app`。

如果构建时出现 `redefinition of module 'SwiftBridging'` 或 `this SDK is not supported by the compiler`，说明 Command Line Tools 中残留了旧文件 `/Library/Developer/CommandLineTools/usr/include/swift/module.modulemap`。可以重新安装 Command Line Tools，或用覆盖文件跳过它（`SWIFTFLAGS` 会传给 `swiftc`）：

```sh
echo -n > /tmp/empty.modulemap
cat > /tmp/overlay.yaml <<'YAML'
{ "version": 0, "roots": [ { "type": "file",
  "name": "/Library/Developer/CommandLineTools/usr/include/swift/module.modulemap",
  "external-contents": "/tmp/empty.modulemap" } ] }
YAML
SWIFTFLAGS="-vfsoverlay /tmp/overlay.yaml -Xcc -ivfsoverlay -Xcc /tmp/overlay.yaml" ./build.sh
```仓库中附带的压缩包保留了原版 App 的本地签名。

## 定时器测试

```sh
mkdir -p build
swiftc Sources/Timing.swift Sources/Clock.swift Tests/TimingTest.swift -o build/timing-test
./build/timing-test
```
