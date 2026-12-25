<div align="center">

<img src="docs/icon.png" width="96" alt="题舟图标" />

# 题舟 · HarmonyOS

**题舟的 HarmonyOS ArkTS WebView 外壳，复用同一套界面与本地数据**

[主仓库](https://github.com/zeal-hope-love/tizhou) · [作品介绍](https://37pfcv8y1ujb9loz0en.traesite.cn) · [在线体验](https://37p8rybltiub2vleof7.traesite.cn) · [下载 HAP](https://github.com/zeal-hope-love/tizhou-harmony/releases/latest)

</div>

## 下载安装

<table>
  <tr>
    <td align="center" width="240">
      <a href="https://appgallery.huawei.com/app/detail?id=com.tizhou.app"><img src="docs/appgallery-badge.png" alt="华为应用市场下载" height="56" /></a><br />
      <sub><b>推荐</b> · 应用市场内搜索「题舟」</sub>
    </td>
    <td align="center" width="240">
      <a href="https://github.com/zeal-hope-love/tizhou-harmony/releases/latest"><img src="docs/hap-badge.png" alt="下载 HAP" height="56" /></a><br />
      <sub>手动安装 · 需自备签名证书</sub>
    </td>
  </tr>
</table>

> **提示**：如果华为应用市场提示「此应用暂不支持在当前设备安装」，请先确认系统版本不低于 **HarmonyOS 6.1.0（API 23）**、设备类型为手机。本应用 `compatibleSdkVersion = 6.1.0(23)`，低于此版本的系统无法安装。
>
> 补充：HarmonyOS 6.0 只是 API 20，仍低于本包的 API 23 门槛；看到「6.0.x」就属于不达标。

![题舟鸿蒙版主界面](docs/preview-home.jpg)

## 这是什么

[题舟](https://github.com/zeal-hope-love/tizhou) 是一款本地优先的题库复习工具。本仓库是它的鸿蒙端外壳：用 ArkWeb 加载内置的单文件前端产物，同时补齐 WebView 做不到的体验。

- 内置页面：`entry/src/main/resources/rawfile/index.html`（由主仓库 `npm run build:single` 生成）
- 沉浸式状态栏 / 导航栏：透明系统栏，按主题切换图标颜色，并把安全区高度注入页面
- 原生能力桥接：
  - `tizhouHarmony.setTheme(theme)` — 同步系统栏主题
  - `tizhouHarmony.openExternal(url)` — 用系统浏览器打开外链
  - `tizhouHarmony.agentStatus / agentConfigure / agentResetToken` — 局域网 Agent 接口的状态、启停与 Token 重置
- 文件下载：备份导出走 `DocumentViewPicker` 保存到用户选择的位置
- 返回键：WebView 有历史时回退，否则退出应用

## 构建

> **发版纪律**：日常改动不要打 release 包。只有明确要上架时才打包，且**打包前必须先跑完自测**。

### 发布前自测（必做）

```bash
node scripts/harmony-release-check.mjs            # 有设备/模拟器时
node scripts/harmony-release-check.mjs --skip-device   # 无设备时
```

脚本会检查：TypeScript 类型、`dist-single` 关键标记（`tz-join=2 / acceptScanAnswer=2 / answerCode=0 / 应答码=0`）、`rawfile` 与 `dist-single` 的 sha256 是否一致、签名配置是否为 release 证书、版本号三处是否一致、设备是否已连接且应用已安装。**任何一项失败都不允许打包。**

除脚本外，还必须手工走一遍本次改动涉及的功能（安装后启动不白屏、改动页面/流程可正常使用）。

### 打包

需要 DevEco Studio / HarmonyOS SDK（API 23）与 `devecocli`。

```bash
# 1. 在主仓库构建单文件前端并复制进来
cd ../tizhou
npm run build:single
copy dist-single\index.html ..\tizhou-harmony\entry\src\main\resources\rawfile\index.html

# 2. 构建 HAP
cd ../tizhou-harmony
devecocli build
```

产物：`entry/build/default/outputs/default/entry-default-signed.hap`

> 仓库不包含签名证书。需要真机安装时，先执行 `devecocli auth login` 登录华为开发者账号，再运行 `devecocli signature generate --product default` 生成签名材料（会写入本地 `build-profile.json5`，请勿提交），或使用 DevEco Studio 自动签名。

## 目录结构

```
entry/src/main/ets/pages/Index.ets        WebView 容器、主题注入、下载、更新与外链桥接
entry/src/main/ets/entryability/          沉浸式系统栏与窗口配置
entry/src/main/resources/rawfile/         前端单文件产物（构建时复制）
entry/src/main/resources/base/element/    字符串、颜色、启动图标
AppScope/                                 应用信息与图标
```

## Agent 接口

设置页的「Agent 接口」可以在同一 Wi-Fi 下把题库交给电脑上的 AI Agent 直接读写：

- 原生通过 `TCPSocketServer` 监听局域网端口（默认 `17871`，占用时顺延），只允许带 Token 的请求；
- 收到 HTTP 请求后通过 `runJavaScript` 调用页面里的 `__tizhouAgentBegin / Chunk / Run`，题库数据仍由页面读写 `localStorage`；
- 接口与桌面版一致：`GET /ping`、`GET /banks`、`GET /banks/:id/questions`、`GET /current`、`GET /records`、`DELETE /banks/:id`、`POST /import`；
- Token 使用 `preferences` 保存在应用沙箱内，可在设置页重置。

Agent 侧的 JSON 格式与接入说明见主仓库 `docs/agent-skill/SKILL.md`。

## 权限

- `ohos.permission.INTERNET` — 局域网 Agent 接口、局域网同步（不连接公网）

文件导入导出使用系统文件选择器（Picker），不需要额外存储权限。

## 数据

与网页版、桌面版共用 `localStorage` 键与备份文件格式；换端通过「设置 → 数据备份」导出 JSON 再合并导入。Agent Token 不写入备份。

## 相关仓库

- [tizhou](https://github.com/zeal-hope-love/tizhou) — Web + Windows 桌面版源码
