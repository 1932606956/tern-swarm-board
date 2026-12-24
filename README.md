# tern-swarm-board

面向 `tern acp --typed=agy` 工作流的 **AGY Swarm 只读可视化看板 Tern 原生插件（含可选 AGY Hook 精确绑定）**。

在 Tern 终端中通过 ACP 模式运行 AGY 时，原生 TUI 的 `/swarm board` 视图无法显示。`tern-swarm-board` 直接以只读方式读取本机 AGY Swarm 磁盘状态（`swarm/`、`conversation_summaries.db`、`transcript.jsonl`），在不侵入 AGY 运行时、不占用全局快捷键、不引入常驻守护进程的前提下，在 AGY 窗格右侧自动展开 **58% / 42% 原生看板分屏**，实时呈现成员状态、任务计划线程（Threads）、共享消息板（Board）、Worker 活动抽屉与文件链接预览。

## 核心特性

* **零入侵、零后台守护进程**：纯文件只读方案，不向 AGY 窗格或消息板反向注入命令，规避提示词/命令注入与状态竞争风险。

* **三级窗格绑定与非 AGY 硬排除（开箱可用 + 可选精确锁）**：

  * **首 token 可执行名硬排除**：`window.luau` 与 `swarm_reader.py` 均提取 `program` / `running_line` 首个 token 的可执行文件名（stem），硬排除 `omp`、`claude`、`codex`、`copilot`、`vibe` 以及带 `omp_session_file` 的窗格（避免子串误判或错把其他 Agent 绑定为 AGY Swarm）。

  * **P0 Hook**：用户按需安装可选 `agy-plugin/`（`tern-swarm-board-hook`）后，读取 `bindings.json` 精确锁定 `TERN_PANE -> conversation_id`（内置 `ANTIGRAVITY_ROOT_CONVERSATION_ID` 守卫，防止子 Worker 覆盖 Coordinator 绑定）。

  * **P1 Title + CWD**：未安装 Hook 时，按 `conversation_summaries.db` 顶层会话的规范化 `cwd` 与窗格 `title` 精确匹配。

  * **P2 Active Swarm in CWD（`is_live` 门禁）**：仅匹配同工作目录下未被更高优先级窗格占用、且处于 **`is_live`** 状态（存在 `working`/`waiting_input` 成员或最近 15 分钟内更新）的最新活跃 Swarm；已结束的历史 Swarm 不自动绑定/弹开，但仍保留在顶部切换器中供手动查看或显式 `/swarm board` 打开。

* **实时成员状态与内联活动抽屉**：综合 `members.json` 与只读 `conversation_summaries.db`（`mode=ro`，缺失或加锁自动降级）合成 `working` / `waiting_input` / `waiting` / `killed` 状态；点击 `Activity` 按需从目标成员 `transcript.jsonl` 末尾 48KB 提取最新 8 条工具调用与执行摘要。

* **双视图与低噪信息流**：支持 **Board** 与 **Threads**（基于 `plan.json`）切换、窄右侧分屏**默认开启 `active_only = true`**（隐藏已停成员，按 `a` 可切换全量）、仅讨论（隐藏 `brief`）筛选、消息默认约 280 字符折叠预览（展开渲染 `ui.md` Markdown）、`@mention` 与 `[done]` 高亮、一键复制与自动跟随到底部。

* **克制的触发、热重载与多窗口跨会话安全**：

  * **无全局快捷键**（避免抢占终端热键），仅通过 `/swarm` 自动探测、`/swarm board`、状态栏 chip 或命令面板触发；

  * 普通非 Swarm AGY 对话及已结束的历史 Swarm（`is_live == false`）绝不自动开分屏；

  * 支持手动关闭抑制、切换新 Swarm 原地重定向、手动锁定与“恢复跟随”、切回非 Swarm 对话软提示横幅、配对 AGY 关闭级联关闭，以及 `parked` / `floating` / `zoomed` / 非激活标签页延后打开；

  * **跨会话与热重载保护**：`block.init` 在插件热重载后主动恢复配对（重复块自动排队自关闭）；Host 清理死窗格始终以全局 `tern.pane.list()` 为准而非单窗口 `data.board_panes`；`last_discover_panes` 按 `pane_id` 合并多窗口结果；`find_board_pane_beside` 在目标标签页内扫描任意存活看板，强制保持 **`<= 1` 个看板/标签页** 不变量。

* **可选透明加密预览兼容**：若本机安装了 `esafenet-diff` 插件，点击加密源码文件链接芯片时自动在 `glimpse` 浮层走解密预览；否则直接通过 `cx.docs:open(..., { how = "glimpse", line })` 定位源码行。

## 架构概览

