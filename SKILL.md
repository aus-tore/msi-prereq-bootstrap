---
name: msi-prereq-bootstrap
description: 为已有项目发布包生成 MSI 前置依赖安装引导，按 Windows 架构和声明版本自动检测、选择并顺序补齐依赖，命令行失败后接入 co-dl 官方源加速下载。用于 MSI 安装器、前置依赖引导、环境自动补齐。不用于单纯下载、源码编译或破解付费软件。
---

# MSI Prereq Bootstrap

从项目的明确前置声明和现有发布产物生成 MSI。不要在 MSI 事务内嵌套安装其他 MSI；由模板在主事务结束后启动协调器。

## 输入与输出

必需输入：
- 项目目录。
- 已存在的 `.msi` 或 `.exe` 发布产物。只有源码时先让用户完成项目构建，不替用户发明构建流程。
- 项目文档或配置中明确写出的前置、允许版本和检测方式。

可选输入：安装范围、官方包管理器 ID、官方回退资产、安装目录属性和厂商公开的静默参数。

输出：
- 项目专属 `.msi`。
- `prerequisites.plan.json`、`build-report.json`、WiX 日志和 MSI SHA-256。
- 未解决项及其人工处理入口。不把构建成功等同于目标机前置已安装成功。

## 工作流

1. **读取并限定范围**
   - 只在 Windows 构建主机上生成和验证 MSI；非 Windows 对话可整理清单，但必须说明需要 Windows 构建主机，不声称已产出可验证安装包。
   - 找出现有发布产物和前置声明。只采用明确声明，不从源码导入语句猜测系统前置。
   - 前置缺失、版本含糊、产物不存在或静默参数未知时，先询问用户。
   - 技能、浏览器扩展、付费或破解资源不进入自动安装链；按各自官方方式转人工。

2. **规范化清单**
   - 读取 [manifest.md](references/manifest.md)，在项目根目录创建或更新 `prerequisites.json`。
   - 将版本范围解析为一个允许范围内的确切稳定版本，同时固定包管理器版本和 GitHub tag 或直接 URL。
   - 核实官方域名、官方仓库、当前架构资产、厂商静默参数及检测命令。没有可靠检测方法时停止自动安装设计。
   - 自动执行的回退包必须具有官方 SHA-256、预期签名者之一或两者；否则设 `manualOnly=true`。

3. **先生成计划**
   - 运行：
     ```powershell
     powershell -NoProfile -ExecutionPolicy Bypass -File "<skill_dir>\scripts\New-MsiBootstrap.ps1" -ProjectDir "<project>" -PlanOnly
     ```
   - 检查 `selectionPreview`，确保 x86 不会选到 x64 或 ARM64，ARM64 仅在无原生包时回退到兼容资产。
   - 有未解决项则回到第 1 步；无歧义时继续构建，不为默认值反复打断用户。

4. **构建 MSI**
   - 移除 `-PlanOnly` 后重跑同一命令。需要验证其他架构计划时添加 `-Architecture x64`、`arm64` 或 `x86`。
   - 构建器使用 Windows PowerShell；没有 WiX 时获取并校验官方便携 WiX 3.14.1，没有预装 co-dl 时获取固定提交和哈希的模块。两者均不全局安装。
   - 不在构建阶段执行下载的 co-dl 脚本、生成的 MSI 或项目安装包。

5. **校验与交付**
   - 确认 MSI、计划、报告均存在且报告为 `built`，核对 MSI 哈希和 WiX 日志。
   - 按 [runtime.md](references/runtime.md) 对测试包执行协调器 `-WhatIf`；只有用户明确要求真实安装测试时才运行 MSI。
   - 报告静态核对、实际构建和真实安装测试各自结果，不相互冒充。
   - 将 MSI 哈希和“主 MSI 完成后由协调器继续安装”的行为一并告知用户。

## 运行规则

- 生成的引导先跳过已满足项，优先包管理器；失败后由协调器读取 [runtime.md](references/runtime.md) 对应的固定流程调用随包 co-dl。
- co-dl 只下载。下载完成后重新核对大小、SHA-256 和签名，再由协调器独立执行 `msiexec` 或厂商 EXE 参数。
- 不使用第三方下载站，不使用 `--insecure`，不自动运行插件或 skill 内脚本，不猜 EXE 静默参数。
- 当前用户方案优先；仅对声明 `requireAdmin` 或机器范围的步骤请求 UAC。用户取消权限请求时转人工。
- 失败保留日志、断点和状态。`3010` 停止并请求重启，其他安装错误先看日志；不盲目重复安装。
- 默认不卸载共享前置，也不承诺跨安装器事务回滚。

## 回归

修改本 Skill 后逐项执行 [evaluations.md](references/evaluations.md)。实际运行每个修改过的 PowerShell 脚本，并区分模拟、构建和真实安装结果。
