# 让 Agent 准备一个 App 的配置

在 App 详情点「拷贝给 Agent 的说明」，把这段格式说明和你的需求一起交给 Agent。第一次打开、还没有添加 App 时，首页也有这个入口。它不会把事件记录、登录状态和密钥交给 Agent。

![一个 App 下选择多种事件的示例](detail.png)

例如，可以把下面这句话和配置说明一起发给 Agent。

> 每次打开备忘录时，想让 Codex 给我一份三行的写作准备清单。请生成 Mac 事件中心能打开的 .eventhub 文件，保留逐条确认。

拿到文件后双击打开，核对来源、事件、目标和任务。点「应用方案」才会保存。下一次收到匹配事件时，事件中心会展示待发内容并等待选择。关闭或取消预览不会修改设置。

## 可复制的示例

[邮件通知示例文件](../Examples/mail.eventhub)使用通知到达信号，不包含邮件正文。以下例子仅在备忘录进程启动时触发。已经打开时切换窗口不会触发。

```json
{
  "format": "MacEventHub.app.v1",
  "app": "com.apple.Notes",
  "event": "launch",
  "target": "codex",
  "name": "写作准备",
  "task": "只提供三行写作准备清单，不读取笔记或访问文件。"
}
```

## 生成约定

文件是 UTF-8 JSON，扩展名为 `.eventhub`，最多 16 KiB。使用普通文件，不接受符号链接。字段值均为字符串。一份方案只添加一个 App 的一个事件和一条任务规则。可以为一个 App 提供多份不同方案，已有选择会保留。

| 字段 | 取值 |
| --- | --- |
| `format` | 固定为 `MacEventHub.app.v1` |
| `app` | 已安装 App 的完整 Bundle ID，按标识精确匹配 |
| `event` | 普通事件为 `launch`、`quit`、`notification`。专用事件见下表 |
| `name` | 规则名，单行，1 至 60 个字符，最多 240 个 UTF-8 字节 |
| `target` | `codex` 使用 Codex CLI，`harness` 使用 DeepSeek Harness，`deepSeek` 使用 DeepSeek 官方 API |
| `task` | 非空的文字任务，最多 1,800 个 UTF-8 字节。不要包含命令、账号、密钥或私人文件内容 |
| `contains` | 可选。标题或详情需要包含的单行文字，忽略大小写，最多 120 个字符和 480 个 UTF-8 字节 |

| 已启用的专用来源 | `app` | `event` | 传给模型的信息范围 |
| --- | --- | --- | --- |
| 访达 | `com.apple.finder` | `newFile` | 新文件名或批量计数 |
| 日历 | `com.apple.iCal` | `upcoming` | 开始时间，已明确开启时包含标题 |
| BOSS 直聘 | `com.hpbr.bosszhipin` | `bossMessage` | 新消息信号，无会话正文 |

专用事件需要由用户先在应用内选好目录、授权日历或接入消息来源。方案不会授予额外权限，不能配置审批钩子、替人确认、修改连接或开启自动派发。已有规则优先。新方案与现有无条件规则冲突时会提示核对。暂停状态会保留。通知捕获受系统日志可见性影响。

## 本地校验

在源码目录中运行下面的命令。只检查文件格式，不启动界面、不改变设置。安装路径不同的机器可调整 `app`。

```sh
app="$HOME/Applications/MacEventHub.app"
"$app/Contents/MacOS/MacEventHub" --agent-help
"$app/Contents/MacOS/MacEventHub" --check-plan Examples/mail.eventhub
```

校验成功返回 0，校验失败返回 2。是否已安装对应 App、启用了专用事件、存在规则冲突或配置了目标，需要在预览中核对。双击文件或使用 `open -a "$app" Examples/mail.eventhub` 显示预览。事件派发后是否成功以本机记录为准。

需要让已运行的脚本上报事件或等待一次人工选择时，见[回环接口](API.md)。批量交换停用的规则模板见[开发说明](Development.md)。