```mermaid
flowchart LR
    subgraph AGY["AGY 本地磁盘与可选 Hook"]
        SW["brain/&lt;id&gt;/.system_generated/swarm/<br/>(swarm.json, members.json, plan.json, board.jsonl)"]
        DB["conversation_summaries.db<br/>(strict mode=ro)"]
        TR["transcript.jsonl<br/>(tail 48KB)"]
        ACP["tern/acp/history<br/>(增量偏移)"]
        HK["可选 agy-plugin<br/>swarm-board-hook.mjs"]
        BD["bindings.json<br/>(原子写 + Worker 守卫)"]
        HK --> BD
    end

    subgraph PY["scripts/swarm_reader.py<br/>(Python 3 stdlib, UTF-8)"]
        RD["discover (--panes-file)<br/>snapshot (--swarm-id / --worker-id)"]
    end

    subgraph TERN["Tern 原生插件"]
        HOST["host.luau<br/>(状态管理 / CLI 桥接 / Board 块渲染)"]
        WIN["window.luau<br/>(无全局热键命令 / 状态栏 Chip / 生命周期 / 路由)"]
        CSS["swarm-board.css<br/>(scroll 容器隔离)"]
        DATA["tern.plugin.data<br/>(discover_panes.json / reader_state.json)"]
        HOST <--> DATA
        WIN <--> HOST
        HOST --- CSS
    end

    SW --> RD
    DB --> RD
    TR --> RD
    ACP --> RD
    BD --> RD
    HOST <--> RD
    WIN -->|"tern-swarm-board:open<br/>E-SafeNet 优先预览"| GL["glimpse 文档预览"]
```

## 目录结构

```text
tern-swarm-board/
├── plugin.toml                     # Tern 插件清单（id = "swarm-board"）
├── host.luau                       # Host 侧 CLI 桥接、轮询与 Board/Threads 块渲染
├── window.luau                     # Window 侧状态栏 chip、生命周期与 tern-swarm-board:* 路由
├── swarm-board.css                 # 窄 42% 分屏滚动隔离与视觉样式
├── locales/
│   ├── zh.toml                     # 简体中文界面文案
│   └── en.toml                     # 英文界面文案
├── scripts/
│   └── swarm_reader.py             # 零依赖 Python 3 标准库只读引擎
├── agy-plugin/                     # 可选：零依赖 Node.js AGY Hook 插件（不自动安装）
│   ├── plugin.json                 # AGY Hook 插件清单
│   ├── hooks.json                  # SessionStart / PreInvocation / PreToolUse(swarm)
│   └── scripts/
│       └── swarm-board-hook.mjs    # 原子写入 bindings.json（含 Worker 防覆盖守卫）
├── tests/
│   ├── test_swarm_reader.py        # 只读引擎单元测试
│   ├── test_agy_hook.mjs           # Hook 协议与守卫单元测试
│   └── basic.txt                   # Tern 插件无头冒烟场景
└── LICENSE                         # MIT 许可证
```

## 环境要求

* **Tern 终端**（支持 Luau 插件 SDK、`tern plugin` CLI 与 `glimpse` 文档预览）
* **Python `>= 3.10`**（仅使用标准库，无需 `pip install`）
* **Node.js `>= 18`**（**可选**，仅在启用 `agy-plugin/` Hook 或运行 `test_agy_hook.mjs` 时需要；无 npm 依赖）

## 安装与接入

### 1. 链接 Tern 插件（必需）

在 PowerShell 或终端中执行：

```powershell
tern plugin link "<path-to-tern-swarm-board>"
tern plugin types "<path-to-tern-swarm-board>"
tern plugin list --json
```

确认输出中 `swarm-board` 的 `"status"` 为 `"ready"` 且 `"problems"` 为 `[]`。

### 2. 安装 AGY Hook 插件（可选，不会自动安装）

> **说明**：`agy-plugin/` 为**完全可选**的增强组件，用于解锁 P0 `TERN_PANE -> conversation_id` 精确绑定。本项目**不会**自动将其安装到 `~/.gemini/config/plugins/`。不安装时，插件仍可通过 P1（`Title + CWD`）与 P2（同目录活跃 Swarm）只读模式正常运行。

如需启用 P0 精确绑定，请先严格校验再手动安装，并确认状态为 `enabled`：

```powershell
agy plugin validate ./agy-plugin --strict --json
agy plugin install "<path-to-tern-swarm-board>\agy-plugin"
agy plugin list
# 或使用 JSON 输出核验 tern-swarm-board-hook 是否为 enabled
agy plugin list --json
```

## 使用方式

本插件**不注册任何全局快捷键**，可通过以下入口打开或管理看板：

* **自动探测打开**：当某个 AGY 窗格的会话出现活跃 Swarm（`/swarm`）时，自动在右侧以 `58% / 42%`、`focus = false` 打开看板分屏。
* **输入 `/swarm board`**：在 `tern acp --typed=agy`（通过 ACP 历史增量检测）或 shell 窗格（通过 `command_started` 检测）触发打开当前关联看板。
* **命令面板**：在 Tern 命令面板搜索 `AGY Swarm Board`（对应命令 `toggle` / `open_beside` / `refresh`）。
* **底部状态栏 Chip**：点击当前聚焦 AGY 窗格对应的 Swarm 状态栏 chip（如 `Swarm 2/4 · #19`）切换看板开关。

## 块内快捷键

仅当光标聚焦在右侧看板块内时生效（无全局热键）：

