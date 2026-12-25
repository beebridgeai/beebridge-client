# 客户端账户与用量协议

## 浏览器授权与凭据

macOS 的公开客户端 ID 是 `beebridge-macos`，Windows 使用独立的 `beebridge-windows`。发行方为 `https://beeaicloud.com`，资源服务为 `https://api.beeaicloud.com`。应用通过系统浏览器发起 `/oauth/authorize`，使用 S256 PKCE、随机 state、随机端口的 IPv4 回环地址和 `/beebridge/callback` 路径。校验回调的 state 与 issuer 后，将授权码、相同的回调地址及 verifier 交给 `/oauth/token`。取消或过期时重新发起授权。

### 授权结果页与返回客户端

个人登录、企业空间登录和工作 Key 确认共用本地授权结果页。有效授权码显示「授权成功」，仅表示浏览器授权结果已送达，兑换和保存结果以客户端为准。拒绝授权显示「已取消授权」，其他合法错误显示「授权未完成」。以上回调均返回 200 并只消费一次。无效请求返回 400，不占用后续有效回调。关闭标签页或拒绝打开应用不影响兑换。

用户点击「打开蜂桥客户端」后，macOS 和 Windows 正式版使用 `beebridge://open`，Windows 预览版使用 `beebridge-preview://open`。仅接受本渠道完整固定链接，只打开或恢复连接中心。协议不接收查询参数、片段、凭据或工具指令。Windows 安装器按用户注册，通过 `--open-url` 传入单个链接，卸载时仅移除仍指向本安装的注册。

页面尝试清除地址栏查询参数，不回显授权码、state、原始错误和凭据。资源全部内嵌，禁止缓存、外部请求及页面嵌套。脚本和样式使用单次响应的随机 nonce。浏览器禁止脚本关闭标签页时提示系统快捷键。

### 账户凭据

当前 `native_pat` 登记和 App 请求的范围为 `profile:read`、`usage:read`、`api_key:read` 和 `api_key:reveal`。账户 PAT 用于读取本人资源。用户选定具体 Key 后才读取模型凭据，并用它请求模型目录和配置目标工具。macOS 将两类凭据存入 `~/.beebridge/credentials.json` 的不同字段，按账户标识查找。Windows 使用当前系统用户的凭据管理器，分别保存账户和工具绑定所需的凭据。断开蜂桥账户时清理账户侧的凭据，工具绑定及离线恢复记录由工具管理操作处理。Windows 在每个目标环境启用时需单独登记，并用两个测试账号验证精确用量和账号隔离。

| 请求 | 客户端用途 |
| --- | --- |
| `GET /api/user/self`、`GET /api/status` | 本人资料与原生额度、当前 quota/USD 比例。以十进制换算金额，比例未知时保留未知。 |
| `GET /api/token/`、`POST /api/token/{id}/key` | 分页读取脱敏 Key，按选中的 ID 取密。 |
| `GET /v1/models` | 验证所选 Key 并读取其模型目录。Codex 的「沿用 Codex 设置」允许有效空目录或缺少协议声明。手动下拉项只展示已核实支持 Responses 的模型。网关拒绝 Key、响应损坏或网络错误时提示重试。 |
| `GET /api/pricing` | 当所选 Key 的目录缺少协议声明时，为 Codex 和 WorkBuddy 补充同名模型的协议信息。不能据此扩展 Key 可用的模型范围。 |
| `GET /desktop/v1/usage` | 用本人 PAT 读取窗口内的用量。日期、模型、小时、请求数、Tokens 和账户费用保持同一统计口径。 |

## WorkBuddy 自定义模型

WorkBuddy 需要明确选择支持 `openai` 的模型。目录声明接口时必须匹配 `POST /v1/chat/completions`，排除同时标注图像生成、向量、视频或重排的条目。目录未提供可靠的工具调用能力标记。单独勾选新模型时默认关闭工具调用。「全选」同时勾选可用模型和工具调用，随后可逐项关闭。「清空」清除两列勾选。蜂桥自身不发送测试推理请求。

用户确认后将同一个模型 Key 明文写入个人版 `.workbuddy/models.json` 的各个选中条目。全选仅覆盖此 Key 的兼容模型，跳过手动添加的同名模型。蜂桥不修改 WorkBuddy 的登录身份和辅助任务选择。连接中心仅统计经过本地恢复记录核对的蜂桥模型。数量为零时显示「官方默认」，有记录时显示「已配置 N 个蜂桥模型」。读取失败或出现冲突时提示核对配置。数量不代表会话正在使用的模型。断开蜂桥账户后仍可离线恢复。

## 时间区间与显示

`start_timestamp` 和 `end_timestamp` 是含首尾的 Unix 秒。`view=interval` 用于不超过 86,400 秒的精确窗口，可在小时内开始或结束。近 24 小时使用滚动窗口，今天、昨天及周概览按 `Asia/Shanghai` 日界计算。周概览涵盖今天及前六个自然日。服务的消费记录覆盖、保留期和晚到数据会影响结果。

- 周概览优先显示完整汇总；旧服务按同一窗口取本人的 `GET /api/log/self/stat` 消费合计。只观察到可靠的逐日正额时显示「已记录小计」。可验证零额显示 `$0.00`，缺乏计量显示 `—`。概览无需逐条导出日志。
- 合计暂时不可取时，仅在同一账户、授权及兼容窗口内显示缓存并标记「上次同步」。授权失效要重新登录，权限不足时根据服务端响应收回对应数据。金额、请求数、Tokens 和缓存率分别反映各自的覆盖范围。
- 服务器支持精确窗口时，用两个获授权的测试账户核对身份隔离以及窗口内金额、小时与模型小计。旧服务返回可识别的网关首页时走兼容读取。正式版验收分别记录精确接口和兼容模式的结果。

