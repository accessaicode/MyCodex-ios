# MyCodex iOS

用 iPhone 连接电脑上的 [MyCodex](https://github.com/accessaicode/MyCodex)，在手机上查看工作区、继续对话、处理审批，接收任务完成提醒。任务在电脑上执行。

## 安装与配对

1. 在 iOS 17 或更高版本的设备上[加入官方 TestFlight 内测](https://testflight.apple.com/join/Gj7xJPw1)。App Store 另有一款同名应用，与本项目无关，请留意下载来源。
2. 在电脑上安装 MyCodex 9.0 或更高版本，打开“账户 › 账号与云服务”注册或登录。手机端登录同一账号。
3. 在手机的“我的电脑”中选择电脑并发出邀请，在电脑的“账户 › 设备连接”中同意。配对一次即可切换这台电脑开放的 Windows、WSL 和 SSH 目标。

手机连接需要 MyCodex 会员，电脑端的本地功能继续免费使用。此仓库包含 iOS 客户端源码，云服务和中继服务由 MyCodex 团队运营。

## 构建与测试

项目使用 Swift 6 和 UIKit。用 Xcode 27 打开 `MyCodex.xcodeproj`，选择 `MyCodex` 方案和 iOS 模拟器。按 ⌘R 运行，按 ⌘U 运行单元测试和界面测试。

模拟器无需配置开发团队。真机调试请使用自己的 Bundle ID 和签名，在 `Configuration/Signing.local.xcconfig` 中设置 `MYCODEX_COMPANY_TEAM`。请勿提交本地签名配置或证书。

本地 TLS 集成测试需要 Python 3 和支持 `req -not_before/-not_after` 的 OpenSSL。未配置时，这组测试会跳过。要运行它们，先在仓库根目录启动测试服务并保持运行。

```sh
python3 scripts/tls-fixture.py --metadata artifacts/validation/tls-fixture.json
```

在另一个终端进入仓库根目录，将 `SIMULATOR_UDID` 设为本机模拟器的标识符，再运行以下命令。测试结束后，在第一个终端按 Ctrl+C 停止服务。

```sh
TEST_RUNNER_MYCODEX_TLS_FIXTURE_JSON="$(cat artifacts/validation/tls-fixture.json)" \
xcodebuild -project MyCodex.xcodeproj -scheme MyCodex \
  -destination "platform=iOS Simulator,id=$SIMULATOR_UDID" \
  -parallel-testing-enabled NO -maximum-concurrent-test-simulator-destinations 1 test
```

## 许可与相关项目

本项目采用 [MIT 许可](LICENSE)。另见[隐私说明](MyCodex/Resources/PrivacyNotice.txt)、[第三方许可与致谢](MyCodex/Resources/ThirdPartyNotices.txt)和[测试数据来源](MyCodexTests/ProtocolFixtures/README.md)。

[Windows 客户端](https://github.com/accessaicode/MyCodex) · [Android 客户端](https://github.com/accessaicode/MyCodex-android) · [认证后台](https://github.com/accessaicode/MyCodex-auth-host)
