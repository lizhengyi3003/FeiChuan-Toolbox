# 工程目录与维护规则

项目采用按职责分层、层内按功能组织的结构。三个产品程序集保持既有身份；功能检查与隔离测试工程放在 `tests`。本次调整保留现有协议、数据格式、服务名、应用标识和配置模板资源名。

```text
TunHotspot/
├─ TunHotspot.slnx                 # Visual Studio 解决方案，分开 src / tests / 文档
├─ Directory.Build.props          # 产品版本、目标框架、编译约定
├─ Directory.Packages.props       # NuGet 依赖版本的唯一入口
├─ NuGet.Config                   # 默认还原使用公共 NuGet 源
├─ build.ps1                      # 普通构建 / 自包含发布
├─ test.ps1                       # 工程引用检查 + 现有功能检查
├─ verify.ps1                     # 锁定还原、全解决方案构建与检查
├─ .build/                        # 集中的本机编译缓存，Git 忽略
├─ src/
│  ├─ TunHotspot.Core/
│  │  ├─ Contracts/               # 序列化约定、版本与有限 IPC
│  │  ├─ Startup/
│  │  │  ├─ Models/               # 扫描、条目与监测数据模型
│  │  │  ├─ Scanning/Providers/   # 登录、服务、任务、WMI 等读取实现
│  │  │  ├─ Analysis/             # 分类、来源、筛选与分析结果模型
│  │  │  ├─ Monitoring/           # 持续观察与注册表订阅
│  │  │  └─ Control/              # 单项控制请求、备份模型及控制策略
│  │  ├─ Storage/                 # SQLite、事务恢复、快照历史与数据路径
│  │  ├─ Settings/                # 独立偏好与本应用登录启动
│  │  ├─ Diagnostics/             # 统一诊断
│  │  ├─ Installation/            # 更新锁与本软件退出事件
│  │  ├─ Security/                # 进程身份、私有文件与原子写入
│  │  ├─ Hotspot/                 # 工作进程、状态、稳定观察与重连策略
│  │  ├─ Networking/              # 受限网络诊断及修复
│  │  └─ Configuration/Kumiryo/   # 模板、预检、事务、客户端与重开
│  │     └─ Resources/            # 筛选后的可分发配置模板
│  ├─ TunHotspot.Engine/
│  │  ├─ Program.cs              # 命令模式分派
│  │  ├─ Installation/            # 组件版本安装、受控目录与日志权限
│  │  ├─ Monitoring/              # 机器采集服务
│  │  ├─ StartupControl/          # 有限管理员操作
│  │  ├─ Auditing/                # 双轮只读复核
│  │  ├─ Mcp/                     # 队列、证据和建议接口
│  │  └─ Testing/                 # 仅受控沙盒条件下使用的测试服务入口
│  └─ TunHotspot.WinUI/
│     ├─ App.xaml(.cs)            # 生命周期、单实例与故障入口
│     ├─ Shell/                   # 主窗口、导航和生命周期
│     ├─ Features/                # Startup / Hotspot / Configuration / Settings
│     ├─ Controls/                # 共享布局、卡片、列表和按钮辅助
│     ├─ Infrastructure/          # Elevation / Notifications / Tray / Diagnostics
│     ├─ Testing/                 # 隔离 QA 路由与实际 XAML 截图入口
│     ├─ Assets/                  # 产品图片和图标
│     └─ Notices/                 # 随运行目录分发的许可
├─ tests/
│  ├─ TunHotspot.Tests/           # 控制台功能检查，Cases 保存独立专题检查
│  └─ Fixtures/                   # Kumiryo.Client / Kumiryo.Integration 隔离测试工程
├─ tools/
│  ├─ common/                    # 临时 SDK 环境及产物目录规则
│  ├─ build/                     # 正式发布、安装器和分发准备
│  ├─ install/                   # 使用独立临时目录启动本地安装包
│  ├─ assets/                    # 图标生成工具
│  ├─ maintenance/               # 有清单与校验的旧产物迁移
│  └─ test/
│     ├─ Test-Repository.ps1      # 引用、中央依赖、脚本语法与文档链接检查
│     ├─ ui/                     # 本机隔离 QA 实例与 UI Automation
│     ├─ sandbox/                # Sandbox 启动器和仅来宾可运行的脚本
│     └─ local/                  # 带正式安装保护的宿主安装测试
├─ installer/
│  ├─ TunHotspot.iss              # Inno 向导、安装选项与卸载入口
│  ├─ inno/InstallMode.iss       # Inno 安装范围与权限声明
│  └─ scripts/                   # 内嵌 PowerShell 安装事务
├─ docs/                         # 当前架构/开发/验收索引
│  ├─ guides/                    # 使用手册与功能范围
│  ├─ reports/                   # 有日期的修复和工程报告
│  └─ images/                    # 文档图片
├─ .build/                        # Git 忽略：所有工程的集中编译输出
├─ artifacts/                    # Git 忽略：current / archive / reports / backups / temp
└─ .tools/                       # Git 忽略：本机 SDK/编译器/依赖缓存
```

