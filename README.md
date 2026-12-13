<div align="center">

<img src="docs/icon.png" width="96" alt="题舟图标" />

# 题舟 · HarmonyOS

**题舟的 HarmonyOS ArkTS WebView 外壳，复用同一套界面与本地数据**

[主仓库](https://github.com/zeal-hope-love/tizhou) · [作品介绍](https://37pfcv8y1ujb9loz0en.traesite.cn) · [在线体验](https://37p8rybltiub2vleof7.traesite.cn) · [下载](https://github.com/zeal-hope-love/tizhou-harmony/releases/latest)

</div>

![题舟鸿蒙版主界面](docs/preview-home.jpg)

## 这是什么

[题舟](https://github.com/zeal-hope-love/tizhou) 是一款本地优先的 AI 题库复习助手。本仓库是它的鸿蒙端外壳：用 ArkWeb 加载内置的单文件前端产物，同时补齐 WebView 做不到的体验。

- 内置页面：`entry/src/main/resources/rawfile/index.html`（由主仓库 `npm run build:single` 生成）
- 沉浸式状态栏 / 导航栏：透明系统栏，按主题切换图标颜色，并把安全区高度注入页面
- 原生能力桥接：
  - `tizhouHarmony.setTheme(theme)` — 同步系统栏主题
  - `tizhouHarmony.checkUpdate(requestId)` — 原生请求版本清单并回传，绕过本地页面的跨域限制
  - `tizhouHarmony.openExternal(url)` — 用系统浏览器打开外链
- 文件下载：备份导出走 `DocumentViewPicker` 保存到用户选择的位置
- 返回键：WebView 有历史时回退，否则退出应用

## 构建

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

产物：`entry/build/default/outputs/default/entry-default-unsigned.hap`

> 未签名 HAP 仅可安装到模拟器；真机需要先用 `devecocli auth login` 登录，再执行 `devecocli signature generate --product default` 配置签名。

## 目录结构

```
entry/src/main/ets/pages/Index.ets        WebView 容器、主题注入、下载、更新与外链桥接
entry/src/main/ets/entryability/          沉浸式系统栏与窗口配置
entry/src/main/resources/rawfile/         前端单文件产物（构建时复制）
entry/src/main/resources/base/element/    字符串、颜色、启动图标
AppScope/                                 应用信息与图标
```

## 权限

- `ohos.permission.INTERNET` — 检查版本、调用用户配置的 AI 接口

文件导入导出使用系统文件选择器（Picker），不需要额外存储权限。

## 数据

与网页版、桌面版共用 `localStorage` 键与备份文件格式；换端通过「设置 → 数据备份」导出 JSON 再合并导入。API Key 不写入备份。

## 相关仓库

- [tizhou](https://github.com/zeal-hope-love/tizhou) — Web + Windows 桌面版源码
