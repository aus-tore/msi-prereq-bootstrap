# 项目前置清单

构建器只接受规范化 JSON。项目原始说明可保存在项目自己的文档中，但进入构建前必须转换成根目录 `prerequisites.json`。

## 目录
- 最小结构
- 产品与项目产物
- 前置项
- 检测类型
- 包管理器
- co-dl 回退

## 最小结构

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
      "id": "powershell",
      "version": "7.4.6",
      "required": true,
      "requireAdmin": true,
      "detect": {
        "type": "command",
        "command": "pwsh",
        "arguments": ["-NoLogo", "-NoProfile", "-Command", "$PSVersionTable.PSVersion.ToString()"],
        "successRegex": "^7\\.4\\.6"
      },
      "packageManager": {
        "type": "winget",
        "id": "Microsoft.PowerShell",
        "version": "7.4.6",
        "scope": "machine"
      },
      "fallback": {
        "kind": "github",
        "officialPage": "https://github.com/PowerShell/PowerShell/releases/tag/v7.4.6",
        "repo": "PowerShell/PowerShell",
        "tag": "v7.4.6",
        "contains": "win-",
        "installer": "msi",
        "silentArgs": "",
        "signer": "Microsoft Corporation",
        "requireAdmin": true
      }
    }
  ]
}
```

该示例展示字段，不是可复用的固定依赖推荐。实际使用时必须以项目声明、目标版本和官方当前资产为准。

## 产品与项目产物

- `product.id`：小写 kebab-case，用于输出文件和状态目录。
- `product.version`：必须为 `Major.Minor.Patch`，并满足 Windows Installer 各段范围。
- `product.upgradeCode`：项目固定 GUID。首次创建时生成一次并保留，不能每次构建更换。
- `product.perMachine`：默认 `false`。机器范围的外层 MSI 会请求提升；运行期机器级前置仍单独按声明请求 UAC。
- `payload.kind`：`msi` 或 `exe`。只接收现有发布产物，不负责从源码生成它。
- `payload.path`：相对项目目录或使用明确绝对路径。
- `payload.silentArgs`：EXE 必填且必须来自厂商文档；MSI 可填经过确认的公共属性，不猜 `INSTALLDIR` 等属性。
- 构建器计算产物大小及 SHA-256，协调器执行前重新校验。

## 前置项

每项必须具备：
- `id`：稳定的小写 kebab-case。
- `version`：项目明确要求的版本或范围；进入包管理器和回退源前必须解析成确切版本。
- `required`：默认 `true`。可选项失败会告警，必需项失败阻止项目产物安装。
- `detect`：安装前后使用同一检测，退出码为 0 但检测仍失败不算完成。
- `packageManager`、`fallback`：至少一个；两者同时存在时严格先包管理器后 co-dl。

不要声明 `latest` 作为冻结版本。若项目写明范围或 LTS 通道，先查询官方可用版本，再在 `packageManager.version` 和回退 tag/URL 中固定允许范围内的确切稳定版本。

## 检测类型

### command

```json
{
  "type": "command",
  "command": "python",
  "arguments": ["--version"],
  "exitCodes": [0],
  "successRegex": "Python 3\\.12\\."
}
```

命令默认 15 秒超时。`exitCodes` 默认 `[0]`，正则同时检查 stdout 和 stderr。安装后会刷新机器与用户 PATH 再检测。

### registry

```json
{
  "type": "registry",
  "path": "HKLM:\\SOFTWARE\\Vendor\\Product",
  "name": "Version",
  "valueRegex": "^1\\.2\\."
}
```

`name` 可省略，此时只检查键存在。路径仅允许 `HKLM:\` 或 `HKCU:\` 开头。

### file

```json
{
  "type": "file",
  "path": "%LOCALAPPDATA%\\Programs\\Vendor\\app.exe",
  "versionRegex": "^1\\.2\\."
}
```

`versionRegex` 可省略；存在时检查文件 `ProductVersion`。

## 包管理器

支持 `winget` 和已安装的 `choco`：
- `id` 和确切的 `version` 必填。
- `scope` 可为 `user` 或 `machine`；机器范围自动需要管理员。
- 不为了使用 choco 而执行远程安装脚本。choco 不存在时直接进入回退。
- 包管理器成功后仍须通过 `detect`。

## co-dl 回退

公共字段：
- `officialPage`：官方发布或下载页，失败时返回给用户。
- `installer`：`msi` 或 `exe`。
- `silentArgs`：EXE 自动安装必填，MSI 可附加已确认属性。
- `manualOnly`：为 `true` 时 co-dl 只下载，校验后交还路径，不执行。
- `requireAdmin`：该回退安装器需要提升时设为 `true`。

### direct

用于官网确切直链：

```json
{
  "kind": "direct",
  "officialPage": "https://www.python.org/downloads/release/python-3128/",
  "officialHosts": ["python.org", "www.python.org"],
  "installer": "exe",
  "silentArgs": "/quiet InstallAllUsers=0 PrependPath=1",
  "assets": {
    "x64": {
      "url": "https://www.python.org/ftp/python/3.12.8/python-3.12.8-amd64.exe",
      "fileName": "python-3.12.8-amd64.exe",
      "signer": "Python Software Foundation"
    }
  }
}
```

自动执行前必须核实官方 SHA-256 或预期签名者；两者都不可用时改为 `manualOnly`。`officialHosts` 只允许官方注册域名，不包含加速镜像。每个资产支持 `url`、`fileName`、`size`、`sha256`、`signer`。

### github

用于官方 GitHub Releases：
- `repo`：官方组织或作者的 `owner/repository`。
- `tag`：确切发布 tag。
- `contains`：可选的文件名过滤词。
- `hashes`：按 `x64`、`arm64`、`x86` 对应的官方 SHA-256；可省略某架构，但所选资产仍需哈希或签名者。
- `signer`：预期 Authenticode 主题中的稳定文本，例如公司全名。仅填公司名但签名无效仍拒绝执行。

由 `resolve.py` 按当前系统筛选资产并生成官方源及镜像列表。x64 可在没有原生资产时使用 x86；ARM64 依次回退 x64、x86；x86 只接受 x86。自动执行必须至少通过一种强验证，声明两者时两者都必须通过。