## 依赖与拆分约定

- UI、Engine 和测试依赖 Core；Core 不反向引用这些项目。WinUI 控件、窗口和通知留在 UI 层；SCM 安装和管理员执行留在 Engine。
- `ToolboxWindow` 的导航、生命周期、启动页面、控制、分析、设置和托盘分别使用 partial 文件。公共状态仍由同一窗口拥有，未引入第二套窗口状态。新增独立页面优先放到相应 `Features`，不要继续堆进主窗口构造函数。
- `WindowsScanner` 保留统一覆盖记录、取消与阶段编排；各采集来源放到 `Scanning/Providers` 的 partial 文件。下一次增加来源时同时维护阶段列表及覆盖说明。
- 保留 `TunHotspot.Core`、`TunHotspot` 等既有命名空间及 XAML `x:Class`。目录表示职责，partial 声明必须与原类型一致，避免为改目录而改变 IPC 或资源身份。
- XAML 图片使用 `ms-appx:///Assets/...`，不依赖页面所在目录。内置 Kumiryo 模板物理路径已调整，嵌入资源逻辑名继续使用 `TunHotspot.Core.KumiryoTemplate.json`。
- `KumiryoPrivateFiles` 保持类名兼容，实际供配置、偏好及存储共同使用，因此归属 `Security`。

## 产物和本机数据

本机交付入口是 `artifacts/current`。其中 `app`、`packages` 和 `release.json` 属于同一轮构建，包版本与来源以 `release.json` 为准。`sourceDirty=true` 表示从有未提交修改的工作区构建。开发预览和打包中间文件放在 `artifacts/temp`。

源码目录只保留项目文件、源码和手工维护资源。MSBuild 与 NuGet 中间文件统一进入 `.build/bin`、`.build/obj`，清理这些缓存不会影响已提交的 `packages.lock.json`。

`archive/releases/<版本>` 按版本保留历史包、下载的正式发布副本及原校验。`archive/builds` 保存历史开发构建。`reports` 保存测试、诊断及整理记录，`backups` 保存数据库、设置和源码原件。清理前按目录确认产物是否可重建，并检查正在运行的程序、重解析点及已归档的测试证据。

产品版本以 `Directory.Build.props` 为准。历史报告和归档保留当时版本，Kumiryo、依赖、协议和数据库维护各自版本。

安装时选定的用户数据目录 和受控 `%ProgramData%/TunHotspot` 不属于仓库整理范围。不能为了清理项目目录而删除用户库、原始备份、系统服务或安装版文件。

## 入口

```powershell
.\build.ps1 -Offline
.\test.ps1 -Offline
.\build.ps1 -Publish -Offline -OutputDirectory artifacts\temp\my-review
.\tools\build\Build-Installer.ps1 -PublishDirectory artifacts\temp\my-review
# 正式发布要求源码已提交，并使用新的空目录
.\tools\build\Build-Release.ps1 -Offline
```

完整流程与安全条件见 [开发说明](DEVELOPMENT.md)。
