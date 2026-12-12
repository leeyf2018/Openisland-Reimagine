# Open Island — Reimagine

基于 [Open Island](https://github.com/Octane0411/open-vibe-island) 的 GPL-3.0 衍生版。左侧四张卡片依次显示 **C**（Codex）、**G**（Grok CLI）、**GB**（Grok Bot）、**M**（Muse），右侧四张显示 Antigravity 的用量与重置倒计时。

| | |
|--|--|
| **本仓库** | https://github.com/leeyf2018/Openisland-Reimagine |
| **上游** | https://github.com/Octane0411/open-vibe-island |
| **许可证** | [GPL-3.0](LICENSE)（与上游相同，再分发须提供源码） |
| **说明** | [NOTICE](NOTICE) · [改动说明](docs/REIMAGINE_CHANGES.md) · [构建](docs/BUILDING.md) |

## 下载

| 你想要什么 | 怎么做 |
|------------|--------|
| **预编译安装包（多数人直接用这个）** | 打开 [**Releases**](https://github.com/leeyf2018/Openisland-Reimagine/releases/latest) → 下载 `Open.Island.zip`（有 DMG 时也可使用）→ 解压 → 把 `Open Island.app` 拖到「应用程序」 |
| **只要源码 ZIP** | 仓库页 **Code → Download ZIP**，或 [main.zip](https://github.com/leeyf2018/Openisland-Reimagine/archive/refs/heads/main.zip)，再按文档自己编译 |

**首次打开预编译包：** 本版适用于 Apple 芯片、macOS 14 及以上，使用 Reimagine 固定自签名，未经 Apple 公证。若系统提示无法打开：

1. 右键 App → **打开** → 确认；或  
2. **系统设置 → 隐私与安全性** → 仍要打开  

只想用、不改代码：下预编译即可。GPL 源码仍完整提供，便于审查与二次开发。

## 从源码构建

```bash
git clone https://github.com/leeyf2018/Openisland-Reimagine.git
cd Openisland-Reimagine
swift build
swift run OpenIslandApp

# 打包
export OPEN_ISLAND_PACKAGE_ROOT="$PWD/output/package"
./scripts/package-app.sh
```

详见 [docs/BUILDING.md](docs/BUILDING.md)。

### GB（Grok Bot）

**GB** 优先读取 Grok Bot 本机缓存中的每周用量，和 **G** 的总额度分开显示。**M** 显示 Muse 的用量，数字前有 `~` 表示上次读数已过期。

### Antigravity 四张卡片

**GF / GW** 分别表示 Gemini 的五小时和每周用量。**CF / CW** 对应 Claude 和 GPT 共用的五小时和每周用量。

后台每小时通过 `~/.local/bin/agy usage --json` 查询一次，需要本机已安装并登录 Antigravity 命令行工具。点任意一张会一起刷新四张。周额度用尽、五小时读数暂时不可用时，该格显示横线，其他有效读数保留。

## 声明

本仓库是 Open Island 的**衍生作品**，不是从零重写的独立产品。欢迎在 GPL-3.0 下使用与改进；若改动适合所有人，也欢迎回馈上游。
