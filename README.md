# 群聊 AI 总结（WCAISummary）

当前版本：v0.5.0

微信聊天一键 AI 总结插件（自签注入 dylib，纯运行时，不依赖 Substrate）。
群聊为主，私聊亦可总结。

## 功能

- 聊天页导航栏「AI总结」按钮常显（长按消息菜单「AI 总结」为兜底入口），
  点时再判断群聊/私聊，卡片标题会区分
- 总结最近 50 / 100 / 200 条文字消息（默认 100），图片语音跳过
- 调用 DeepSeek API（OpenAI 兼容接口可改），Key 在设置页填写，只存本机
- 总结卡片：深灰玻璃 + 黄色 + 条纹字，可复制 / 转发
- 设置页：总开关、API Key、模型、接口地址、总结条数、实验上下文接口开关（默认关）、复制诊断、清空缓存、关于

## v0.5.0 修复（v0.4.0 真机总结成功后）

v0.4.0 总结成功出卡片，但总结页标题与状态栏重叠、关闭按钮被电池
图标压住无法返回（viewDidLoad 时 safeAreaInsets 为 0），设置页同样
有安全区问题；Markdown 星号原样显示；归属标注每条都标太啰嗦。
v0.5.0 改为：两页都在 viewDidLayoutSubviews 按真实安全区布局，关闭
按钮放大为 76x44 胶囊并加下拉关闭手势；**加粗**/#标题 渲染为富文本，
复制/转发用去星号纯文本；提示词只在关键结论/待办处标提出人。

## v0.2.0 修复（v0.1.0 真机诊断后）

v0.1.0 在真机上识别不到群聊、入口不出现。v0.2.0 改为：

识别三路：
1. 聊天页 VC 对象图深扫联系人对象，读 username ivar 偏移找 `@chatroom`；
2. 调用 VC 的 `getChatContactForSpecialMsg` /
   `cmd_getCurrentChatInfoWithGroupMemberLimit:`（核签名后调用）；
3. 兜底：所有聊天页都显示按钮，点时再判断，私聊允许总结。

取数四路（合并去重、按时间排序、取最近 N 条文字）：
1. 微信内置 `cmd_getChatContextWithMsgCount:onlySelf:`（文本/数组/字典都解析）；
2. `CMessageMgr GetTextMsg:DescendinglyToID:Limit:`；
3. `CMessageMgr GetMsg:FromID:Limit:LeftCount:`（指针参数传地址）；
4. 旧候选枚举、聊天页已加载消息、本地缓存积累兜底。

每路调用前核对 NSMethodSignature、留同步落盘面包屑，全部 @try，
失败降级提示发诊断，绝不闪退。诊断新增：识别三路各自结果、
联系人对象结构、cmd_getChatContext 返回类型（只记类型/长度/条数）。
诊断只带结构，不带消息内容、昵称和 Key。

## 构建

```bash
./build.sh   # 工具链/SDK 默认复用 ../WCFavGroups 下的 toolchain 与 sdks
```

产出 `WCAISummary.dylib`（arm64，iOS 14+，ad-hoc 签名）。
交付前自动跑 `check.sh` 静态自查。

## 作者

iFaNGMiNGi

## v0.3.0 修复（v0.2.0 真机闪退后）

v0.2.0 真机已验证：群聊识别三路、导航栏按钮、长按菜单均正常。
但点击总结调用微信内置 `cmd_getChatContextWithMsgCount:onlySelf:`
（当时在后台线程）后 3 秒微信重启。

v0.3.0 改为：

- 该接口默认禁用，设置页「实验：微信内置上下文接口」开关默认关，
  关时绝不调用；开启也只在常规取数不够时作最后兜底。
- 取数新顺序：① `GetTextMsg:DescendinglyToID:Limit:` →
  ② `GetMsg:FromID:Limit:LeftCount:`（指针参数传地址）→
  ③ 旧候选枚举 → ④ 页面已加载消息 → ⑤ 本地缓存 → ⑥ 实验接口。
  合并去重、按时间排序、取最近 N 条文字，逐条归属校验。
- 取数统一主线程调用（微信管理器按主线程设计），条数钳制 ≤200；
  诊断记录调用线程与每路结果。
- 诊断状态落盘：识别结果、取数各路结果、实验接口返回类型写入
  Documents 文件并同步 NSUserDefaults，启动时恢复并标注状态时间；
  闪退重启后复制诊断仍能看到崩溃前停在哪一路。
  只存打码 username，不存消息内容、昵称和 Key。

## v0.4.0 修复（v0.3.0 真机闪退后）

v0.3.0 真机取数路1 `GetTextMsg:DescendinglyToID:Limit:` 与路2
`GetMsg:FromID:Limit:LeftCount:` 已验证各得 30 条，但随后路3旧候选
枚举与路4页面对象图深扫时微信重启闪退。

核查路3枚举：候选名单因危险过滤漏了 del/mod 混入
`DelMsg:MsgList:`、`DelMsg:MsgList:DelAll:`、`HandleMsgList:MsgList:`
等，但这些方法返回 void，被调用前的签名检查（返回必须为对象）
全部拦下、从未真正调用；真正调用的只有只读的
`GetAppMsgList:AfterID:CreateTime:Limit:` 与
`GetAppMsgList:FromID:CreateTime:Limit:`（参数：群 username、0、
当前时间戳、100），不删不改消息。

v0.4.0 改为：

- 彻底删除路3候选枚举调用未知方法与路4页面对象图深扫代码；
  check.sh 新增拦截：禁止枚举调用、禁止 Del/Mod/Add 类选择器
  出现在取数路径。
- 取数只留：① `GetTextMsg:DescendinglyToID:Limit:` →
  ② `GetMsg:FromID:Limit:LeftCount:` → ③ 本地缓存（前两路全空才用）
  → ④ 实验 cmd 接口（默认关）。任一路取到 >0 条即停。
- 按消息 LocalID/SvrID 去重，实际条数如实显示；本地文字不足设定
  条数时卡片注明「实际 X 条（本地不足设定 Y 条）」。