| 按键 | 功能 |
| --- | --- |
| `j` / `k` 或 `↓` / `↑` | 上下切换选中的消息条目 |
| `Enter` / `Space` | 展开 / 折叠选中消息的完整 Markdown 内容 |
| `1` / `2` | 切换 `Board` / `Threads` 视图 |
| `a` | 切换 `Active only`（仅显示活跃成员） |
| `c` | 切换 `Chat only`（隐藏 `brief` 消息） |
| `d` | 切换选中成员的 `Activity` 实时活动抽屉 |
| `f` | 切换消息流自动跟随到底部 |
| `y` | 复制当前选中消息正文 |
| `r` / `F5` | 立即刷新看板快照 |
| `g` | 聚焦配对的左侧 AGY 窗格 |
| `Esc` | 分层返回：清除成员筛选 / 关闭活动抽屉；否则聚焦左侧 AGY 窗格（不关闭看板） |
| `q` | 关闭当前看板（同一 `swarm_id` 下抑制自动重开） |

## 环境变量覆盖

| 变量名 | 默认值 | 说明 |
| --- | --- | --- |
| `TERN_SWARM_PYTHON` | 依次探测 `%LOCALAPPDATA%\Programs\Python\Python312|311|313\python.exe`、`python` | 指定 `host.luau` 调用 `swarm_reader.py` 的 Python 可执行文件路径 |
| `TERN_SWARM_BOARD_BINDINGS` | Windows：`%LOCALAPPDATA%\tern\plugin-data\swarm-board\bindings.json`；其他：`$XDG_DATA_HOME` 或 `~/.local/share` 下的 `tern/plugin-data/swarm-board/bindings.json` | Hook 与 Python 共用的 P0 窗格绑定文件路径（Python 端同时兼容别名 `TERN_SWARM_BINDINGS_FILE`） |
| `TERN_SWARM_AGY_DIR` | `~/.gemini/antigravity-cli` | 覆盖 AGY 数据根目录（用于测试或自定义配置目录） |
| `TERN_SWARM_ACP_HISTORY` | Windows：`%LOCALAPPDATA%\tern\acp\history`；其他：`~/.local/share/tern/acp/history` | 覆盖 ACP 历史文件路径（用于测试 `/swarm board` 增量触发） |

## 运行测试

```powershell
# Python 只读引擎单元测试
python -B -E -m unittest discover -s tests -p "test_*.py" -v

# 可选 AGY Hook 单元测试
node --test tests/test_agy_hook.mjs

# AGY Hook 插件清单严格校验
agy plugin validate ./agy-plugin --strict --json

# 真实本机 Swarm 只读冒烟
python -X utf8 -B scripts/swarm_reader.py snapshot

# Tern 无头插件测试
tern plugin test .
```

## 故障排查

* **普通 AGY 对话或已结束的历史 Swarm 没有自动打开分屏**：这是预期行为。为避免干扰日常对话与旧会话，自动分屏受 `is_live` 门禁限制（须有 `working`/`waiting_input` 成员或 15 分钟内活跃），非 AGY Agent（`omp`、`claude`、`codex`、`copilot`、`vibe` 或含 `omp_session_file` 的窗格）更会被硬排除。查看已结束的历史 Swarm，请点击状态栏 chip、从命令面板打开，或通过顶部切换器手动选择。
* **默认只看到活跃成员、看不到已结束（killed）成员**：窄 42% 右分屏默认 `active_only = true` 以减少噪音，聚焦看板后按 `a` 或点击顶部切换按钮即可显示全部成员。
* **已手动关闭看板后切回同一 Swarm 未再自动弹出**：关闭操作会记录 `(agy_pane, swarm_id)` 抑制标记。请点击状态栏 chip 或在命令面板执行打开操作；当会话切换至新的 `swarm_id` 时也会恢复自动打开。
* **同目录并发多个 AGY 窗格绑定不准确**：未安装可选 Hook 时仅依赖 P1（`Title + CWD`）与 P2（同目录最新 `is_live` Swarm）。建议手动校验并安装 `agy-plugin/`（并用 `agy plugin list --json` 确认 `tern-swarm-board-hook` 已 `enabled`）以启用精确 P0 绑定；子 Worker 进程因 `ANTIGRAVITY_ROOT_CONVERSATION_ID` 守卫不会覆盖 Coordinator 的绑定记录。
* **切换会话后右侧看板未自动关闭**：当配对 AGY 切回非 Swarm 会话时，看板默认保持打开并在顶部显示软提示横幅（保留查看 / 切换 / 关闭）；只有关闭配对 AGY 窗格本身才会级联关闭看板。
* **可选透明加密预览兼容**：若本机安装了 `esafenet-diff` 插件，点击加密源码文件链接时自动走 `glimpse` 解密预览，避免出现密文乱码。
* **Windows 下无头测试或路径注意事项**：`discover` 通过 `tern.plugin.data/discover_panes.json` 配合 `--panes-file` 传参，不会把原始 JSON 拼接到 Windows 命令行；严禁向 `tern.plugin.dir` 写入运行时状态文件，以免触发 Tern 热重载循环。

## 许可证

本项目采用 [MIT License](LICENSE) 开源。
