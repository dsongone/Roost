<div align="center">

<img src=".github/screenshots/icon.png" width="120" alt="Roost icon">

# Roost

**A quiet, native, ad-free X client for iPhone and iPad.**

Open source · Free · No ads · No tracking

[中文](README.md) · [Install](#install) · [Privacy](PRIVACY.md) · [Contributing](CONTRIBUTING.md)

<img src=".github/screenshots/en-home.jpg" width="250" alt="Home timeline"> <img src=".github/screenshots/en-home-dark.jpg" width="250" alt="Dark mode with automatic translation"> <img src=".github/screenshots/en-detail.jpg" width="250" alt="Post detail with replies">

</div>

> [!IMPORTANT]
> Roost is an independent, community-maintained client. It is not affiliated with, endorsed by, or partnered with X Corp., and the “X” marks belong to their owners. Roost talks to X through the web session you sign in to on your own device, so changes to X’s interfaces or terms may affect it. Decide for yourself whether that risk is acceptable. The software is provided “as is”, without warranty of any kind.

## Why Roost

- **No ads.** Promoted content is filtered out, so timelines contain only posts.
- **A native iOS app.** Written in SwiftUI and UIKit with the Liquid Glass design of iOS 26. Gestures, dark mode and Dynamic Type follow the system.
- **Your account stays on your device.** Sessions live in the system Keychain and each account is kept separate. There are no analytics SDKs and no middleman servers.
- **Open code.** Roost is public under GPL-3.0, so you can check every network request yourself.

## Reading

<img src=".github/screenshots/en-poll.jpg" width="230" align="right" alt="Post detail with poll results in the Paper theme">

- Switch between For You and Following at the top of Home, and pin the lists and communities you read most next to them. Following can be sorted by latest or popular.
- Come back to the post you left off at. A refresh can keep your place or jump to the newest posts.
- Read threads, quotes, polls, articles, community notes and edit history in the app. Videos and GIFs can play automatically.
- Search your bookmarks and likes, or filter them by photos, videos or links. Posts you have read stay in your reading history.

<br clear="right">

## Translation

- Posts in other languages can be translated automatically, and one tap brings back the original. X’s translation is the default.
- You can use your own cloud service instead: DeepL, Gemini, Anthropic or any OpenAI-compatible API. API keys are kept in the Keychain on your device.
- Articles are translated on the device by Apple’s translation by default, once you have installed the languages in iOS.

## Appearance

<img src=".github/screenshots/en-appearance-menu.jpg" width="230" align="right" alt="Themes and accent colors">

- Four themes (Light, Dark, Dim and Paper), an option to follow the system, and six accent colors.
- Adjust text size, line spacing, reading density and media size separately, with a live preview at the top of the page.
- Collapse long posts, change how numbers are shown, and rearrange the post action bar and the bottom tab bar.

<br clear="right">

## Posting

<img src=".github/screenshots/en-composer.jpg" width="230" align="right" alt="Composer with a poll">

- Write posts, replies, quotes and polls, or a whole thread in one go.
- Attach photos, GIFs and videos. Photos can be cropped, rotated and given alt text, and poll choices can carry images.
- Schedule posts, and view or edit the drafts saved on X.
- Unfinished posts are kept as drafts on your device. From Safari or any other app, share text, links, photos or a video straight into a Roost draft.

<br clear="right">

## Filters and muting

<img src=".github/screenshots/en-filters.jpg" width="230" align="right" alt="Filters and muting">

- **Local filters** hide or collapse posts by keyword or pattern. The rules never leave your device.
- **Post labels** let you hide posts X labels as AI-generated or as paid partnerships.
- **Topics and post types**: hide topics you don’t want, or hide reposts, replies or quotes in a single timeline.
- **Rule lists** import filter rules that others maintain in public GitHub repositories.
- **The hardlabor.ai list**: accounts on this public list are collapsed by default. You can turn this off in Local filters.
- **Settings on X**: manage muted words, muted accounts and blocked accounts from the same page.

<br clear="right">

## Working with iOS

- **Multiple accounts**: tap your picture in the top-left corner, or swipe in from the left edge, to open the account drawer and switch. Each account has its own cache, drafts and filters.
- **Open in Roost**: send an X link from Safari’s share sheet to the app.
- **Shortcuts**: open Roost’s editor with text filled in, or go straight to a tab.
- **Cleaner links**: common tracking parameters are removed when you open, copy or share a web link.
- **iPad**: multiple windows and keyboard shortcuts.

## Not there yet

- **Direct Messages** are not supported yet. Message links open X in your browser.
- **Spaces and live broadcasts** can’t be played in the app yet. Their links open X in your browser.
- **Push notifications**: Roost has no server and sends no push notifications, so open the app to check for new ones.

## Install

Requires iOS / iPadOS 26.0 or later. Roost is not on the App Store and is distributed only through GitHub.

**Build from source**

Open `Roost.xcodeproj` in Xcode 27, select the Roost scheme and an iOS simulator, and run the app. To install it on your own device, copy `Config/Local.xcconfig.example` to `Config/Local.xcconfig` and enter your development team and bundle ID prefix. See [Contributing](CONTRIBUTING.md).

**AltStore / SideStore source**

In [AltStore](https://altstore.io) or [SideStore](https://sidestore.io), open Sources, tap +, and add this URL to install Roost and get new versions as in-app updates:

```
https://github.com/yescomputer/Roost/releases/latest/download/altstore-source.json
```

The app and its two extensions each use one App ID.

**Sideload manually**

You can also download `Roost-vX.Y.Z-unsigned.ipa` and its matching `.sha256` file from [Releases](https://github.com/yescomputer/Roost/releases), verify the checksum, then install it with SideStore or AltStore.

## Feedback and contributing

- Found a problem or have an idea? Open an [issue](https://github.com/yescomputer/Roost/issues), or start the form from About Roost in the app.
- To fix bugs, improve translations or repair a broken endpoint, start with [Contributing](CONTRIBUTING.md) and the [Code of Conduct](CODE_OF_CONDUCT.md).
- Report security issues privately as described in the [Security Policy](SECURITY.md). **Never** post cookies, tokens or unredacted diagnostic exports in a public issue.
- See the [Changelog](CHANGELOG.md) for release notes and [NOTICE](NOTICE) for third-party credits.

## License

Roost is released under the [GNU General Public License v3.0](LICENSE).

<sub>The screenshots use fictional accounts and posts. For the authors and original files of the CC0 photos used in avatars and posts, see the <a href="NOTICE">photo credits</a>.</sub>
