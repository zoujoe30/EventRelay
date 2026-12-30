# 开发与发布

GitHub 项目和发布包使用 `eventrelay`。安装后的菜单栏应用显示为「Mac 事件中心」。保留 `MacEventHub.app`、`app.maceventhub.desktop` 和原有配置格式，升级时可以沿用本机设置。

## 运行结构

```text
输入适配器 → Signal → SQLite 去重和规则 → 审批或本地收录
                                          ↓
事件记录 ← 结果和时间线 ← 单任务执行队列 ← 本次已授权的目标
```

| 目录 | 职责 |
| --- | --- |
| [Core](../Sources/Core) | 事件、规则、目标、配置、SQLite 事务、状态流转与清理 |
| [Service](../Sources/Service) | BOSS 列表判定、兼容状态、文件与系统事件、回环 HTTP、权限请求套接字 |
| [Connectors](../Sources/Connectors) | 命令行与官方 API、Webhook 和机器人请求、钥匙串 |
| [Interface](../Sources/Interface) | 菜单栏、App 列表与详情、方案预览、审批、系统权限与调度 |
| [Tests](../Tests) | 可执行测试、替身 CLI、真实回环网络、临时目录和离屏渲染 |

`Signal` 的来源与输入编号决定去重摘要。写入事件、登记去重和预留自动处理次数在同一个事务完成。事件编号是独立生成的 UUID。每次状态转移要求旧状态和修订号依然匹配。规则在接收时选定，派发前再次检查目标。程序异常退出后，不确定的请求需核对原服务。本地去重不保证第三方一定只执行一次。

兼容适配器只读同步已有通道状态。独立 BOSS 模式通过系统通知和列表复核检测变化。用户选择查看预览时要求当前列表、未读状态及原指纹唯一匹配。只有带本机签名配置的构建支持承接订阅和投递。详见 [Friday 与 BOSS 迁移](Friday.md)。

[连接服务](../Resources/Friday)负责续订、投递和双端角色。[独立校验器](../Components/Verifier)读取已配对私聊的回执。[钩子模板](../Components/hook_template.py)默认没有签名和来源绑定，不能用于审批。通用构建不包含这些工作进程。

另有两组测试。运行 `./Scripts/test-friday.sh` 可验证模拟收发、进程重启、互斥、回执和并发许可。运行 `./Scripts/test-verifier.sh` 可验证文字回执和投票，只读取测试中临时创建的数据库。两条命令均不申请权限、不发送消息，也不修改现有配置。

## 本地开发

推荐使用较新的 Swift 6 工具链，以 Swift 5 语言模式构建。构建脚本只使用系统框架、SQLite 和 macOS 自带工具。默认生成当前机器架构。

```sh
./Scripts/build.sh
./Scripts/test.sh
xcrun swift-format lint --strict -r Sources Tests Scripts/Icon.swift
HUB_PREVIEW_DIR="$PWD/.build/preview" ./Scripts/test.sh
```

渲染预览需要图形会话。设定 `HUB_VALIDATE_LIFECYCLE=1` 可以在独立临时目录中启动无窗口的普通和菜单栏测试 App，核对接收、暂停和打开退出的组合。测试使用独立临时数据库和钩子目录。会运行现有 CLI 的帮助命令、启动仅本机可见的临时服务器，不发起真实模型请求，也不调用外部通知。无 CLI 的环境跳过本机接口探测。仅在显式设置 `HUB_VALIDATE_KEYCHAIN=1` 时，测试会在随机命名的独立服务下创建、替换并删除随机测试项。图形预览含模拟事件，诊断页可能展示本机工具路径，请勿直接上传整个预览目录。

## 扩展选择

- 外部脚本和适配器优先使用 [HTTP v1](API.md)，隔离运行，无需重新编译。
- `AppID.source` 将专有事件映射到 App 标识。普通通知和应用动态使用系统给出的完整标识做精确匹配。`Settings.activeInputs` 在配置监听器前排除暂停的 App。旧版没有时机限制时，保持同时监听打开和退出。
- 新增内置来源时，在 `Kind` 定义稳定原始值。只生成最少的 `Signal` 字段，明确停用、休眠、恢复、去重和用户授权行为。不要让外部数据自选动作。
- 新增内置连接器时，在 `Destination` 增加类型，定义配置指纹和凭据生命周期，提供可读的目标预览，最后接入 `Runner`。默认强制逐条确认。用替身测试成功、拒绝、超时、目标变更和结果未知。
- 单个 App 的[方案](Agent.md)由用户预览后安装，只支持逐条确认。批量规则沿用 `MacEventHub.rules.v1`，带 `sourceApp` 或 `moment` 的导出使用 `MacEventHub.rules.v2`。单个文件最多 1 MiB，最多 200 条。导入总数也不能超过 200。导出移除自动派发授权，导入重建 UUID，强制关闭并逐条确认。参考 [示例](../Examples/sample-rules.json)。
- 新增审批来源需要保持决定和原请求的一一对应。不得通过 HTTP 提交许可，不得将模型生成的答案视为用户同意。

## 打包检查表

1. 同步 `Resources/Info.plist` 与 `Sources/Core/Model.swift` 的版本号。审查模板、示例、截图和 [文件清单](../Scripts/source-files.txt)，确保没有路径、运行数据库、凭据、通讯录或个人内容。新增文件要显式加入清单。
2. 用下列命令生成源码归档、当前架构应用归档与 SHA-256 校验清单。脚本拒绝覆盖同名产物。它会从源码归档解包，逐文件核对哈希，在全新的含空格目录里运行测试、构建 release，再解包应用验证签名。
3. 在安装目标上复核最低系统版本、通知、辅助功能、日历、登录启动、CLI 登录方式与更新路径。遇到已存在的审批钩子时确认其未被修改。
4. 确认[MIT 许可证](../LICENSE)随源码分发，复核复用代码与依赖。面向普通用户分发的二进制构建还需开发者签名、公证和目标机器验收。构建支持通过 `CODE_SIGN_IDENTITY` 指定已有签名身份，脚本不会上传或公证。本机临时签名检查只用于验证打包完整性。

```sh
python3 Scripts/package.py .build/distribution
(cd .build/distribution && shasum -a 256 -c SHA256SUMS.txt)
```

