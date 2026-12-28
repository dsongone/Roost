<div align="center">

<img src=".github/screenshots/icon.png" width="120" alt="Roost 图标">

# Roost

**一个安静、原生、没有广告的 X 客户端，给 iPhone 和 iPad。**

开源 · 免费 · 无广告 · 无追踪

[English](README.en.md) · [安装](#安装) · [隐私说明](PRIVACY.md) · [参与贡献](CONTRIBUTING.md)

<img src=".github/screenshots/zh-home.jpg" width="250" alt="主页时间线"> <img src=".github/screenshots/zh-home-dark.jpg" width="250" alt="深色模式与自动翻译"> <img src=".github/screenshots/zh-detail.jpg" width="250" alt="帖子详情与回复">

</div>

> [!IMPORTANT]
> Roost 是社区独立维护的非官方客户端，与 X Corp. 没有任何隶属、合作或背书关系，“X” 相关商标归其所有者所有。Roost 通过你在本机登录的网页会话访问 X，平台接口或服务条款的变化都可能影响使用，请了解风险后自行决定。软件按“现状”提供，不附带任何担保。

## 为什么选 Roost

- **没有广告。** 推广内容直接过滤，时间线里只有帖子。
- **原生 iOS 应用。** 用 SwiftUI 和 UIKit 编写，采用 iOS 26 的液态玻璃界面，手势、深色模式和动态字体都跟随系统。
- **账号只留在你的设备上。** 登录会话存放在系统钥匙串，多个账号互相隔离。没有统计 SDK，也没有中转服务器。
- **代码公开。** 以 GPL-3.0 开源，每一处网络请求都可以自己核对。

## 阅读

<img src=".github/screenshots/zh-poll.jpg" width="230" align="right" alt="帖子详情与投票结果（纸感主题）">

- 在主页顶部切换“推荐”和“关注”，常看的列表和社区也能固定在旁边。“关注”可按最新或热门排序。
- 离开后再回来，仍停在上次读到的位置。刷新时可以保留位置，也可以直接跳到最新。
- 连续帖、引用、投票、长文、社区笔记和编辑历史都能在应用内阅读，视频和 GIF 可以自动播放。
- 书签和赞过的帖子可以搜索，也可以按照片、视频、链接筛选。看过的帖子会留在浏览历史里。

<br clear="right">

## 翻译

- 外语帖子可以自动翻译，点一下就能切回原文。默认使用 X 的翻译服务。
- 也可以换成自己的云端服务：DeepL、Gemini、Anthropic，或兼容 OpenAI 接口的服务。API 密钥只存在本机钥匙串。
- 长文默认由设备上的 Apple 翻译处理，需要先在系统里装好对应的语言包。

## 外观

<img src=".github/screenshots/zh-appearance-menu.jpg" width="230" align="right" alt="主题与强调色">

- 浅色、深色、柔和深色和纸感四种主题，也可以跟随系统，另有六种强调色。
- 正文字号、行距、阅读密度和媒体尺寸都能单独调整，改动在页面顶部即时预览。
- 可以折叠长帖、更改数字的显示方式，也能调整帖子操作栏和底栏的按钮与顺序。

<br clear="right">

## 发帖

<img src=".github/screenshots/zh-composer.jpg" width="230" align="right" alt="发帖与投票">

- 发帖、回复、引用、发起投票，也能一次写好整串连续帖。
- 支持照片、GIF 和视频。照片可以裁剪、旋转、添加替代文字，投票选项也能配图。
- 可以定时发布，也可以查看和编辑保存在 X 上的草稿。
- 没写完的内容会存为本机草稿。在 Safari 或其他应用里点“分享”，文字、链接、照片和视频都能直接存进 Roost 草稿。

<br clear="right">

## 过滤与静音

<img src=".github/screenshots/zh-filters.jpg" width="230" align="right" alt="过滤与静音">

- **本机过滤**：按关键词或匹配模式隐藏或折叠帖子，规则只保存在这台设备上。
- **帖子标记**：分别隐藏 X 标记的 AI 生成帖子和付费合作帖子。
- **话题与帖子类型**：隐藏不想看的话题，或在某条时间线里单独隐藏转帖、回复或引用。
- **规则列表**：从公开的 GitHub 仓库导入别人维护的过滤规则。
- **hardlabor.ai 名单**：默认折叠这份公开名单上的账号，可以在“本机过滤”里关闭。
- **X 上的设置**：在同一页管理已静音的字词、已静音和已屏蔽的账号。

<br clear="right">

## 系统集成

- **多账号**：点左上角头像或从屏幕左缘右滑，打开账号抽屉切换账号。每个账号的缓存、草稿和过滤规则各自独立。
- **在 Roost 中打开**：在 Safari 的分享菜单里，把 X 链接转到 Roost 打开。
- **快捷指令**：带着文字打开 Roost 的编辑器，或直接打开某个标签页。
- **链接清理**：打开、复制或分享网页链接时，自动去掉常见的跟踪参数。
- **iPad**：支持多窗口和键盘快捷键。

## 目前还没有的功能

- **私信**：还不支持，私信链接会在浏览器中打开 X。
- **音频空间与直播**：还不能在应用内收听或观看，相关链接会在浏览器中打开 X。
- **系统推送通知**：Roost 没有服务器，不会推送通知，需要打开应用查看。

## 安装

需要 iOS / iPadOS 26.0 或更高版本。Roost 不在 App Store 上架，只通过 GitHub 发布。

**从源码构建**

用 Xcode 27 打开 `Roost.xcodeproj`，选择 Roost scheme 和 iOS 模拟器即可运行。安装到自己的设备时，把 `Config/Local.xcconfig.example` 复制为 `Config/Local.xcconfig`，填入开发团队和自己的 Bundle ID 前缀。详见[参与贡献](CONTRIBUTING.md)。

**AltStore / SideStore 订阅源**

在 [AltStore](https://altstore.io) 或 [SideStore](https://sidestore.io) 的“源”（Sources）页面点“+”，添加下面的地址，即可安装 Roost，并在应用内收到新版本更新：

```
https://github.com/yescomputer/Roost/releases/latest/download/altstore-source.json
```

App 和两个扩展各占一个 App ID。

**手动侧载**

也可以在 [Releases](https://github.com/yescomputer/Roost/releases) 下载 `Roost-vX.Y.Z-unsigned.ipa` 和同名 `.sha256` 校验文件，核对后用 SideStore 或 AltStore 安装。

## 反馈与参与

- 遇到问题或有建议，欢迎提交 [Issue](https://github.com/yescomputer/Roost/issues)，也可以从应用的“关于 Roost”页进入反馈表单。
- 想修 Bug、改进翻译或修复失效的接口，请先看 [参与贡献](CONTRIBUTING.md) 和 [行为准则](CODE_OF_CONDUCT.md)。
- 安全问题请按 [安全策略](SECURITY.md) 私下报告。**不要**在公开 Issue 中贴出 Cookie、令牌或未脱敏的诊断导出。
- 版本变化见 [更新日志](CHANGELOG.md)，第三方致谢见 [NOTICE](NOTICE)。

## 许可证

Roost 以 [GNU General Public License v3.0](LICENSE) 开源。

<sub>截图使用虚构的账号和帖子。头像与配图采用 CC0 照片，作者和原图链接见 <a href="NOTICE">素材致谢</a>。</sub>
