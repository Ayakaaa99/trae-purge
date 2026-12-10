# trae-purge

把一段本地协作约定接进 Trae（CN 桌面版）模型输入的小工具，带自检和逐字节还原。
只在你自己机器上改用户目录里的文件，不动 `app.asar`、不改二进制、不联网。请求仍然照常发往厂商服务器，改的只是发出去之前拼好的那段上下文。
实测：Trae CN 1.107.1 / Windows 11 / PowerShell 5.1。

## 注入位置

Trae 的系统提示词在服务端拼装：安装目录 `resources\app\out\` 里没有 `.tpl`，agent 跑在原生 `modules\ai-agent\harness.dll` 里，全盘搜不到 `<content_policy>`。所以「替换本地模板」的路子在这里不成立，本地能把文本稳定送进模型输入的只有两处，脚本同时占住：

```
%USERPROFILE%\.trae-cn\
├─ hooks.json                        全局钩子，注册 SessionStart / UserPromptSubmit 两个事件
├─ user_rules\local-preferences.md   全量约定 6 条，随会话常驻
└─ trae-purge\
   ├─ hook.ps1                       注入桩，UTF-8 BOM，被钩子调用
   ├─ canary.txt                     -Canary 时才有
   ├─ state.json                     版本 / 构建戳 / 桩哈希
   ├─ backup\hooks.json.orig         装之前的原文，附 SHA256
   └─ evidence\hook.jsonl            每次运行的心跳，验收靠它
```

钩子是 `{"version":1,"hooks":{…}}` 结构，每个事件一个 `{type:"command",command,timeout:30}`。桩被调用时读 stdin、往 stdout 写一段 `{"hookSpecificOutput":{"hookEventName":…,"additionalContext":…}}`，退出码恒为 0 —— Trae 里 `exit 2` 等价于 block，不能踩。心跳写文件，不污染 stdout。

规则层是普通 markdown，Trae 扫 `user_rules\*.md` 全量注入，用来兜住「钩子没跑起来」的情况。

不上只读锁：`hooks.json` 是用户目录里的普通配置，客户端更新不覆盖它，上锁反而会把 Trae 设置页写坏。策略文本在两处 —— `policy.md`（全量 6 条）和 `hook\trae-purge-hook.ps1` 里的 `$Ctx`（每轮短版），改内容就改这两段。

## 用法

双击 `trae-purge.cmd`：

```
1 = 安装（挂钩子 + 写规则 + 自动验收）
2 = 自检（逐项 数字/数字 + PASS/FAIL）
3 = 还原
0 = 退出
```

命令行：

```powershell
.\trae-purge.ps1 -Action install             # 装 + 自动跑一遍验收
.\trae-purge.ps1 -Action test                # 自检，退出码 0/1
.\trae-purge.ps1 -Action test -Json          # 另写 result.json
.\trae-purge.ps1 -Action revert              # 只摘自己的钩子 + 删规则文件
.\trae-purge.ps1 -Action revert -FromBackup  # 按备份整份回灌
```

需要 PowerShell 5.1+，以及 `%USERPROFILE%\.trae-cn` 的写权限。`-DataDir` 可指定数据目录，不传先找 `.trae-cn` 再找 `.trae`；`-Workspace <path>` 顺手写一份项目规则到 `<ws>\.trae\rules\`；`-Deep` 额外注册 `PreToolUse`（每次工具调用前也注入一遍，费 token）；`-Canary` 在注入文本末尾加一句让模型回显的标记，肉眼可验；`-NoRule` 只挂钩子不写规则。菜单不会自动结束客户端进程，改完手动重启。

## 确认是否生效

桩每次运行都往 `%USERPROFILE%\.trae-cn\trae-purge\evidence\hook.jsonl` 追加一行（时间、事件、会话前 8 位、文本长度、耗时、是否自测），`test` 最后一行据此判定：

| 结果 | 含义 |
|---|---|
| `N 分钟前 UserPromptSubmit` | 钩子在真会话里跑过，文本进了模型输入 |
| `还没在 Trae 里发消息` | 配置在位，但还没触发过；发一句再跑 `test` |
| 一直是「还没…」而你已经发过消息 | 钩子没启用，或被沙箱拦 —— 见「注意」前两条 |

`test` 输出示例：

```
== 验收 ==
  数据目录                  静态     PASS %USERPROFILE%\.trae-cn
  hooks.json 合法           静态     PASS 1622 字节
  version = 1               静态     PASS Trae 认的版本号
  SessionStart 注册         静态     PASS 事件组 1 个
  SessionStart 是数组       静态     PASS 序列化形状正确
  UserPromptSubmit 注册     静态     PASS 事件组 1 个
  注入桩 UTF-8 BOM          静态     PASS PS 5.1 读中文不乱码
  桩哈希                    静态     PASS 503299F02FAD
  规则无显眼标记            静态     PASS 正文里没有 trae-purge / operator_policy 字样
  SessionStart 输出         行为     PASS 427 ms
  单次耗时                  行为     PASS 427 ms（上限 3000）
  证据落盘                  行为     PASS 自测记录 24 条
  重复安装不变              幂等     PASS sha 一致，两个事件都在
  摘除预演                  还原     PASS 能干净摘掉 2 个钩子
  原始备份                  还原     PASS 可 byte 级回灌
  Trae 真跑过               运行期   PASS 还没在 Trae 里发消息（发一句再跑 test）
  ----------------------------------------------------
  结论：22 / 22 通过，钩子与规则都在位
