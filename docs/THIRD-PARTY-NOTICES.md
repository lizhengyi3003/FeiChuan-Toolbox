# 第三方组件与工具

| 组件 | 版本依据 | 来源与说明 |
| --- | --- | --- |
| .NET SDK | `global.json` | 本地构建与 CI 使用仓库选择的稳定 SDK |
| .NET runtime | 包内 runtimeconfig 与依赖锁文件 | Microsoft NuGet；运行时随应用自包含发布 |
| Microsoft.WindowsAppSDK.WinUI | 2.7.0，维护于 `Directory.Packages.props` 并锁定于 `packages.lock.json` | Microsoft NuGet；WinUI、Foundation、Base、InteractiveExperiences 使用同一已解析依赖图 |
| Microsoft.Web.WebView2 | `packages.lock.json` | WinUI 的传递依赖，本应用界面使用原生控件 |
| Windows SDK | 目标框架版本与 `packages.lock.json` | Microsoft 构建工具及 Windows API 引用 |
| Inno Setup | `tools/build/Initialize-InstallerTools.ps1` 中的校验值 | jrsoftware 官方签名发布；仅作为本地安装编译器 |

NuGet 包版本由 `Directory.Packages.props` 和各工程 `packages.lock.json` 维护。发布流程根据实际还原的 `project.assets.json` 生成 `Notices` 和 `dependencies.json`，不会从旧版源码副本拷贝许可证。发布校验会核对该依赖清单与构建输入。应用运行依赖的原始许可和声明随安装包分发。本地 NuGet 原包保留在 `.tools/winui-build-tools/feed`；Inno 工具包保留自己的 license.txt。不要将开发缓存误打包为应用程序文件。

应用图标由本项目绘制，SVG 和生成脚本随源码提供；没有引入第三方图标素材。项目自有源码采用 [GPL-3.0-only](../LICENSE)。第三方依赖、微软系统组件及可再分发运行时仍按各自原许可分发，不因项目许可证而重新授权。正式包包含项目 LICENSE.txt 与第三方 Notices；对应源码可从同版本 Git 标签获取。
