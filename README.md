# iOS 版（云构建 + 侧载）

iPhone 上要装一个自己编译的 App，绕不开苹果的签名体系。这个仓库用
**GitHub Actions 的 macOS 机器**编译，你在 Windows 上只负责三件事：下载产物、注入资源、侧载。

> ✅ 状态：CI 已跑通（`build-ipa` 绿）。macOS runner 用 `macos-15` ——
> macOS 14 镜像已于 2026-11-02 退役，写 `macos-14` 会被秒取消，写 `macos-13` 会一直排队。

## 为什么不是"直接给你一个 IPA"

iOS 的编译器、SDK、`codesign` 只存在于 macOS；iPhone 也只安装"用某个 Apple ID 签过名"的 App。
所以流程被拆成三段：

```
Windows: 推代码 ──▶ GitHub macOS 机器: 编译出「薄 IPA」(约 1.3 MB)
                              │
Windows: 注入 870 MB 游戏资源 ◀┘
                              │
Windows: Sideloadly 用你的 Apple ID 重签 ──▶ 装进 iPhone（7 天有效）
```

把 870 MB 塞进 git 或每次上传都不现实，所以 CI 只编"壳"，资源在本地注入 —— IPA 本质上就是个 zip。

## 一次性配置（约 10 分钟）

1. **建仓库**：GitHub 上新建一个空仓库（private 也可以）。
2. **推这个目录**（`ios-port/` 就是仓库根目录）：

   ```powershell
   cd ios-port
   git init
   git add .
   git commit -m "iOS port"
   git branch -M main
   git remote add origin https://github.com/<你的账号>/<仓库名>.git
   git push -u origin main
   ```

3. **等 CI**：仓库页面 → Actions → `build-ipa`。第一次会自动跑（推 `main` 触发），
   约 5～8 分钟；跑完在 Artifacts 里下载 `Kitanohokano-unsigned-ipa`。

   如果失败，下载 `build-log` 那个 artifact（或点开日志），把里面对应的报错发我，我改。

4. **装 Sideloadly**（Windows）：<https://sideloadly.io/>，同时装 iTunes（或 Apple Devices），
   它需要里面的驱动跟手机通信。

## 每次要装到手机时（约 10 分钟）

```powershell
# 0) 拿到 CI 产物（装了 gh 的话一条命令搞定，也可以去仓库 Actions 页面点下载）
gh run download -R FanCX520/jibeidebian-android -n Kitanohokano-unsigned-ipa -D downloads

# 1) 注入游戏资源（约 30 秒，产出 866 MB）
python tools\inject_assets_into_ipa.py downloads\Kitanohokano-unsigned.ipa

# 产出 dist\Kitanohokano-2.5-ios.ipa
```

2. 打开 Sideloadly：iPhone 用数据线连电脑 → 把 `dist\Kitanohokano-2.5-ios.ipa` 拖进去 →
   填你的 Apple ID → Start。
3. 手机上：设置 → 通用 → VPN与设备管理 → 信任你的开发者证书。
4. 打开游戏。

**免费 Apple ID 的限制**：签名 7 天过期，过期后打不开，重新用 Sideloadly 装一次即可
（存档不会丢，在 App 的沙盒里，重装覆盖安装会保留）。想一年一签就上 99 美元/年的开发者账号。

## 和安卓版的实现差异

| | 安卓 | iOS |
|---|---|---|
| 加载方式 | APK 内资产 + 本地 HTTP 服务（`127.0.0.1:18787`） | app 包内文件 + 本地 HTTP 服务（`127.0.0.1:18788`，`Network.framework`） |
| 存档桥 | `addJavascriptInterface`，同步调用 | 启动时把已有存档注入成 JS 变量 `__iosSaves`（同步读），写入走异步消息 |
| 音频解锁 | 关闭（WebView 允许自动播放） | **保留**（WKWebView 首次点击前不出声，靠引擎自己的解锁逻辑） |
| 退出 | `finish()` 结束 Activity | iOS 不允许自杀，弹提示让用户上滑关闭 |
| 横屏 | `sensorLandscape` | Info.plist 只留两个横向方向 |

游戏本体（`www/`）两边完全一样，连 `android-port.js` 都是同一份——它只是检测
`window.appJsInterface` 是否存在，iOS 侧由原生注入同名对象。

### 为什么 iOS 也不能用 `file://`

第一版用的是 `loadFileURL` + 两个私有偏好键（`allowFileAccessFromFileURLs` /
`allowUniversalAccessFromFileURLs`，Cordova 多年用的那套）。在 iOS 27 上**启动即闪退**：

```
-[NSObject(NSKeyValueCoding) setValue:forKey:]
GameViewController.setupWebView()
→ SIGABRT
```

iOS 27 已经把这两个开关从 WKPreferences 移除，KVC 设值直接抛 `NSUnknownKeyException`。
就算不崩，`file://` 页面也无法 XHR 自己的剧本文件。所以改成和安卓一致的本机 HTTP 服务：
既能正常 XHR，`<video>` 也有真正的 Range 拖动。

## 已知风险（没在真机上验证过）

- **`file://` 加载依赖两个私有偏好键**（`allowFileAccessFromFileURLs` / `allowUniversalAccessFromFileURLs`，
  Cordova 多年用的同一套）。上架审核会被拒，但侧载无所谓。如果未来某个 iOS 版本把它关了，
  表现是黑屏/白屏，需要改用 `WKURLSchemeHandler` 或本地 HTTP 服务——启动看门狗会在 30 秒后
  弹一个提示，不会让你对着黑屏猜。
- **Swift 代码没在真机/Xcode 上编译过**（这台机器是 Windows）。CI 第一次跑就是为了暴露这类问题，
  日志贴给我即可。
- 870 MB 的包，Sideloadly 签名和传输会花几分钟，属正常。
