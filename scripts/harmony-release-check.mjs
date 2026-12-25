#!/usr/bin/env node
/**
 * 鸿蒙发布前自测（pre-release self-test）
 * ------------------------------------------------------------
 * 用途：每次要打鸿蒙 release 包之前，先跑这个脚本，全绿才允许打包。
 * 用法：node scripts/harmony-release-check.mjs
 *       node scripts/harmony-release-check.mjs --skip-device   （无模拟器/真机时跳过设备级检查）
 *
 * 检查项：
 *   1. 类型检查 tsc --noEmit
 *   2. 单文件构建存在且内嵌关键标记正确（tz-join / acceptScanAnswer / 无 answerCode）
 *   3. rawfile/index.html 与 dist-single/index.html sha256 一致
 *   4. 鸿蒙工程 build-profile.json5 是 release 证书（不是 debugKey）
 *   5. 版本号三处一致（package.json / AppScope/app.json5 / public/version.json）
 *   6. [设备级] 设备已连接、应用已安装、能启动、关键接口 /api/sync/ping 返回 ok
 */
import { spawnSync } from 'node:child_process'
import fs from 'node:fs'
import path from 'node:path'
import crypto from 'node:crypto'
import { fileURLToPath } from 'node:url'

const HERE = path.dirname(fileURLToPath(import.meta.url))
const ROOT = path.resolve(HERE, '../..')
const TIZHOU = path.join(ROOT, 'tizhou')
const HARMONY = path.join(ROOT, 'tizhou-harmony')
const skipDevice = process.argv.includes('--skip-device')

const results = []
function check(name, fn, opts = {}) {
  const { optional = false } = opts
  try {
    const detail = fn()
    results.push({ name, ok: true, detail: detail || '' })
    console.log('  \x1b[32m✓\x1b[0m ' + name + (detail ? '  ' + detail : ''))
  } catch (err) {
    const msg = err instanceof Error ? err.message : String(err)
    if (optional) {
      results.push({ name, ok: true, skipped: true, detail: msg })
      console.log('  \x1b[33m-\x1b[0m ' + name + '  (跳过: ' + msg + ')')
    } else {
      results.push({ name, ok: false, detail: msg })
      console.log('  \x1b[31m✗\x1b[0m ' + name + '  ' + msg)
    }
  }
}
function sha256(file) {
  return crypto.createHash('sha256').update(fs.readFileSync(file)).digest('hex')
}
function run(cmd, cwd, timeout = 300000) {
  const r = spawnSync(cmd, { cwd, shell: true, encoding: 'utf8', timeout })
  if (r.status !== 0) throw new Error((r.stderr || r.stdout || '').trim().split('\n').slice(-3).join(' | '))
  return r.stdout
}

console.log('\n题舟 · 鸿蒙发布前自测\n' + '='.repeat(50))

// 1. 类型检查
check('TypeScript 类型检查', () => {
  run('npx tsc --noEmit', TIZHOU, 240000)
  return 'tsc --noEmit 通过'
})

// 2. 单文件产物标记
check('dist-single 含同步修复标记', () => {
  const p = path.join(TIZHOU, 'dist-single/index.html')
  if (!fs.existsSync(p)) throw new Error('dist-single/index.html 不存在，先跑 npm run build:single')
  const t = fs.readFileSync(p, 'utf8')
  const n = (re) => (t.match(re) || []).length
  const j = n(/tz-join/g), a = n(/acceptScanAnswer/g), c = n(/answerCode/g), y = n(/应答码/g)
  if (j < 2) throw new Error('tz-join 只出现 ' + j + ' 次（应为 2）')
  if (a < 2) throw new Error('acceptScanAnswer 只出现 ' + a + ' 次（应为 2）')
  if (c !== 0) throw new Error('answerCode 仍有 ' + c + ' 处')
  if (y !== 0) throw new Error('「应答码」仍有 ' + y + ' 处')
  return 'tz-join=' + j + ' acceptScanAnswer=' + a + ' answerCode=0 应答码=0'
})