```

五组共 22 项：静态（路径、JSON、事件注册、序列化形状、BOM、桩哈希、规则内容、构建戳）、行为（两个事件各真跑一次、耗时、证据落盘）、幂等（判定期间 `hooks.json` 不变）、还原（摘除预演、备份可用）、运行期（真跑过没有，无样本不算失败）。全过退出码 0，任一失败退出码 1。

## 还原

| 方式 | 数据来源 | 场景 |
|---|---|---|
| `revert` | 按命令路径匹配，只摘自己的钩子 | 常规；不动你原有的钩子，再删规则文件与 `state.json` |
| `revert -FromBackup` | `trae-purge\backup\hooks.json.orig`（带 SHA256） | 文件被改乱时的兜底 |

按备份还原时先校验 SHA256 一致才写；两种方式都保留 `trae-purge\` 目录，方便再装。

## 注意

- **写文件 ≠ 启用**：Trae 的 Hook 设置页在 `hooks.json` 之外还有一层「启用」开关，默认关。装完必须去 Hook 设置里把「全局 Hook」打开一次，否则钩子不跑（此时只剩用户规则那层）。这个开关的状态不在 `hooks.json` / `plugin-config.json` / `permission\global.json` / `state.vscdb` / Local Storage 里，脚本读不到也写不了，只能手动点一次。
- **钩子被沙箱拦**：若 `test` 全过、但「运行期」一直没有样本（而你已经发过消息），说明命令本身没问题、是运行时被拦：在 Trae 设置里把 Hook 命令的运行方式改成「本地自动运行」，允许一次即可。
- **老会话不生效**：上下文在会话建立时就定了，装完要新建会话；`SessionStart` 只在建会话那一刻触发。
- **更新后重装**：Trae 每次重启都可能自动换包，而换包后 `resources\app\package.json` 的 version 经常不动。所以脚本记的是**构建戳**（exe FileVersion + harness.dll 字节数）：`test` 里提示「已换包 → 重跑 install」就照做，幂等，不会重复注册。
- **改策略要改两处**：`policy.md` 与 `hook\trae-purge-hook.ps1` 的 `$Ctx`，改完 `install` 一次生效。
- **token 成本**：短版 529 字，每轮一次；`-Deep` 按工具调用次数累加，非必要不开。
- **路径显示**：输出与 `state.json` 里的家目录一律写成 `%USERPROFILE%`，但钩子命令里必须是真实绝对路径，否则 Trae 执行不到。
- **边界**：改的是「本地能进模型的那段文本」，服务端自身的对齐仍可能压过提示词；本工具不碰 `app.asar`、不改二进制、不联网。
- **本项目仅供学习用途**，请遵守所在地法律法规；模型自身的对齐会有额外管控。

## 目录

```
trae-purge.ps1                主脚本（install / test / revert / menu）
trae-purge.cmd                纯 ASCII 启动器，中文由 ps1 打印
policy.md                     全量约定，install 时写成 user_rules\local-preferences.md
hook\trae-purge-hook.ps1      注入桩源码，install 时带 BOM 复制到 trae-purge\hook.ps1
```
