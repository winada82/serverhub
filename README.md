# ServerHub

自用 iOS 服务器管理 App（免费 Apple ID 签名，不上架分发）。

- **App**: SwiftUI，模块化设计，第一个模块是「资源监控」（CPU / 内存 / 显卡 / 风扇 / 磁盘 / 网络）
- **服务器端**: 一个轻量 Python Agent，暴露 JSON 接口供 App 拉取数据
- **编译**: 本机是 Windows，用 GitHub Actions 的免费 Mac runner 编译出未签名 `.ipa`
- **安装**: 用 SideLoadly 以免费 Apple ID 签名装进 iPhone（每 7 天需重签，见下文）

## 目录结构

```
App/            SwiftUI 入口 + 根界面
Core/           数据模型、配置存储、HTTP 客户端、轮询状态管理
Modules/        功能模块（Monitoring = 资源监控）
Features/       模块中心、设置页
agent/          服务器端监控 Agent（Python）
.github/workflows/  CI 打包流水线
project.yml     XcodeGen 工程定义（CI 上自动生成 .xcodeproj）
```

## 一、服务器端：部署监控 Agent

1. 把 `agent/` 目录拷到服务器（如 `/opt/serverhub/`）
2. 安装依赖并启动：

```bash
pip install -r requirements.txt
# 建议设置一个 token, 与 App 设置页里填的一致
SERVERHUB_TOKEN=你的令牌 python3 monitor_agent.py
```

3. （推荐）注册为 systemd 服务开机自启：

```bash
sudo cp monitor_agent.py serverhub-agent.service /opt/serverhub/
# 按需编辑 serverhub-agent.service 里的路径和 TOKEN
sudo systemctl daemon-reload
sudo systemctl enable --now serverhub-agent
```

4. 放行的话记得开防火墙端口：`9800`（或你改的端口）

验证：浏览器访问 `http://服务器IP:9800/api/v1/metrics` 应返回 JSON。

可选增强：
- 风扇转速需要 `lm-sensors`：`sudo apt install lm-sensors && sudo sensors-detect`
- NVIDIA 显卡需要 `nvidia-smi`（装驱动自带）

## 二、编译 IPA（GitHub Actions）

1. 在 GitHub 上新建一个**私有**仓库，然后：

```powershell
cd D:\iosAPP
git init
git add .
git commit -m "init"
git remote add origin https://github.com/你的用户名/仓库名.git
git push -u origin main
```

2. push 后 Actions 自动开始编译（约 5~10 分钟）
3. 编译完成后，到仓库 **Actions → 对应运行 → Artifacts** 下载 `ServerHub-unsigned-ipa`
   （也可以在手机/电脑上直接打开 Actions 页面下载）

## 三、安装到 iPhone（SideLoadly + 免费 Apple ID）

1. Windows 上安装 [SideLoadly](https://github.com/idevicajailbreak/sideloadly/releases)（或 SideStore）
   - 首次使用需要装 Apple 驱动：安装 Microsoft Store 的「Apple 设备」App 或 iTunes
2. iPhone 用数据线连接电脑，SideLoadly 里：
   - 拖入下载好的 `ServerHub-unsigned.ipa`
   - 登录你的 Apple ID（免费的即可）
   - 点 Start，等待签名安装完成
3. iPhone 上信任证书：**设置 → 通用 → VPN与设备管理 → 信任**

## 四、关于 7 天有效期（免费签名限制）

免费 Apple ID 签名的 App **7 天后会打不开**，重签方法（任选）：

- **手动**: 用 SideLoadly 重新签一次 ipa 装上去（1 分钟）
- **自动**: 用 SideStore 配对一次后可以后台自动续期，无感使用
- 将来如果买 $99/年 开发者账号，有效期变 1 年，且可用 TestFlight

## 五、App 使用

1. 打开 App → 「设置」→ 填写服务器地址（运行 Agent 那台机器的 IP）、端口 9800、Token
2. 点「测试连接」确认
3. 「监控」页查看实时数据，下拉可刷新

## 六、后续模块规划

- SSH 终端（手机执行命令）
- 服务管理（Docker / systemd 启停）
- 告警通知（超限推送）

新增模块的建议做法：在 `agent/` 加接口 + 在 `Modules/` 加新目录 + 在 `ModulesView` 注册。

## 七、本机 Swift 工具链（Linux，仅限服务端 / 命令行 Swift）

本机（Ubuntu 26.04 x86_64）已通过 apt 安装开源 Swift 工具链 `swiftlang 6.1.3`（Ubuntu universe 源，等同 swift.org 的 Linux 版）：

```bash
sudo apt-get install -y swiftlang
```

注意 Ubuntu 打包时漏建了 `swift`、`swift-package`、`swift-test` 等软链（只给了 `swiftc`/`swift-build`/`swift-run`），已手工补齐：

```bash
cd /usr/bin && for b in swift swift-package swift-test swift-format swift-symbolgraph-extract swift-plugin-server sourcekit-lsp docc; do \
  [ -e "$b" ] || ln -s ../libexec/swift/bin/$b $b; done
```

**能做**：编译运行跨平台 Swift 代码（Foundation + swift-nio / swift-nio-ssh / swift-crypto 均可用），例如 `tools/sshprobe` 探针：

```bash
cd tools/sshprobe
swift build              # 首次约 1~2 分钟，拉依赖 + 编译，.build 约 400MB
swift run sshprobe       # 或直接执行 .build/debug/sshprobe
```

**不能做**：没有 Xcode / iOS SDK / 模拟器，所以不能 `xcodegen` + `xcodebuild` 编译 App、打不出 `.ipa`（SwiftUI 源码直接 typecheck 会报 `no such module 'SwiftUI'`）。iOS 应用构建仍然走 GitHub Actions 的 macOS runner。

已实测：`swift --version` → 6.1.3；`hello.swift` 编译运行正常；`tools/sshprobe` 在 Linux 上编译通过，连接信息通过环境变量提供（`SSH_PROBE_HOST` / `SSH_PROBE_USER` / `SSH_PROBE_PASSWORD` 等，禁止硬编码进源码），跑通 A/B/C 三组 exec 探针（含 cwd 跟踪），仅剩 Swift 6 并发 `Sendable` 警告（Swift 5 语言模式下不报错）。

## 备注

- 以后如果有 Mac：`brew install xcodegen && xcodegen generate && open ServerHub.xcodeproj` 即可本地开发调试
- Bundle ID 在 `project.yml` 里（`com.winad.serverhub`），可自行修改
