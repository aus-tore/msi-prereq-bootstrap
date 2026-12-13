# MSI 与 co-dl 运行契约

## 安装顺序

1. 外层中性 MSI 安装协调器、冻结计划、项目产物及固定提交的 co-dl 文件。
2. `InstallFinalize` 后以安装用户上下文异步启动协调器。协调器等待 `_MSIExecute` 释放，绝不嵌套 MSI。
3. 协调器按清单顺序检测并跳过已满足项。
4. 包管理器不可用、失败或安装后检测失败时进入 co-dl。
5. 所有必需前置满足后才执行项目产物。
6. 写入状态及日志后结束。重跑时重新检测，co-dl 自身负责下载断点续传。

外层 MSI 的完成不代表后置步骤已经成功，最终状态以协调器 JSON 为准。后置安装不是外层 MSI 的可回滚事务；卸载外层引导也不自动删除共享前置或项目自己的独立卸载项。

## co-dl 固定调用

协调器先读取 `%LOCALAPPDATA%\co-dl\env.json`。缓存必须 `ready=true`、架构一致且 Python、下载器实际存在，否则从随包模块运行 `check_env.ps1 -Force`。

若未就绪，运行随包 `setup.ps1` 后重检。它可尝试 winget 和 pip；无法安全补齐时转人工，不自动运行其下载的 Python 安装包。所有 Python、`skill_dir`、下载目录均取自环境缓存，不写死用户路径。

GitHub 资产：

```powershell
& "<缓存python>" "<缓存skill_dir>\scripts\resolve.py" --repo "<owner/repo>" --arch "<x64|arm64|x86>" --version "<确切tag>"
```

下载：

```powershell
& "<缓存python>" -u "<缓存skill_dir>\scripts\co_dl.py" --url "<官方直链>" --url "<镜像直链>" --out "<缓存download_dir>" --name "<匹配资产文件名>" --threads 8 --json
```

解析 JSON Lines 中的 `done.path`，退出码非 0 或缺少 `done` 均失败。若 co-dl 返回 `skipped=true`，只有清单冻结了官方 SHA-256 时才允许复用同名既有文件，且随后仍必须通过哈希校验；否则移走旧文件后重跑，签名或文件大小不足以授权复用。镜像只在源不可达时由 co-dl 切换；可达源下载失败时保留断点，由用户重跑恢复。不得启用 `--insecure`。

## 校验与安装分离

- 比较声明大小；有 SHA-256 时必须完全一致。
- EXE/MSI 检查 Authenticode。声明 `signer` 时状态必须为 `Valid` 且证书主题匹配。
- 仅声明 SHA-256 时，未签名包可由该官方哈希授权；`HashMismatch`、不受信任或异常签名状态始终阻止自动执行。
- 既没有官方 SHA-256 也没有预期有效签名者时，只能 `manualOnly`。
- 验证通过后才启动独立安装进程。MSI 使用 `/i /qn /norestart /L*v`；EXE 只使用清单中明确的厂商参数。
- 以进程退出码和日志判断，不用文件是否存在轮询代替。成功后再运行 `detect`。

## 状态与故障

状态根目录为 `%LOCALAPPDATA%\msi-prereq-bootstrap\<product-id>`，包含 `status.json` 和 `logs`。启动时立即覆写为 `running`，避免异常中断后沿用上一次成功状态；未处理异常会写成 `failed`。状态包括：
- `satisfied`、`installed`、`what_if`。
- `needs_manual`：必需项未满足，项目产物未运行；读取 `officialPage` 和日志。
- `reboot_required`：收到 3010，先重启再重跑，不继续后续安装。
- `completed_with_warnings`：可选前置失败，但必需项和项目产物成功。
- `failed`、`cancelled`、`succeeded`。

`1603`、`1925` 等错误先读对应安装日志。仅等待外层 MSI 时使用 `_MSIExecute`，不得对所有 1618 无限重试。任一包管理器、回退安装器或项目负载的 UAC 取消都会以 `cancelled` 和退出码 1223 结束本次引导，不继续触发第二次 UAC，也不绕过权限。

## 构建后无修改验证

可对测试 MSI 做管理安装到临时目录，仅提取文件，不执行 `InstallExecuteSequence` 中的协调器：

```powershell
msiexec /a "<测试.msi>" /qn TARGETDIR="<临时提取目录>" /L*v "<管理安装日志>"
powershell -NoProfile -ExecutionPolicy Bypass -File "<临时提取目录>\Start-PrereqBootstrap.ps1" -InstallRoot "<临时提取目录>" -WhatIf
```

`-WhatIf` 只运行检测和展示计划，不下载、不写状态、不安装。它不是实际前置安装或 MSI 事务测试，交付时必须如实区分。
