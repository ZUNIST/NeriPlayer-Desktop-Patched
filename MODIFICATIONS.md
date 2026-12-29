# 相对上游的修改说明

本仓库最早基于 [cwuom/NeriPlayer-Desktop](https://github.com/cwuom/NeriPlayer-Desktop) 的 `692ffb3` 版本（`fix(player): correct playback UI and background rendering (#58)`）修改而来；**2026-12-30 已同步至上游 `NeriPlayer-26.12.36167`（`ae07a4c`）**，详见文末第 22 节。

**修改动机**：上游版本的网易云搜索在接口变更后失效，且「添加到歌单」只能写本地。本版本修复这些问题，并补上若干日常使用中缺失的能力。

---

## 1. 网易云搜索修复（核心）

**问题**：`/weapi/cloudsearch/get/web` 对**已登录**账号返回 `{"result": "<2 万字符 hex 密文>"}`，对**匿名**请求返回 `{"code": 50000005}`。两条路径都取不到 `result.songs`，表现为搜索永远为空。

**修改**（`src-tauri/src/api/netease/client.rs`）：

- `search()` / `cloudsearch()` 改用 `/weapi/search/get`，该接口在登录与匿名状态下均返回明文
- 字段做双向兼容：`ar`/`artists`、`al`/`album`、`dt`/`duration`
- 新增 `song_cover_map()`，通过 `/weapi/v3/song/detail` 批量补齐封面（`search/get` 不带封面）

## 2. 网易云歌单增删

上游的「添加到歌单」只写入本地 `PlaylistStore`，云端歌单只能看不能改。

**新增**（`client.rs` + `recommend_cmd.rs` + `main.rs`）：

- `manipulate_playlist_tracks(pid, ids, add)` → `/weapi/playlist/manipulate/tracks`
  参数：`op`(add/del)、`pid`、`trackIds`(JSON 字符串)、`imme`、`csrf_token`
- 命令 `add_tracks_to_netease_playlist` / `remove_tracks_from_netease_playlist`
- 「添加到歌单」对话框新增「网易云 - 歌单」分组，**只列自建歌单**（过滤 `subscribed` 与 `specialType === 5`）
- 歌单详情页右键菜单新增「从歌单中移除」，删除后同步重写详情缓存

**约束**：`specialType === 5` 是「我喜欢的音乐」，属特殊歌单，普通接口无法写入，只能走 `/song/like`；因此从列表中排除，避免用户点到必然失败的入口。

## 3. 专辑评论

**线程前缀是 `R_AL_3_{id}`，不是 `R_AL_0_`**——写错时接口不报错，只是静默返回 `totalCount: 0`，极易误判成「这张专辑没有评论」。

- `client.rs`：抽出 `get_resource_comments(thread_id, ...)`，歌曲用 `R_SO_4_`、专辑用 `R_AL_3_`
- `comment_cmd.rs`：`get_comments` 的 `target` 支持 `album:<id>` 前缀，新增 `netease_thread_id()` 统一解析；发评论、楼层回复也走同一解析
- 前端：专辑页在「全部播放」右侧新增评论按钮，图标与播放页一致（`chat_bubble`）

## 4. 评论点赞 / 发评论的安全验证

网易云的评论写操作（点赞、发评论、回复）不认普通 cookie，必须带**易盾 checkToken**。

### 踩坑记录

**① 纯 HTTP 取令牌的接口已下线**

```
POST /weapi/comment/checktoken/get
→ {"code": 404, "message": "接口未找到！"}
```

不带令牌直接点赞的返回：

```json
{"code": 250, "msg": "系统检测到您的设备存在安全风险，请更换设备后再尝试操作哦"}
```

**② 只能靠隐藏 WebView 跑易盾脚本**

`comment_token.rs` 的做法：新建一个 WebView → 打开 `music.163.com` → 注入 `acstatic-dun.126.net/tool.min.js` → `initWatchman` → `WM.getToken(businessId)` → 通过导航到保留域名的回调地址把令牌交回 Rust。

**③ 关键：窗口不能 `visible(false)`**

```rust
.visible(false)   // ❌ 这样写永远拿不到令牌
```

隐藏窗口里 `document.visibilityState === 'hidden'`，易盾据此判定为自动化环境，`getToken` 直接回调空字符串，前端表现为**「安全验证未通过」**。

必须让窗口处于"可见"状态（`visibleState === 'visible'`）。

**④ 但窗口又不能真的让用户看到**

按这个顺序试过，记录结果供参考：

| 做法 | 结果 |
|---|---|
| `visible(false)` | 验证失败 |
| `visible(true)` + 创建后 `set_position(-4000,-4000)` | 功能正常，但屏幕中央**闪一下** |
| `visible(false)` → `set_position` → `show()` | 验证失败（`visibilityState` 切换是异步的） |
| `visible(true)` + builder `.position(-32000,-32000)` | 坐标被 Windows 忽略，回落居中 |
| `visible(true)` + builder `.position(-4000,-4000)` | 仍居中（位置参数未生效） |
| `visible(true)` + Win32 `SetWindowPos` 到 -4000 | 仍闪（窗口已在屏幕上画了一帧） |
| `visible(true)` + `always_on_bottom(true)` | 曾采用：被主窗口盖住，功能稳定；主窗口非最大化时会露出白窗，已弃用 |
| **`visible(false)` + WebView2 控制器 `SetIsVisible(true)`** | **当前采用**：窗口永不显示，页面仍报 `visible`，既不闪也不影响令牌 |

**结论（2026-11-16 更新）**：关键是**把「窗口可见性」和「页面可见性」拆开**。`document.visibilityState` 由 WebView2 控制器的 `IsVisible` 决定，而不是由原生窗口是否在屏幕上决定（项目里最小化 / 收进托盘暂停渲染走的正是同一条通道，只是反向）。因此窗口用 `visible(false)` 创建后，对控制器调用 `SetIsVisible(true)`：页面认为自己在前台，watchman 正常签发令牌；窗口本身从不 show，也就不存在白底闪一帧的问题。

此前几版都在「让窗口可见但不被看到」上做文章——挪到屏幕外、压到最底层——这类做法依赖坐标或 z-order，**显示器布局、缩放比例、主窗口是否最大化一变就会失效**，这正是「修好一段时间后又出现白窗」的来源。写法上曾用固定的 `-4000` 坐标，多屏或负坐标布局下可能正好落进某块屏。兜底路径因此改成按虚拟屏幕边界动态计算（`GetSystemMetrics(SM_XVIRTUALSCREEN/...)` + 右侧 64px），只在拿不到 WebView2 控制器时才启用。

**验证**：2026-11-16 用户真机复测——点赞时白窗完全消失、点赞成功，取令牌走的是「窗口隐藏 + 控制器可见」主路径，未触发屏幕外兜底。



## 5. 行内歌手 / 专辑跳转

曲目行的歌手名与专辑名可点击跳转对应页面。

- `TrackInfo` 新增可选字段 `artistId`、`albumId`、`artists`
- 网易云歌单/专辑页直接使用接口返回的 `ar[]` / `al.id`
- 本地歌单与「我喜欢的音乐」没有预存 id，点击时查询一次 `get_netease_song_detail`
- **多歌手**（`ar` 长度 > 1）弹出选择菜单，单歌手直接跳转

## 6. 歌手页

- **热门排序**：上游用 `/api/v1/artist/songs?order=hot`，但该接口的 `hot` 排序已失效（`pop` 恒为 5.0，实际按专辑顺序返回）。改为先取 `/api/v1/artist/top/song`（`pop` 为真实热度，顺序与官方一致），再接全量分页、按 id 去重
- **专辑墙**：竖排列表改为网格卡片（`auto-fill, minmax(148px, 1fr)`）
- **头部紧凑化**：去掉全宽背景图，改为 120px 圆形头像 + 右侧信息；歌手名、统计、按钮同处第一行，整体高度由约 200px 降至约 140px
- **Tab**：由两个等宽胶囊改为左对齐的紧凑胶囊

## 7. 其他改进

| 项 | 说明 |
|---|---|
| 窗口记忆 | 引入 `tauri-plugin-window-state`；因窗口初始 `visible: false`，Windows 不允许对隐藏窗口最大化，故在 `show()` 之后通过 `apply_window_state` 命令补一次恢复 |
| 启动黑窗 | `security.rs` 原用 `Command::new("reg")` 读取 MachineGuid，Windows 下会闪一下控制台；改为 `winreg` 直接读注册表 |
| 音乐库记忆 | 记住上次停留的分区（本地/收藏/下载/网易云/B站/YouTube），存 key 而非下标 |
| 首页顺序 | 「每日推荐」提到第一位 |
| 侧边栏 | 图标组垂直居中并上移约一个图标高度 |
| 收藏提示 | 失败时透出业务码；`524`/`401` 分流为「该歌曲受版权限制，暂不支持云端同步」 |

## 8. 播放页评论 / 队列浮层

把评论与播放队列从侧边栏改成播放页右侧的就地浮层，覆盖歌词区，视觉上沿用播放页同一套深色玻璃。

| 项 | 实现 |
|---|---|
| 就地渲染 | `NowPlaying.vue` 的 `.np-right` 作为定位基准，两个面板直接渲染；原先 `Teleport to body` 的目标未挂载时会静默失败（按钮有动画、面板不出现） |
| 玻璃底色 | 两个面板统一为播放页同系深色玻璃 `rgb(0 0 0 / .24)` + `blur(20px) saturate(150%)` + `1px` 白边；宽 60%、高 `calc(100% - 12px)`、右侧留 2px、圆角 18px；发评论区去掉底色 |
| 文字 | 深色玻璃上统一白字（面板根 `color:#fff` + 覆盖 `--md-on-surface*` 与容器/胶囊配色变量），否则浅色主题会继承黑字 |
| 进场动画 | 从下往上浮 24px + opacity，`<Transition>`，`transform 260ms` / `opacity 200ms`。**队列的 inline 选择器必须比非 inline 通用规则多一个 `.queue-overlay`**，否则通用规则位置靠后会把它覆盖成「从右侧滑入且无淡入淡出」 |
| 开关 | 面板打开时再次点击同一按钮即关闭（评论、队列各自独立） |
| 文字可读性 | 面板根显式 `color: #fff` 并覆盖 `--md-on-surface*`；否则浅色主题下会继承全局黑字 |
| 当前播放项 | 歌名由主题色改纯白加粗、左侧音频均衡器条改纯白、去掉最左侧竖色条 |
| 清空队列按钮 | 由 `--md-error` 红色纯文字改为**中性细边胶囊**（方案 A）：透明底 + 白 `1px` 细边 + 白字，hover 只做中性加深；非浮层/浅色主题用 `--md-on-surface` + `--md-outline-variant`，避免白底白字 |

## 9. 浅色模式柔光遮罩

浅色主题的 surface 集中在 `#E6E2E8 ~ #FCF8FD`，整屏近白、层级差只有 5~7 个亮度点，长时间看刺眼。参考 iOS「降低白点值」的做法：**不改任何配色变量，只压亮部峰值**。

| 项 | 实现 |
|---|---|
| 唯一可调参数 | `.light-theme` 里的 `--light-dim-strength: 0.08`；改这一个数字即可换强度（0 关闭、0.04 极轻、0.12 上限参考） |
| 遮罩 | `body::after` 全屏 `position: fixed` + `rgba(28, 25, 22, var(--light-dim-strength, 0))`，`pointer-events: none`，`z-index: 2147483647` |
| 只在浅色生效 | `html.light-theme:not(.desktop-lyrics-page):not(.tray-popup-page) body::after { opacity: 1 }`；深色时变量回退 0 且 opacity 0，`opacity .3s` 与主题切换同步 |
| 排除透明窗口 | 桌面歌词 `desktop-lyrics-page`、托盘弹窗 `tray-popup-page` 的 html/body/#app 背景是 `transparent`，叠层会铺出灰块，必须排除 |
| 与动态取色关系 | `themeColor.ts` / `colorExtractor.ts` 的 `applyThemeVars` 在浅色下只写色彩令牌，surface 始终由 `.light-theme` 提供；本遮罩不碰这些变量，换封面 / 换主题色都不受影响 |
| 取舍 | 文字与专辑封面一起被轻压（与 iOS 行为一致）；播放页深色玻璃浮层也会略暗，8% 以内不明显；两个独立透明窗口不受影响 |

## 10. 播放时跟随封面的淡色染色（可一键回退）

- 设置项位于「设置 → 背景」顶部：`跟随封面染色` 开关（**默认关闭**）+ 开启后出现的 `染色强度` 滑块（4%–32%，默认 12%）。关掉开关即完全回到 `v1.3.0` 之后的纯白浅色，柔光遮罩恢复 8%。
- 颜色来源：`src/utils/ambientTint.ts` 独立从当前封面取色，用 `extractPalette(data, 16, true)`（与播放页一致，`isDark=true`）拿到 `accentBg`，再走 `resolveNowPlayingAccentBg()` 压暗。`NowPlaying.vue` 的 `accentBgStyle` 改为调用同一函数，两处颜色严格一致。
- **不要依赖 `NowPlaying.vue` 取色**：它是 `v-if="isNowPlayingOpen"`，播放页收起后组件卸载，首页拿不到颜色。App.vue 常驻 watch 负责刷新 `:root` 的 `--np-ambient-bg`，切歌自动更新。
- **也不要用 `colorExtractor.ts` 的 `accentBg`**：浅色模式下它传 `isDark=false`，`computeAccentBg` 会给出近乎白色的 `targetL=0.90`，和播放页深底不是一回事。
- CSS 生效条件：`html.light-theme.ambient-tint-on.ambient-tint-ready:not(.has-custom-bg)`（`ready` 只在封面取色成功后添加，失败时自动回白并保留 8% 遮罩，不会变成「更白」），另排除 `desktop-lyrics-page` / `tray-popup-page` 两个透明窗口；只覆盖 `--md-background` / `--md-surface` / `--md-surface-dim`，卡片容器保持白色以留层次；`--np-ambient-bg` 缺失时 `color-mix` 回退成 `#FCF8FD`，不会铺出脏色块。
- 染色生效时把 `--light-dim-strength` 置 0，避免与第 9 节的 8% 柔光遮罩叠加压暗。自定义背景图开启时由 `:not(.has-custom-bg)` 自动让位。
- **新增设置必须同步 Rust**：`src-tauri/src/settings/store.rs` 的 `AppSettings` 结构体、`Default` 与 `normalize()` 都要加同名字段，否则 `save_settings` 会把新字段丢掉（结构体有 `#[serde(default)]`，旧配置文件能平滑升级）。

## 11. 播放页工具栏：睡眠定时器改为下载按钮

- `NowPlaying.vue` 工具栏第 3 个按钮（原 `timer` 图标 + 倒计时 badge + 定时菜单）替换为「下载当前歌曲」：图标用已有的 `downloadActionIcon`（`download` / `downloading` / `cancel` / `refresh` / `error`），点击调用已有的 `handleDownloadAction()`，与「更多」面板里的下载项完全同一条逻辑（下载中可取消、已下载可重新下载）。
- tooltip / aria 用 `downloadActionLabel`（下载 / 下载中 / 重新下载 / 取消）；`currentSource === 'local'` 或 `downloadActionDisabled` 时按钮禁用但位置保留，工具栏图标数量不变。
- 顺带清掉组件内全部 sleep 死代码：`showSleepMenu` ref、`sleepOptions` / `handleSleepOption` / `formatSleepRemaining`、`closeToolbarPopovers` 与 `toggleToolbarPanel` 的 `'sleep'` 分支、Escape 关闭判定，以及 `.sleep-wrap` / `.sleep-popover` / `.sleep-option` / `.sleep-badge` 样式（组合选择器只删 sleep 部分，保留 speed 规则）。
- **只改播放页这个入口**：`stores/player.ts` 的睡眠定时器逻辑未动，但播放页原本是 App 内唯一的可视入口，换掉后界面上不再有设置定时的地方；四个语言文件里的 `player.sleep_*` 文案也保留未删。

## 12. 已知限制（非客户端可解）

`/weapi/song/like` 对**数字专辑 / 独家首发**曲目返回：

```json
{"code": 524, "msg": "当前环境异常，已取消喜欢"}
```

`401` 则表示歌曲已下架。经同批次对照测试（普通曲目返回 200），确认是**曲目级版权限制**，不是环境或登录问题。网易云用「环境异常」掩盖了真实原因，第三方客户端无法绕过。

## 13. B 站（哔哩哔哩）源下载修复

B 站 `fnval=272` 返回的是 DASH 音频分片（`.m4s`），原下载链路按「完整 mp3/flac」处理：容器认不出、拿视频时长做严格比对、写标签失败直接判失败、403 只重试同一个带签名的 URL。四件事叠加导致 B 站曲目几乎必然下载失败。本次全部改在 Rust 后端，前端调用方式不变：

- **容器识别**：`downloaded_audio_extension()` 新增 `is_fragmented_mp4_head()`，按 ISO BMFF box 链认出以 `styp` / `sidx` / `moof` / `mdat` 起头的分片 MP4，存成 `.m4a`，而不是 Content-Type 兜底的 `.mp3`。
- **宽松校验**：`validate_download_audio()` 新增 `relaxed_bilibili` 参数（仅 `source == "bilibili"` 打开）。lofty 读不出标签容器时降级用 symphonia 解码器验证；时长扫描不出来时退回来源时长；来源给的是**视频时长**、音轨常短几秒，因此跳过严格时长偏差判定。其它平台仍保持原有的 MD5 / 长度 / 时长 / 取消校验。
- **403 重新解析 + CDN 轮换**：B 站下载改走 `recovery::run`，遇 403 / 401 / 410 / 5xx 由 `refresh_bilibili_download_source()` 重新走 playurl 取新签名直链，并依次轮换 `candidate_urls` 里的 backup CDN。`bili_download_target()` 从 `trackId` / `album` 还原 bvid / avid / cid，保证多 P 视频不会重新解析到第一 P。
- **Range 对齐播放端**：`recovery::request()` 对 B 站 CDN 统一带 `Range: bytes=0-`（播放端本来就是这么拉的），避免边缘节点拒绝不带 Range 的整文件 GET；206 / 200 都按成功处理。
- **附加元数据降级**：B 站下载时歌词/封面 sidecar 与音频标签写入失败只记 warning，状态记为 `EMBED_FAILED`，音频本体照常落盘入清单；其它源仍按原逻辑严格失败。

单测：`download_cmd.rs` 增加分片容器识别、多 P 目标还原、B 站时长偏差放行（同时验证严格模式仍拒绝）；`download_recovery.rs` 用本地 HTTP 服务器验证 Range 头只加在 B 站 URL 上。

**验证状态**：编译期按代码路径与仓库已有的 `hls-init.mp4` + `hls-segment.m4s` fixture 验证（本机网络直连 B 站 playurl 被拦，因此没能在开发机抓真实 DASH 响应）；**2026-11-15 用户已在本机真机复测 B 站源下载成功**，端到端链路闭环。若日后某条流仍失败，需要下载任务的具体报错文案再收窄处理。

---

## 14. 关于页的 GitHub 入口指向本补丁仓库

上游**没有内置自动更新器**：`src-tauri/Cargo.toml` 不含 `tauri-plugin-updater`，`tauri.conf.json` 无 `plugins.updater` 配置，`README_EN.md` 也明确写明「no in-app automatic updater. Install the relevant Release manually.」。因此官方版本不会在后台覆盖本机补丁，此前「必须关闭自动更新」的提醒属于多余 precaution；后续版本仍建议保持 App 更新设置不变，但不存在被静默替换的机制。

App 内唯一指向「去哪获取新版本」的入口是 **设置 → 关于 → GitHub 仓库** 卡片，原值 `https://github.com/cwuom/NeriPlayer-Desktop`。本次改为：

- `src/views/SettingsView.vue` 的 `PROJECT_REPOSITORY_URL` → `https://github.com/ZUNIST/NeriPlayer-Desktop-Patched`（源码与 Release 都在该仓库）。
- `src/i18n/{zh-CN,zh-TW,en,ja}.json` 的 `settings.github_desc`：从「查看源代码」改为提示补丁源码与版本更新，四语言同步。

**刻意未改**的两处官方引用：`src/modules/audioEffects/model.ts` 与 `src-tauri/src/lyrics/external.rs` 的 `USER_AGENT` 中带 `cwuom/NeriPlayer` 的注释/字符串——前者是 GPL-3.0 要求的原始作者署名，必须保留；后者只是外部歌词服务的 User-Agent 标识，改动反而可能让服务端拒绝识别，且与更新源无关。`src-tauri/src/sync/github_api.rs` 的 `GITHUB_API_BASE` 属于云同步备份功能（owner/repo 由用户在设置里自行配置），同样与更新源无关。

如果将来需要真正的「App 内检查更新 / 一键安装」，必须引入 `tauri-plugin-updater`、配置 `latest.json` 与 minisign 公钥，并在自己的 Release 里产出对应签名产物；仅替换链接不等于自动更新。

---

## 15. 修复「启动时窗口突然变小」

`tauri-plugin-window-state` 保存状态时，若窗口处于最大化，记录的 `width/height` 是**最大化时的物理尺寸**（如 1728×1296），同时 `maximized: true`。它的 `restore_state` 恢复时仍会先按该尺寸 `set_size`、再 `maximize()`；而刚 show 的窗口在 Windows 上 maximize 偶发不生效，窗口就停在「最大化的中间尺寸」上——表现为打开窗口时突然比预期小一圈，且带 DPI 换算偏差，偶发且难复现。

修复（`src-tauri/src/main.rs`）：

- 插件初始化加 `.skip_initial_state("main")`，`main` 的初始恢复由 show 后的 `apply_window_state` 接管；其余窗口（`tray-popup`）仍走插件逻辑。
- `apply_window_state` 对 `main` 分支处理：读 `.window-state.json`，`maximized` 时只 `set_position(prev_*)` + `maximize()`，**不再 set_size**；非最大化才恢复保存的位置与尺寸（物理像素）。彻底消除中间尺寸闪现。
- 插件加 `.with_filter(|label| label == "main" || label == "tray-popup")`，一次性验证窗口（`netease-comment-token-<uuid>`，每次点赞/发评都会生成新 uuid）不再写进状态文件；启动时 `cleanup_window_state_file()` 清掉历史遗留条目，文件不再无限膨胀。

---

## 16. 歌手页歌曲行增加「更多」按钮（方案 B）

四个歌手页（网易云 / B 站 / 本地 / YouTube）的歌曲行原先只有右键菜单，没有歌单 / 专辑页那种可见的 ⋮ 按钮。本次补齐，且**复用页面已有的 `TrackContextMenu` 实例**，不新造菜单、不复制菜单项：

- `src/views/NeteaseArtistView.vue`、`LocalArtistView.vue`（行容器是 `div`）：时长后加 `<button class="track-more">`，`@click.stop="trackMenuRef?.open($event, track)"`。
- `src/views/BiliArtistView.vue`、`YouTubeArtistView.vue`（行容器本身是 `<button>`）：用 `<span class="track-more" style="cursor: pointer">` 避免按钮嵌套；YouTube 走页面已有的 `openTrackMenu($event, section, item)`，以便菜单里的「播放」仍能按 section 定位。
- 按钮外观直接复用 `src/styles/detail-view.scss` 里的 `.track-more`（32px 圆形、平时 `opacity: 0`、hover 行 0.6、hover 按钮 1 + 加深底色），四个页面都已 `@use '@/styles/detail-view.scss' as *`，无需新增样式。
- `TrackContextMenu.open()` 本身已区分事件类型：`contextmenu` 在光标处弹出，普通 click 则按 `rect.left / rect.bottom + 4` 贴着按钮弹出，并自行 `preventDefault` + `stopPropagation`。因此点 ⋮ 与右键弹出的是**同一个菜单**（播放 / 下一首播放 / 添加到队列 / 添加到歌单 / 下载 / 复制歌曲名 / 复制歌名与歌手，另有按曲目出现的「管理跳过区间」「在文件夹中显示」），单击整行仍照常播放。

注：歌单 / 专辑页的 ⋮ 用的是另一套 `ContextMenu`，菜单里含「多选」和「从歌单中移除」；歌手页没有多选模式，也不属于任何歌单，故未照搬。

---

## 17. 再修「反复最大化 / 还原后窗口变小」

第 15 节只覆盖「启动时恢复 `maximized: true`」这一条路径。实测短时间内连续最大化 / 最小化 3~4 次仍会触发窗口变小，原因是**另外两层竞态叠加**：

1. **运行时被拉回普通尺寸**：`src/modules/settings/uiScale.ts` 的 `installUiScale()` 监听 `onResized` / `onMoved`，100ms debounce 后串行执行 `apply()`。`apply()` 开头用一次 `Promise.all` 取 `innerSize()` 与 `isMaximized()` 快照，之后又隔着 `setMinSize()` 等多次 IPC 才调用 `setSize(new LogicalSize(width, height))`。快速切换时快照与执行时刻错配；Windows 对**最大化窗口**调用 `setSize` 会直接取消最大化并停在传入的普通尺寸，而 `height` 又被 `Math.min(availableHeight, ...)` 夹到工作区高度，于是窗口稳定停在一个偏小的尺寸且不会自愈。`ui_scale_supported()` 在非 macOS 恒为 `true`，这条链路在 Windows 上始终启用。
2. **状态文件被写脏**：`tauri-plugin-window-state` 的 `Resized` handler 与退出时 `update_state()` 都靠 `is_maximized()` 过滤，快速切换时同样错配，把「最大化时的物理尺寸 + 屏幕原点 (0,0)」写成 `maximized: false`。第 15 节的 `apply_window_state` 只处理 `maximized: true`，遇到这种条目会走 else 分支照常 `set_size(1728×1305)`，于是下次启动窗口依旧异常。

修复：

- `uiScale.ts`：`apply(value, resizeWindow = false)`。resize 触发的 `scheduleRefresh` **只刷新缩放上限与 `setMinSize`**，绝不再 `setSize` / `setPosition`；启动时也传 `false`，把窗口尺寸完全交给原生状态恢复。仅当用户主动修改 UI 缩放（`watch`）时才传 `true` 允许尺寸修正，且执行前**重新查询** `isMaximized` / `isFullscreen` / `innerSize` 二次确认，用此刻尺寸重算；状态已变就放弃尺寸修正（缩放本身照常应用）。另外把 `uiScaleLimitForSize()` 的入参改成**只依赖显示器工作区**，不再掺入 `outer - inner` 边框——最大化时 Windows 的不可见边框会变，会让 `percent` 抖动、改写 `settings.uiScale`、间接触发 `watch → setSize`。`setMinSize` 是原生下限约束，已足以阻止窗口被拖到布局之外。
- `src-tauri/src/main.rs`：新增 `classify_saved_size()`，用 `window.current_monitor()` 的屏幕物理尺寸与 DPI 把持久化条目分为 `Usable` / `LooksMaximized` / `Invalid`。`maximized: false` 但尺寸覆盖约 90% 屏幕且位置贴近原点 → 判为 `LooksMaximized`，只 `maximize()` 不 `set_size`；尺寸小于布局下限 960×720 或超过屏幕 → 判为 `Invalid`，**完全不碰窗口**，保留配置默认尺寸。`SavedWindowState` 全部字段加 `#[serde(default)]`，避免单个条目缺字段导致整份文件解析失败。
- 状态文件路径统一走 `window_state_path()`，优先 `app_config_dir()`（与插件写入一致），回退 `app_data_dir()`；`cleanup_window_state_file()` 复用同一函数。

**验证状态**：本机 `.window-state.json` 在复现后确为 `{"main": {"width": 1728, "height": 1305, "maximized": false, "x": 0, "y": 0, "prev_x": -11, "prev_y": -11, ...}}`，与上述判断吻合。快速切换属时序问题，只能实际操作回归；**2026-11-15 用户按「来回最大化 / 最小化 3~4 次」真机复测，窗口尺寸保持正常**，此路径已闭环。

---

## 18. 修「最大化状态关闭后，下次启动先闪一个小窗口再变大」

第 17 节解决了「窗口变小」，但把启动链路里的一个时序问题暴露出来：**在最大化状态下关闭 App，下次启动会先出现一个普通尺寸的窗口闪一下，然后才变成最大化**。

原因是「显示」与「最大化」隔着一次 IPC 往返：

1. 窗口以 `visible: false`、`1280×800` 创建（`tauri.conf.json`），避免 Vue 挂载前的白屏；
2. 前端 `src/main.ts` 在 Vue `mount()` 之后调用 `getCurrentWindow().show()` —— **此时窗口就以 1280×800 露出来了**；
3. 紧接着 `.then(() => invoke('apply_window_state'))`，Rust 才按持久化状态 `maximize()`。

第 2、3 步之间是完整的 IPC 往返，实测量级几十到几百毫秒，用户能清楚看到「小窗口一闪」。第 15 / 17 节把注意力都放在「怎么正确地最大化」上，没有处理「什么时候显示」。

修复思路是**把显示窗口的职责从 WebView 收回 Rust**，让 `show()` 与 `maximize()` 在同一次命令调用内连续完成：

- `apply_window_state` 现在负责显示窗口。内部拆出 `restore_main_window()`，只在**窗口仍隐藏时**摆好尺寸与位置，返回 `bool` 表示「显示后是否要最大化」。命令主体按 `maximize() → show() → maximize()` 执行：
  - 先 `maximize()` 是因为 Windows 的 `SW_MAXIMIZE` 会连带把隐藏窗口显示出来，最大化场景能做到**一露面就是最大化**，完全没有中间帧；
  - 个别情况下隐藏窗口的 maximize 不生效，所以在 `show()` 之后**补一次**（对已最大化的窗口是空操作）。两次调用在同一线程同一调用栈内，间隔微秒级，短于一个 DWM 合成周期（约 16ms），不会有中间帧。
- **所有早期返回路径都必须在外部 `show()`**：状态文件不存在、读取失败、JSON 解析失败、没有 `main` 条目、尺寸被判为 `Invalid`，一律 `return Ok(false)` 让外层照常显示。窗口不出现比尺寸不对严重得多。
- `src/main.ts` 不再自己 `show()`，只 `invoke('apply_window_state')`；`.catch()` 里保留一次 `show()` 兜底，防止命令本身失败导致应用不可见。
- `main.rs` 的 `setup()` 增加一个看门狗线程：10 秒后若 `main` 仍不可见，就 `show()` 并打 `warn`。这是为「前端早期异常导致命令没被调用」准备的最后一道保险——显示职责从 JS 移到 Rust 之后，这条风险必须补上。

**验证状态**：`cargo check`、`pnpm build`、`tauri build` 均通过，产物 85,647,360 字节；已确认 exe 内嵌新入口 chunk `index-Bq_qZr4l.js` 与新增日志串 `main window still hidden after 10s`。「有没有闪烁」是纯视觉判断，**2026-11-15 用户真机反复重启观察，确认不再闪小窗口**。

---

## 19. 自动下载「常听」歌曲

需求来自网易云的「边听边存 → 仅存常听歌曲」：把自己反复听的歌自动存到本地。本项目按「播放达标即下载」实现，默认关闭。

### 判定为什么不用「累计播放满 N 次」

网易云那套阈值没有公开文档，是黑盒，但它的意图可以反推：**只留真正会反复听的，省空间**。直接用「累计播放 ≥ 5 次」会有个明显偏差——三个月前循环过、现在早就不听的歌也会被下载，那是「曾经听过」而不是「常听」。

所以判定拆成两条，都基于已有的按天 bucket：

1. **近期重复**：统计窗口内播放次数 ≥ `autoDownloadMinPlays`（默认 10 天内 3 次）。窗口口径与统计页一致，按 `SyncPlaybackStatBucket.day_start_at` 聚合，因此能表达「最近」。
2. **听完整度**：`累计收听时长 ÷ (次数 × 单曲时长) ≥ 60%`。这一条用来区分「真的在听」和「开播就切」——一首歌播了 3 次但每次只听了 10 秒，不该算常听。单曲时长缺失时按通过处理，宁可多下一首，也不要因为早期记录没时长就永远不下。

「本地未下载」由前端用现成的 `isDownloaded()` 判断，不重复占空间。

### 实现

- **`stats_cmd.rs`**：新增命令 `check_auto_download_candidate(track, window_days, min_plays, min_completion)`，后端自行派生身份键（避免两端哈希规则不一致导致查不到统计），返回 `AutoDownloadCandidate { qualified, recentPlays, recentListenMs, completion, reason }`。聚合与完整度计算抽成纯函数 `recent_window_totals()` / `completion_ratio()`，便于脱离 `AppState` 单测。
- **`modules/download/autoDownload.ts`**（新文件）：`maybeAutoDownloadFrequent(track)`。依次检查总开关、来源（**只处理 `netease:`**，B 站 / YouTube 的 URL 解析与版权路径差异大，混进来会让失败原因难排查）、已下载 / 下载中、当日额度，然后调判定命令，达标则交给 `downloadStore.downloadTrack()`——队列、去重、失败重试、进度 UI 全部复用，不新增下载逻辑。
- **当日额度**：`localStorage` 存 `neriplayer.autodownload.quota = {date, count}`，按本地日期跨天自动重置。失败不计入额度。
- **触发点**：`playbackStats.submit()` 里 `record_playback_session` 成功之后，`void` 调用不 await。统计链路本身已确立「出问题不能影响播放」的约定，自动下载遵守同一条，全程静默失败。
- **设置项**：`auto_download_frequent`（默认 `false`）、`auto_download_window_days`（10，区间 3~90）、`auto_download_min_plays`（3，1~50）、`auto_download_daily_limit`（10，1~100）。**`store.rs` 的 `AppSettings` / `Default` / `normalize()` 三处与前端 `settings.ts` 的 interface / DEFAULT / KEY 映射 / normalize / refs / watch 源 / return 共八处必须同步**，漏一处就会出现「读得到存不上」或 `save_settings` 丢字段。
- **设置页**：主开关 + 开启后展开三个滑块（统计窗口 / 最少播放 / 每日上限），并显示「今日已自动下载 N / M 首」。四语言文案齐备。

### 验证边界

`cargo test --lib` 通过（新增 3 个测试：窗口内外与跨曲目排除、完整度区分完整/跳过、缺元数据放行）；`pnpm build`、`tauri build` 通过，产物 79,364,096 字节，已部署。

**验证状态**：判定逻辑有 3 个单测覆盖；**2026-11-15 用户真机复测「自动下载常听歌曲」正常**，端到端链路闭环。唯一保留的边界是 VIP / 独家版权歌曲拿不到 URL 会直接失败——这是网易云的限制（同第 16 节 `524` / `401` 的结论），不属于本功能缺陷。

---

## 20. 底部播放栏：通栏铺满 + 控制区按窗口居中

只改 `src/components/MiniPlayer.vue` 的样式，没有新增逻辑或设置项。目标是把原来让开左侧 80px 导航栏的播放条改成横贯整个窗口，与 Spotify / Apple Music 一致。

- `.mini-player` 的 `left: 80px` 改为 `left: 0`。侧栏 `z-index: 2`、本层 `100`，侧栏底部会被本层覆盖，视觉上就是「底栏垫在侧栏之下、通栏到底」，不必再改侧栏高度或留白。
- `.mp-body` 加 `padding: 0 16px`，内容跟着铺满整行：封面落在窗口左边缘、右侧按钮贴右边缘。与上方内容列（侧栏 80 + 16）不再对齐是刻意的——播放条是独立通栏组件，不隶属内容区。
- `.mp-left` 与 `.mp-right` 都设为 `flex: 1`，中间控制组因此严格居中于**整个窗口**。

**四次返工的教训**（`1491d5e` → `60c78d4` → `97791f3` → `7631a35`）：前三版依次做了通栏、内容铺满、按「内容列」居中，但用户仍反馈播放按钮偏右。根因是把居中基准当成了「侧栏右侧 → 窗口右边」这片区域的中点，实测右偏约 40px；`flex-basis: 80px` 一类补偿也是在同一个错误基准上推算。最后一版不再推算，改用 Pillow 装到临时目录对截图做像素测量，实测按钮中心 x=1007、窗口中心 x=960，才定位到基准错误。**布局对齐类问题应直接量像素，不要靠读 CSS 推断视觉中心。**

用户已真机复测确认居中正常（2026-11-15）。本版同时把 `README.md` 重写为补丁版说明（与上游差异、安装方式、构建与许可证），原上游 README 对新用户已不适用。

### 真机回归汇总（2026-11-15）

用户在本机逐项复测，**以下五项全部通过，本项目目前没有待验证的改动项**：

| 项 | 对应章节 | 结果 |
| --- | --- | --- |
| 启动不再闪小窗口 | 18 | 反复重启观察，无中间尺寸帧 |
| 反复最大化 / 最小化后窗口不变小 | 15 / 17 | 快速来回 3~4 次，尺寸正常 |
| 自动下载「常听」歌曲 | 19 | 按阈值正常触发 |
| B 站 DASH 源下载 | 13 | 下载成功、正常落盘 |
| 底部播放栏控制区窗口居中 | 20 | 无右偏 |

说明：窗口闪烁与布局对齐属于视觉判断，编译 / 单测不能替代真机确认，上表结论以用户实测为准。VIP / 独家版权曲目下载不到仍属网易云侧限制（第 12 / 16 节），不是回归失败。

---

## 21. 播放页进度条：纯呼吸动效（可切回旧波浪）

原实现是一条正弦波：振幅 2px、`x * 0.15` 的频率让 500 坐标里排了约 12 个波，相位 2 秒走一圈，暂停时 500ms 收平成直线。实际观感偏细碎，像示波器而不是播放进度。

**现在的默认形态「纯呼吸」**：整条线保持平直，只有**已播放段的线宽**在 2 → 3.6px 之间缓慢起伏，周期 4.8s（比原来的 2s 相位周期慢一倍多）。暂停时线宽按指数曲线约 300ms 收束回 2px，播放头同时向外扩散一次 360ms 的光晕，作为「停住」的收尾。

三个设计取舍：

- **不做任何横向波动**：形态信息全部交给线宽与播放头，安静、耐看，也不会被误认为音频可视化。
- **呼吸相位用绝对时间算**（`timestamp / 4800`），窗口失焦或掉帧后不会累积漂移。
- **暂停不重置相位**：与旧波浪一致，恢复播放时是接着走而不是重新起势。

**保留切回旧版**：设置 → 播放页 → 「波浪动画（旧版）」，默认关闭。打开后 `WaveformSlider` 走原来的正弦分支，两条路径共用同一套拖拽（`setPointerCapture`）、进度插值与 thumb 定位逻辑，只是波形计算不同。

**实现要点**：

- `WaveformSlider.vue` 新增 `legacyWave` prop（默认 `false`）。`animate()` 按 prop 分成两支：旧分支继续逐帧重建正弦 path，新分支每帧只写两段直线 `d` 与 `strokeWidth`，开销比原来更低。
- 「空闲停表」保留：不在播放且线宽已收敛回基准时停止 rAF，不空转。
- 暂停光晕用独立 class 触发 CSS 动画，**不改 thumb 尺寸**——尺寸被拖拽时的 12px 逻辑占用，改尺寸会打架。
- 只改播放页；MiniPlayer 的进度条是原生 `input[type=range]`，没有波形，未受影响。
- 设置项 `waveformLegacyWave` / `waveform_legacy_wave` 默认 `false`，同步 8 处（前端 interface / DEFAULT / refs / watch / return，Rust 字段与 `Default`，设置页开关）。`AppSettings` 有结构体级 `#[serde(default)]`，旧配置缺字段自动取默认值。

---

## 22. 同步至上游 `NeriPlayer-26.12.36167`（2026-12-30）

基线从 `692ffb3` 同步至 `cwuom/NeriPlayer-Desktop@NeriPlayer-26.12.36167`（`ae07a4c59b91fb006973c102cba402777d445677`），已将下列补丁完整移植并通过前端类型检查、回归脚本、Rust 单测与 Windows Release 构建验证：

1. **播放页进度条纯呼吸动效**（同第 21 节）：`WaveformSlider.vue`、`NowPlaying.vue`、`settings.ts`、`store.rs`、`SettingsView.vue`、四语 i18n，并补充适配 `26.12.36167` 的设置搜索索引 `src/modules/settings/searchIndex.ts`。
2. **播放页评论区 / 队列深色玻璃浮层**（同第 8 节）：就地覆盖歌词区、统一深色玻璃底、白字高可读、24px 上浮进场动画、中性细边「清空队列」胶囊。
3. **播放页工具栏下载按钮**（同第 11 节）：原睡眠定时器位置改为下载当前歌曲（导出 `isCurrentDownloading` 并清理 `NowPlaying.scss` 中的 sleep 样式）。
4. **歌手页 UI 改版与热门排序修复**（同第 6、16 节及 `08a3702`）：120px 圆形头像紧凑头部、专辑网格墙、左对齐紧凑 Tab、真实加载转圈与 `picUrl` 头像候选、四平台歌曲行 ⋮ 按钮，以及后端 `/api/v1/artist/top/song` 置顶去重。
5. **多歌手选择菜单头像与 hover 强化**（同 `ba59e06`）：`ContextMenu.vue` 支持圆形头像与失败回退、`color-mix` 高亮，`useNowPlayingContextMenu.ts` 异步缓存拉取网易云歌手头像（独立 `watch`，兼容 AST 回归测试）。
6. **歌单 / 专辑 / 收藏页行内跳转与专辑评论入口**（同第 3、5 节）：`client.rs` 抽出通用 `*_resource_*` 评论方法，`comment_cmd.rs` 通过 `netease_thread_id()` 支持 `album:` → `R_AL_3_`；`NeteasePlaylistView.vue` / `FavoritePlaylistView.vue` / `LocalPlaylistView.vue` 支持行内跳转歌手与专辑，专辑页新增评论入口。
7. **底部播放栏通栏铺满 + 整窗口居中**（同第 20 节）：`MiniPlayer.vue` 设为 `left: 0`；适配 `26.12.36167` 的 228px 可折叠侧栏（`App.vue` 不再动画底栏 `left`，`SideNav.vue` 在 `.has-mini-player` 时收起高度避免遮挡设置按钮）。

**未重复叠加的旧补丁**：
- `SideNav.vue` 80px 图标栏垂直居中（`26.12.36167` 已重构为 228px 可折叠歌单侧栏）。
- 浅色模式全局 `body::after` 8% 柔光遮罩与独立 `ambientTint`（`26.12.36167` 已内置原生「背景偏色」`backgroundTint` 与新浅色表面色板）。

**验证结果**：`pnpm typecheck` 通过、`test-artist-metadata-navigation.mjs` 60/60、`test-queue-panel-order.mjs` 12/12、`test-queue-panel-reorder.mjs` 7/7、`test-volume-controls.mjs` 8/8、`test-search-full-queue.mjs`、`test-settings-search.mjs`（248 项）全部通过；Rust `settings::store` 50/50、`comment_cmd` 6/6 通过；Windows Release 构建版本 `26.12.36167` 已实机替换校验。

---

## 构建

```bash
pnpm install && pnpm build
echo '{"build":{"beforeBuildCommand":""}}' > tauri.buildonly.json
npx tauri build --no-bundle --config tauri.buildonly.json
```

前置要求：Rust（MSVC 工具链）+ Visual Studio Build Tools + Node 18+。

**不要用 `cargo build` 替代**——它不会嵌入前端资源，产物打开是空白页。判断构建是否成功看 `.rdata` 段是否约 39 MB。

### 22. 同步至上游 `NeriPlayer-26.12.36167`（2026-12-30）

基线从 `692ffb3` 同步至 `cwuom/NeriPlayer-Desktop@NeriPlayer-26.12.36167`（`ae07a4c59b91fb006973c102cba402777d445677`），已将下列补丁完整移植并通过前端类型检查、回归脚本、Rust 单测与 Windows Release 构建验证：

1. **播放页进度条纯呼吸动效**（同第 21 节）：`WaveformSlider.vue`、`NowPlaying.vue`、`settings.ts`、`store.rs`、`SettingsView.vue`、四语 i18n，并补充适配 `26.12.36167` 的设置搜索索引 `src/modules/settings/searchIndex.ts`。
2. **播放页评论区 / 队列深色玻璃浮层**（同第 8 节）：就地覆盖歌词区、统一深色玻璃底、白字高可读、24px 上浮进场动画、中性细边「清空队列」胶囊。
3. **播放页工具栏下载按钮**（同第 11 节）：原睡眠定时器位置改为下载当前歌曲（导出 `isCurrentDownloading` 并清理 `NowPlaying.scss` 中的 sleep 样式）。
4. **歌手页 UI 改版与热门排序修复**（同第 6、16 节及 `08a3702`）：120px 圆形头像紧凑头部、专辑网格墙、左对齐紧凑 Tab、真实加载转圈与 `picUrl` 头像候选、四平台歌曲行 ⋮ 按钮，以及后端 `/api/v1/artist/top/song` 置顶去重。
5. **多歌手选择菜单头像与 hover 强化**（同 `ba59e06`）：`ContextMenu.vue` 支持圆形头像与失败回退、`color-mix` 高亮，`useNowPlayingContextMenu.ts` 异步缓存拉取网易云歌手头像（独立 `watch`，兼容 AST 回归测试）。
6. **歌单 / 专辑 / 收藏页行内跳转与专辑评论入口**（同第 3、5 节）：`client.rs` 抽出通用 `*_resource_*` 评论方法，`comment_cmd.rs` 通过 `netease_thread_id()` 支持 `album:` → `R_AL_3_`；`NeteasePlaylistView.vue` / `FavoritePlaylistView.vue` / `LocalPlaylistView.vue` 支持行内跳转歌手与专辑，专辑页新增评论入口。
7. **底部播放栏通栏铺满 + 整窗口居中**（同第 20 节）：`MiniPlayer.vue` 设为 `left: 0`；适配 `26.12.36167` 的 228px 可折叠侧栏（`App.vue` 不再动画底栏 `left`，`SideNav.vue` 在 `.has-mini-player` 时收起高度避免遮挡设置按钮）。

**未重复叠加的旧补丁**：
- `SideNav.vue` 80px 图标栏垂直居中（`26.12.36167` 已重构为 228px 可折叠歌单侧栏）。
- 浅色模式全局 `body::after` 8% 柔光遮罩与独立 `ambientTint`（`26.12.36167` 已内置原生「背景偏色」`backgroundTint` 与新浅色表面色板）。

**验证结果**：`pnpm typecheck` 通过、`test-artist-metadata-navigation.mjs` 60/60、`test-queue-panel-order.mjs` 12/12、`test-queue-panel-reorder.mjs` 7/7、`test-volume-controls.mjs` 8/8、`test-search-full-queue.mjs`、`test-settings-search.mjs`（248 项）全部通过；Rust `settings::store` 50/50、`comment_cmd` 6/6 通过；Windows Release 构建版本 `26.12.36167` 已实机替换校验。

---

## 构建时的坑

1. **必须用 MSVC 工具链**。`x86_64-pc-windows-gnu` 能编过，但链接时报
   `ld.exe: .rsrc merge failure: multiple non-default manifests`，产物嵌了两个同 ID 的 manifest，
   WebView2 自定义协议注册失败，启动即「无法访问此页面」。

2. **`cargo build --release` 不行**，必须 `npx tauri build --no-bundle`。
   前者产物约 48 MB 且 `.rdata` 明显偏小。**别用总体积判断**——MSVC 把代码段压小了，
   正好和缺失的资源量抵消，容易误以为成功。

3. **Vite 清 dist 会被批量删除保护拦截**（`SAFE_DELETE_BULK_CONFIRM_REQUIRED`，阈值 50 文件）。
   正确做法是先向使用者请求授权再清理，不要换命令或换语言去绕开拦截。
   本地 `vite.config.ts` 暂以 `build.emptyOutDir: false` 规避清空；代价是旧 hash 文件累积在
   `dist/assets/`，Tauri 会把它们一并嵌进 exe，体积逐次变大，授权后定期清一次即可。

4. **浅克隆推不上去**。`git clone --depth 1` 后直接 `git push` 会报
   `remote unpack failed: index-pack failed` / `did not receive expected object`。
   需先 `git fetch --unshallow <上游地址>` 补全历史。

5. **编译可能卡死**：cargo/rustc 进程在但 CPU 十分钟不涨，`target/release/deps` 最新文件 mtime 停滞。
   处理：终止这两个进程后重跑，增量通常 2~3 分钟。

6. **部署报 `Device or resource busy`**：进程句柄未释放，等 5~7 秒再覆盖。

7. **`cargo` 不在 PATH**：`npx tauri build` 报
   `failed to run 'cargo metadata' ... program not found`（Git Bash 会话常见）。
   先 `export PATH="/c/Users/zuni/.cargo/bin:$PATH"` 再构建。

### 补丁脚本

`scripts/patch_all.py` 可在上游更新后重新应用 26 处核心补丁（锚点匹配，跨版本比 git diff 稳）：

```bash
python scripts/patch_all.py
```

覆盖范围：搜索修复、歌单增删、收藏错误链路、侧边栏居中、启动黑窗消除。
**不在其中**的（需对照本文档手工补）：专辑评论、行内导航、歌手页改版、窗口状态插件。


## 许可证

上游为 **GPL-3.0-or-later**，本衍生版本沿用同一许可证，原始 `LICENSE` 与版权声明完整保留。
2026-10-07 之前以 MIT 发布的代码保留其原声明（见 `LICENSES/MIT.txt`）。

## 免责声明

本项目仅供个人学习与自用，与网易云音乐、哔哩哔哩、YouTube 官方无关。所有音乐内容版权归各自权利人所有。