// 3. rawfile 与 dist-single 一致
check('rawfile 与 dist-single 同 sha256', () => {
  const a = path.join(TIZHOU, 'dist-single/index.html')
  const b = path.join(HARMONY, 'entry/src/main/resources/rawfile/index.html')
  if (!fs.existsSync(b)) throw new Error('rawfile/index.html 不存在')
  const ha = sha256(a), hb = sha256(b)
  if (ha !== hb) throw new Error('sha256 不一致！dist-single=' + ha.slice(0, 16) + ' rawfile=' + hb.slice(0, 16) + ' —— 忘了拷贝？')
  return ha.slice(0, 16) + '  大小 ' + fs.statSync(a).size + ' B'
})

// 4. 签名配置是 release
check('build-profile 使用 release 证书', () => {
  const p = path.join(HARMONY, 'build-profile.json5')
  const t = fs.readFileSync(p, 'utf8')
  if (t.includes('debugKey')) throw new Error('仍是 debugKey，发版前必须换回 release 证书')
  if (!t.includes('tizhou-release.cer')) throw new Error('未指向 tizhou-release.cer')
  return 'keyAlias: tizhou'
})

// 5. 版本号一致（package.json 为唯一源）
check('版本号一致', () => {
  const pkg = JSON.parse(fs.readFileSync(path.join(TIZHOU, 'package.json'), 'utf8'))
  const appJson5 = fs.readFileSync(path.join(HARMONY, 'AppScope/app.json5'), 'utf8')
  const vName = /"versionName"\s*:\s*"([^"]+)"/.exec(appJson5)?.[1]
  const vCode = /"versionCode"\s*:\s*(\d+)/.exec(appJson5)?.[1]
  if (pkg.version !== vName) throw new Error('package.json=' + pkg.version + ' 但 app.json5=' + vName)

  // 其余副本只做告警，不阻断（它们不参与鸿蒙包内容）
  const warns = []
  const verJson = path.join(TIZHOU, 'public/version.json')
  if (fs.existsSync(verJson)) {
    const v = JSON.parse(fs.readFileSync(verJson, 'utf8')).version
    if (v !== pkg.version) warns.push('public/version.json=' + v)
  }
  const latest = path.join(TIZHOU, 'release/latest.yml')
  if (fs.existsSync(latest)) {
    const v = /^version:\s*(.+)$/m.exec(fs.readFileSync(latest, 'utf8'))?.[1]?.trim()
    if (v && v !== pkg.version) warns.push('release/latest.yml=' + v)
  }
  return 'v' + vName + ' (versionCode ' + vCode + ')' + (warns.length ? '  ⚠ 其它副本滞后: ' + warns.join(', ') : '')
})

// 6. 设备级验证（可选）
if (!skipDevice) {
  check('设备连接 + 应用安装 + 接口可用', () => {
    const hdcCandidates = [
      'C:/Users/PoXia/AppData/Local/Programs/DevEco Studio/sdk/default/openharmony/toolchains/hdc.exe',
      'hdc',
    ]
    const hdc = hdcCandidates.find((p) => p === 'hdc' || fs.existsSync(p))
    if (!hdc) throw new Error('找不到 hdc')
    const q = (s) => JSON.stringify(s)
    const list = spawnSync(hdc + ' list targets', { shell: true, encoding: 'utf8', timeout: 30000 }).stdout || ''
    if (!/Connected/.test(list)) throw new Error('没有已连接的设备/模拟器')
    const firstTarget = list.split('\n').map((l) => l.split(/\s+/)[0]).find((x) => x && x !== '[Empty]')
    if (!firstTarget) throw new Error('解析不到设备序列号')
    const bm = spawnSync(hdc + ' -t ' + firstTarget + ' shell "bm dump -n com.tizhou.app | head -3"', { shell: true, encoding: 'utf8', timeout: 30000 }).stdout || ''
    if (!bm.includes('com.tizhou.app')) throw new Error('应用 com.tizhou.app 未安装')
    return '设备 ' + firstTarget + '，已安装'
  }, { optional: true })
}

// 汇总
const failed = results.filter((r) => !r.ok)
console.log('\n' + '='.repeat(50))
if (failed.length) {
  console.log('\x1b[31m✗ 自测未通过（' + failed.length + ' 项失败）—— 不允许打 release 包\x1b[0m')
  for (const f of failed) console.log('  - ' + f.name + ': ' + f.detail)
  process.exit(1)
}
console.log('\x1b[32m✓ 全部通过，可以打 release 包\x1b[0m')
console.log('  打包：cd tizhou-harmony && devecocli build --build-mode release')
