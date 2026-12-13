# msi-prereq-bootstrap

为已有 Windows 项目发布包生成带前置依赖引导的 MSI。最终用户启动生成的 MSI 后，外层安装器先部署协调器、项目发布包、冻结的依赖计划和 co-dl 模块；主 MSI 事务结束后，协调器再检测并补齐前置，最后安装项目本身。

这是一个面向 Trae 的全局 Skill，也是一个可审查的 PowerShell + WiX 工具链。它不负责从源码编译项目，也不会从导入语句猜测系统依赖。

## 核心能力

- 读取项目明确声明的前置、版本范围、检测方式和现有 `.msi` / `.exe` 发布包。
- 按 Windows x64、ARM64 或 x86 选择兼容资产，并固定实际构建使用的版本与下载来源。
- 已满足的前置直接跳过；优先使用 `winget` 或已安装的 `choco`。
- 命令行不可用、安装失败或安装后检测失败时，按固定流程接入 [aus-tore/co-dl](https://github.com/aus-tore/co-dl)。
- 下载后核对大小、SHA-256 和 Authenticode 签名，再由协调器独立启动前置安装器。
- 输出 MSI、冻结计划、构建报告、日志和 SHA-256，记录成功、取消、重启或人工处理状态。

## 工作原理

```text
项目发布包 + prerequisites.json
                |
                v
     New-MsiBootstrap.ps1
       |             |
       |             +-- PlanOnly：只校验并生成计划
       |
       +-- 获取并校验便携 WiX 3.14.1
       +-- 固定并校验 co-dl 源文件
       +-- 编译项目专属 MSI
                        |
                        v
              用户启动生成的 MSI
                        |
                        v
        外层 MSI 安装协调器、计划和项目负载
                        |
              InstallFinalize 后启动
                        |
                        v
          Start-PrereqBootstrap.ps1
             等待 _MSIExecute 释放
                        |
          +-------------+-------------+
          |                           |
      检测已满足项               尝试 winget / choco
          |                           |
          |                     失败且声明了回退
          |                           |
          |                           v
          |                 co-dl 解析并下载官方资产
          |                    官方源优先、源不可达才换镜像
          |                           |
          |                           v
          |                 大小 / 哈希 / 签名校验
          |                           |
          +-------------+-------------+
                        |
                        v
               再次检测所有必需前置
                        |
                        v
                  安装项目负载
                        |
                        v
             status.json + 日志 + 退出码
```

### 为什么不在 MSI 内直接嵌套安装

Windows Installer 不适合在一个 MSI 事务中并发执行其他 MSI。这里采用“中性 x86 MSI 外壳 + 事务结束后的异步协调器”，避免嵌套安装。外层 MSI 返回成功，只代表引导文件已经部署，**不代表后置前置和项目负载均已安装成功**。

最终结果以以下文件为准：

```text
%LOCALAPPDATA%\msi-prereq-bootstrap\<product-id>\status.json
```

后置步骤不是外层 MSI 的可回滚事务。卸载引导不会默认删除共享前置，也不会代替项目自己的卸载程序。

## 环境与输入

### 构建主机

- Windows。
- Windows PowerShell 5.x。
- 可运行便携 WiX 的环境。
- 首次构建且本地没有缓存时，需要联网获取并校验 WiX 和固定提交的 co-dl 文件。

不要求全局安装 WiX、co-dl 或 .NET SDK。`PlanOnly` 不联网、不安装，也不编译 MSI。

### 项目必须提供

1. 已存在的 `.msi` 或 `.exe` 项目发布包。
2. 项目明确声明的前置与允许版本。
3. 可靠的安装前后检测方式。
4. 厂商公开的 EXE 静默参数，或经过确认的 MSI 公共属性。
5. 包管理器 ID，或官方 GitHub Release / 官方直链回退资产。

只有源码、依赖声明含糊或静默参数未知时，Skill 会先询问或停止，不会自行发明安装方式。

## 安装 Skill

将本仓库完整复制到 Trae CN 的用户级 Skill 目录：

```text
~/.trae-cn/skills/msi-prereq-bootstrap/
```

重载 Trae 窗口或开启新会话后，可直接在对话框中提出需求，例如：

> 根据这个项目的 prerequisites.json 和现有发布包生成 MSI 前置安装引导，先运行 PlanOnly。

## 快速开始

### 1. 准备清单

在项目根目录创建 `prerequisites.json`。最小结构如下；字段、检测方式和回退规则的完整说明见 [references/manifest.md](references/manifest.md)。

```json
{
  "schemaVersion": 1,
  "product": {
    "id": "contoso-app",
    "name": "Contoso App",
    "manufacturer": "Contoso",
    "version": "1.0.0",
    "upgradeCode": "8B9C27C4-63E0-4E55-9E2F-70A31F246D35",
    "perMachine": false
  },
  "payload": {
    "kind": "exe",
    "path": "artifacts/ContosoSetup.exe",
    "silentArgs": "/VERYSILENT /NORESTART",
    "requireAdmin": false
  },
  "prerequisites": [
    {
      "id": "example-runtime",
      "version": "1.2.3",
      "required": true,
      "detect": {
        "type": "file",
        "path": "%LOCALAPPDATA%\\Programs\\Example\\runtime.exe",
        "versionRegex": "^1\\.2\\.3"
      },
      "packageManager": {
        "type": "winget",
        "id": "Example.Runtime",
        "version": "1.2.3",
        "scope": "user"
      }
    }
  ]
}
```

以上仅演示结构，不是可直接用于真实项目的依赖推荐。实际 ID、版本、检测方式和参数必须来自项目及厂商文档。

### 2. 只生成计划

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File "<skill_dir>\scripts\New-MsiBootstrap.ps1" `
  -ProjectDir "<project_dir>" `
  -ManifestPath "<project_dir>\prerequisites.json" `
  -OutputDir "<output_dir>" `
  -PlanOnly
```

检查 `prerequisites.plan.json` 中的 `selectionPreview`、版本、架构和来源。存在歧义时先修正清单。

也可通过 `-Architecture x64`、`arm64` 或 `x86` 验证目标架构计划。选择顺序为：

- x64：x64，必要时回退 x86。
- ARM64：ARM64，依次回退 x64、x86。
- x86：只接受 x86。

### 3. 构建 MSI

确认计划后，对同一清单移除 `-PlanOnly` 再运行：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File "<skill_dir>\scripts\New-MsiBootstrap.ps1" `
  -ProjectDir "<project_dir>" `
  -ManifestPath "<project_dir>\prerequisites.json" `
  -OutputDir "<output_dir>"
```

典型输出：

```text
<product-id>-<version>-prereq.msi
prerequisites.plan.json
build-report.json
candle.log
light.log
```

真实安装测试需要单独明确授权。可以先对测试 MSI 做管理提取，再运行包内协调器的 `-WhatIf`，具体命令见 [references/runtime.md](references/runtime.md)。

## co-dl 回退与加速

本 Skill 已将 [co-dl](https://github.com/aus-tore/co-dl) 的加速原理与调用流程固化为运行契约，而不是要求最终用户另读一份本机文档。

进入回退的顺序是：

1. 包管理器不可用、失败或安装后检测失败。
2. 读取 `%LOCALAPPDATA%\co-dl\env.json`；环境无效时从随包模块检测并尝试补齐。
3. GitHub 资产通过 `resolve.py` 按版本和架构解析，生成官方源及候选镜像。
4. 调用 `co_dl.py --json`，使用 Range 探测、动态分片、多线程和断点续传。
5. 官方源不可达时才切换候选源；可达源下载失败时保留断点，不盲目换源。
6. 解析 `done.path`，重新校验文件，再由协调器而不是 co-dl 执行安装。

如果 co-dl 自身的 Python 等基础环境无法安全就绪，流程会转为人工处理，不承诺在任意全新机器上无条件全自动。

## 安全边界

- 只从官方发布渠道确定资产，镜像仅作为同一官方资产的传输候选，不使用第三方下载站。
- 不启用 `--insecure`。
- 不自动安装插件、Skill、浏览器扩展、付费或破解资源。
- 自动执行下载包前，至少需要官方 SHA-256 或预期有效签名者；两者都不可用时必须 `manualOnly=true`。
- 同时声明哈希和签名者时，两项都必须通过。
- 已有同名文件被 co-dl 跳过时，只有冻结了官方 SHA-256 且校验通过才允许复用。
- 不猜测 EXE 静默参数，不把源码压缩包当作安装包。
- 用户取消 UAC 时以 `cancelled` 结束，不绕过权限。
- 生成的外层 MSI 默认未做项目方代码签名，发布前应由项目方按自身发布流程签名。

## 状态与故障处理

协调器状态包括：

| 状态 | 含义 |
| --- | --- |
| `running` | 本次协调已开始，并覆写旧状态 |
| `succeeded` | 必需前置和项目负载均完成 |
| `completed_with_warnings` | 可选前置失败，但必需步骤完成 |
| `needs_manual` | 存在无法安全自动处理的必需项 |
| `reboot_required` | 收到 3010，需重启后重跑 |
| `cancelled` | 用户取消权限或交互确认 |
| `failed` | 未处理异常、负载缺失或校验失败 |

安装错误应结合退出码和对应日志处理，不能用文件是否存在轮询冒充安装结果，也不能对所有错误盲目重试。

## 验证情况与已知缺口

已实际完成：

- PowerShell 语法检查和 Skill frontmatter 校验。
- x64、ARM64、x86 计划选择及不兼容资产失败用例。
- per-user 与 per-machine MSI 的 WiX 构建。
- 真实 per-user 测试 MSI 安装、后置协调器、无害负载安装和卸载清理。
- co-dl 官方安装包真实下载、带正确 SHA-256 的同名文件复用。
- UAC 取消、包管理器取消和负载启动异常的受控故障注入。

尚未实际验证：

- 真实第三方前置的下载后自动安装。
- 真实管理员 per-machine 安装。
- co-dl 基础环境不就绪时的完整补齐分支。
- 模型自然语言路由实测。

因此，“构建成功”“WhatIf 成功”和“真实目标机安装成功”必须分别报告。当前也没有独立许可证和正式发布流程；若希望允许他人复制、修改或再分发，请另行添加明确许可证。项目方仍需自行完成发布签名与实际目标机验收。

## 仓库结构

```text
msi-prereq-bootstrap/
├── SKILL.md
├── README.md
├── assets/
│   ├── Product.wxs
│   └── Start-PrereqBootstrap.ps1
├── scripts/
│   └── New-MsiBootstrap.ps1
└── references/
    ├── manifest.md
    ├── runtime.md
    └── evaluations.md
```

## 相关资源

- [co-dl](https://github.com/aus-tore/co-dl)：官方源多线程下载、断点续传与候选源切换。
- [WiX Toolset 3.14](https://github.com/wixtoolset/wix3)：MSI 构建工具。
- [清单规范](references/manifest.md)
- [运行契约](references/runtime.md)
- [回归评测](references/evaluations.md)
