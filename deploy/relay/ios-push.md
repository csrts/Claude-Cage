# 给自建 Cage 配置 iPhone 通知

通知默认关闭。请先用自己的 HTTPS 中继完成 Mac 与 iPhone 配对，确认手机能打开一个已授权的会话。中继不发送 Apple 推送，也不需要保存 Apple 密钥；已部署的中继不需要为了推送改配置。关闭中继或电脑离线时，手机仍可能看到此前已经送达的通知，但无法操作原请求。

## 准备 Apple 签名与密钥

- 在自己的 Apple 开发者团队下，用明确的 App ID 为 iOS 主应用启用 **Push Notifications**，选择带推送权限的签名。安装在手机上的主应用包标识必须与桌面配置里的值完全一致。仅有普通的未签名 IPA，无法验证真机推送。
- 在同一团队准备有权向该 App ID 发通知的 APNs 签名密钥。将下载的 `.p8` 放到 Mac 上自己专用的目录，目录权限设为 `0700`、文件权限设为 `0600`。不要把它上传到中继、提交到仓库、发到聊天或复制到手机。
- 开发签名的 `aps-environment=development` 对应 `sandbox`，通常是 Xcode 选真机直接运行时的签名；分发签名的 `aps-environment=production` 对应 `production`，例如 TestFlight 的签名。自行签名时检查签完的 App 实际权限，不要凭 IPA 文件名或 Debug/Release 判断。换团队、包标识或环境后，从匹配的新签名版本重新登记设备。

[Apple：配置 APNs token 签名](https://developer.apple.com/documentation/usernotifications/establishing-a-token-based-connection-to-apns) · [Apple：向 APNs 提交通知](https://developer.apple.com/documentation/usernotifications/sending-notification-requests-to-apns)

## 配置电脑

让 Cage 的 Mac 后台进程从启动环境读取这些值。前四项只有密钥文件路径和非秘密标识，不要把 `.p8` 内容放进环境变量。请选择实际安装在手机上的包标识，不要照抄示例。

| 变量 | 值 |
| --- | --- |
| `CAGE_APNS_KEY_FILE` | 本机私有 `.p8` 文件的绝对路径 |
| `CAGE_APNS_KEY_ID` | Apple 提供的 APNs 签名 Key ID |
| `CAGE_APNS_TEAM_ID` | 拥有 App ID 和密钥的 Apple Team ID |
| `CAGE_APNS_BUNDLE_ID` | 已安装 iPhone 版的主应用包标识 |
| `CAGE_APNS_ENVIRONMENT` | `sandbox` 或 `production`，与实际签名匹配 |

在启动前配置全部五项，并在保存手头工作后完全退出旧版 Cage 后台再重启。仅关闭窗口会保留后台，无法加载新的值。若测试版放在「应用程序」，可在已设置好这些变量的终端中运行 `/Applications/Cage.app/Contents/MacOS/Cage`。Mac 需要能访问 Apple 对应的 HTTPS 推送服务；不用在中继公开通知或审批接口。移除全部五项并重启即可在电脑端关闭发送。

## 在手机上验证

1. 打开已配对的电脑，在 Cage 的通知设置里开启想接收的事件并允许 iOS 通知；系统通知权限关闭时可从 iOS 设置恢复。连接旧版本电脑或未配置发送端时，需要先更新或完成电脑配置。
2. 用一个非敏感的测试会话分别检查等待确认、完成和失败通知。配置免打扰后，等待确认会静默投递，完成和失败不弹通知。iOS 的通知设置或专注模式仍可能改变展示方式。
3. 点通知，在 Cage 里打开原会话的审阅画面。锁屏只提供查看，不批准或拒绝工具请求，也不恢复排队消息。若请求已处理、超时、权限变化或电脑离线，以打开 Cage 后看到的最新状态为准。
4. 在 Cage 前台打开进行中的会话以启动实时活动。此版不承诺从未打开的会话在后台自动开启灵动岛。锁屏展示只含通用状态，不显示项目名、会话内容或命令。
5. 在 iOS 撤回通知权限后，检查系统不再展示新通知。若要停止电脑发送，请在手机连上电脑时关闭 Cage 中的通知，或直接在电脑撤销该手机配对。已经送达的系统通知不一定会自动消失。

测试时请不要将原始 APNs 响应、设备 token、原配对码、Apple 密钥或通知内部标识粘贴到聊天或工单。通知里只有通用状态与定位会话所需的随机标识，Mac 的命令、文件路径、工具参数和回复不会发送给 Apple。