例如，合成样本的完整周合计为 `$19.28`，若只剩可验证的逐日数据合计 `$19.00`，卡片显示 `$19.00` 并附「已记录小计」。今日消费使用自己的区间。测试中同一个日期可以同时贡献到今日和本周，两张卡片分别显示各自的结果。

## 个人空间与企业空间

仅在用户主动申请企业访问时，桌面端先匿名读取 `https://beeaicloud.com/.well-known/oauth-authorization-server`。校验固定 issuer、授权地址和 `desktop_workspace_clients_supported` 列表中的本端公开客户端 ID。旧服务未声明、开关关闭、本端未登记或发现请求失败时，留在客户端提示，保留现有登录和工具绑定。用户可另选个人登录，个人登录不依赖此检查。能力声明本身不授予任何权限。

macOS 在连接时勾选「在浏览器中申请工作空间访问」，Windows 选择「连接个人与企业账号…」。已有个人授权通过账户入口重新连接。两端用原客户端 ID 和四项 scope，另在 /oauth/authorize 中带 workspace_access=member，由用户在浏览器勾选企业授权。每个设备授权仍只使用一枚个人 PAT。旧授权或仅同意个人访问时保留个人功能。

首次进入个人空间。空间选择保存在当前设备的对应账号下，和网页偏好独立。有企业权限时可查看本人现在及以后加入的有效企业。主窗口和菜单栏或系统托盘共享同一空间。切换只更新所查看的钱包、用量和可选 Key。每个工具沿用自己已保存的配置，有需要时分别改绑。

以下路径相对于 https://api.beeaicloud.com/desktop/v1，要求个人账户 Bearer，响应使用 success/code/message/data/trace_id 信封。参考[两端共用的脱敏样例](fixtures/desktop-workspace.json)。

| 请求 | 用途 |
| --- | --- |
| GET /workspaces | 核对个人账号、有效成员列表和工作 Key 交付能力。旧授权收到 DESKTOP_WORKSPACE_CONSENT_REQUIRED 时可重新连接。 |
| GET /workspaces/{tenant_id}/summary?days=7 | 本人工作钱包与按北京时间统计的 7、14 或 30 天实际消费、请求、每日数据和模型分布。金额由十进制字符串表示，未知保留空值。 |
| GET /workspaces/{tenant_id}/keys?p=1&page_size=50 | 脱敏可用工作 Key，UUID 与个人 Key 整数 ID 区分。 |
| POST /work-key-requests | 选择 Key 后提交目标 UUID 和版本、工具、用途、回环地址、随机 state 和 S256 challenge。打开固定域名确认页。 |
| POST /work-key-requests/{id}/exchange | 校验回调 state、issuer、code 后携带原 PAT、verifier 和同一回环地址领取一次。申请最多 5 分钟，确认后最多 60 秒。结果未知需重新授权。 |
| POST /work-key-requests/{id}/cancel | 放弃未完成申请。 |

企业数据须与当前授权、账号、企业、成员、工作 UID、版本和用量周期一致。刷新失败保留上次成功快照，明确失去成员资格时清除工作数据。不使用个人用量兼容接口填补企业结果。个人 Key 路径仍使用 /api/token/。

配置每一项工具前由相同账号在浏览器确认设备、工作钱包、Key 与用途，已开启 MFA 时输入动态码。工作 Key 仅交给这次申请的客户端。自动配置沿用现有工具凭据存储，macOS 的 Claude Gateway 会将所选凭据写入受限的本地 Profile。手动导出 JSON 不含凭据，手动查看须单独确认，最长 90 秒。不能确认当前生效配置时显示待核验。退出账户或切换空间不撤销已经交给工具的 Key。需要阻断后续调用时，应在企业控制台停用对应 Key 或成员。

### 首次创建与配置保护

[首次创建的联合样例](fixtures/desktop-default-work-key.json)与两端解析及 Go 测试共用。`eligible` 和 `created` 是首次接入前后的列表页，`request` 是不含真实凭据的创建申请样例。

- 首次创建要求第一页和完整列表总数均为零，`default_key_state` 为 `eligible` 且 `default_key_group` 为 `auto`。状态 `available`、`disabled`、`expired`、`exhausted`、`revoked`、`group_unavailable`、`pending` 和 `unavailable` 都不触发创建。旧服务无字段时继续支持控制台管理。已有一把可预选，多把需用户选择。
- 仅在主动接入时发送 `key_source=create_default`，省略 `key_uuid` 和 `key_version`。已有 Key 保持原请求。管理网页明确批准创建及指定工具的一次交付，启用 MFA 才要求动态码。`409 DESKTOP_WORK_KEY_CHANGED` 表示目标已变，`503 TENANT_CACHE_PENDING` 表示尚在生效。结果不明时只刷新，不重复发放或重试兑换。
- 新建兑换结果必须带 `key_source=create_default` 和真实 UUID、版本。核对本人身份、工作账户、工具、用途，并重新读取列表核对新 Key 名称「默认工作 Key」和组别。验证模型和本机预览后由用户保存。取消保存不删除已发放的 Key。Claude 手动导入先导出不带 Key 的 JSON，点击短时查看后才授权创建和展示，macOS 最多 90 秒，Windows 最多 60 秒。
- Codex 的 `beebridge` 已存在但没有可验证的接入记录时，先检查网关、安装和覆盖风险。符合条件时在保留旧项的前提下独立配置 `beebridge_desktop`，用新绑定的凭据助手切换默认路由。旧 Profile 仍可能走原钱包。恢复须核验本次受管项、预览原计费归属并保留无关配置。不要手动删除旧项或根据同名判断 Key 归属。
