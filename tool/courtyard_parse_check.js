#!/usr/bin/env node
/* 庭院 v2 低模真实性探针：从 viewer.js 抽出 parseOBJ 实跑 11 份 models_ext.js 条目。
 *
 * 为什么不用 Dart 侧的解析器：交付要的是「viewer 真能吃的 OBJ」，Dart 通过不代表
 * JS 侧同一份文本能分组/索引正确（vt/斜杠引用是新增路径）。
 *
 * 用法：node tool/courtyard_parse_check.js
 * 退出码 0 = 11 份全过；1 = 有失败（逐条打印原因）。
 */
const fs = require('fs');
const path = require('path');

const root = path.dirname(__dirname);
const js = fs.readFileSync(path.join(root, 'assets/web/viewer.js'), 'utf8');

// 抽 parseOBJ：从 "function parseOBJ(" 起按大括号配平截取
function extractFn(src, name) {
  const i = src.indexOf('function ' + name + '(');
  if (i < 0) throw new Error('viewer.js 里找不到 ' + name);
  let depth = 0, started = false;
  for (let k = i; k < src.length; k++) {
    const c = src[k];
    if (c === '{') { depth++; started = true; }
    else if (c === '}') {
      depth--;
      if (started && depth === 0) return src.slice(i, k + 1);
    }
  }
  throw new Error(name + ' 大括号不配平');
}

const fnText = extractFn(js, 'parseOBJ');
const parseOBJ = new Function('return (' + fnText + ')')();

const extText = fs.readFileSync(path.join(root, 'assets/web/models_ext.js'), 'utf8');
const start = extText.indexOf('{', extText.indexOf('window.JJ_EXT_MODELS'));
const ext = JSON.parse(extText.slice(start, extText.lastIndexOf('}') + 1));

const IDS = ['m_garden_pool', 'm_garden_lawn', 'm_garden_path',
             'm_garden_umbrella', 'm_garden_flowerbed', 'm_garden_tree',
             // v0.2.2：灌木球 / 多球造型 / 枫树（球冠 UV 贴图）
             'm_courtyard_shrubball', 'm_courtyard_multiball', 'm_courtyard_maple',
             // v0.2.3：水墙喷泉 / 罗马弧形石盆（water/wall/basin/pockmark 多 role UV）
             'm_courtyard_fountainwall', 'm_courtyard_romanbasin',
             // v0.2.4：红枫盆景（纯色块，0 vt；面数放宽的特别件）
             'm_courtyard_momiji'];
// 每件的贴图 role 集合：这些 role 必须**每个面**都有 uv（viewer 的 groupHasUv 是全组与），
// 其余 role 一律不许带 uv（否则贴图会串到色块面）。
const TEX_ROLES = {
  m_garden_lawn: ['slab'], m_garden_flowerbed: ['bed'],
  m_garden_tree: ['crown'], m_courtyard_shrubball: ['crown'],
  m_courtyard_multiball: ['crown'], m_courtyard_maple: ['crown'],
  m_courtyard_fountainwall: ['wall', 'basin', 'water'],
  m_courtyard_romanbasin: ['wall', 'basin', 'pockmark', 'water'],
};

let fail = 0;
for (const id of IDS) {
  const e = ext[id];
  if (!e) { console.log('FAIL ' + id + ': models_ext.js 缺条目'); fail++; continue; }
  const r = parseOBJ(e.o);
  const problems = [];
  if (!r.verts.length) problems.push('无顶点');
  if (!r.mats.length) problems.push('无材质组');
  let tris = 0;
  for (const m of r.mats) {
    const g = r.groups[m] || [];
    if (g.length % 3) problems.push(m + ' 面索引数不是 3 的倍数');
    tris += g.length / 3;
    for (const vi of g) {
      if (!r.verts[vi - 1]) { problems.push(m + ' 越界顶点 ' + vi); break; }
    }
    const hasUv = r.groupHasUv[m];
    const uv = r.groupUv[m] || [];
    if (hasUv && uv.length !== g.length * 2) {
      problems.push(m + ' uv 数与顶点数不齐 (' + uv.length + ' vs ' + g.length * 2 + ')');
    }
    const tex = TEX_ROLES[id] || [];
    if (tex.indexOf(m) >= 0 && !hasUv) problems.push(m + ' 是贴图 role 但无 uv');
    if (tex.indexOf(m) < 0 && hasUv) problems.push(m + ' 非贴图 role 不该有 uv');
  }
  // bbox vs 声明尺寸（±5mm）
  let mn = [1e9, 1e9, 1e9], mx = [-1e9, -1e9, -1e9];
  for (const v of r.verts) {
    for (let a = 0; a < 3; a++) { mn[a] = Math.min(mn[a], v[a]); mx[a] = Math.max(mx[a], v[a]); }
  }
  const dims = [mx[0] - mn[0], mx[1] - mn[1], mx[2] - mn[2]];
  const want = [e.w, e.h, e.d]; // viewer 里 OBJ y 轴竖直
  for (let a = 0; a < 3; a++) {
    if (Math.abs(dims[a] - want[a]) * 1000 > 5) {
      problems.push(['w', 'h', 'd'][a] + ' bbox ' + (dims[a] * 1000).toFixed(1) +
                    'mm ≠ ' + (want[a] * 1000).toFixed(0) + 'mm');
    }
  }
  if (problems.length) { fail++; console.log('FAIL ' + id + ': ' + problems.join('; ')); }
  else {
    console.log('PASS ' + id + ' verts=' + r.verts.length + ' tris=' + tris +
                ' mats=' + r.mats.length + ' uv_roles=' +
                r.mats.filter((m) => r.groupHasUv[m]).join(',') +
                ' bbox=' + dims.map((d) => (d * 1000).toFixed(0) + 'mm').join('x'));
  }
}
console.log(fail ? ('FAILED ' + fail + '/' + IDS.length) : ('ALL PASS ' + IDS.length + '/' + IDS.length));
process.exit(fail ? 1 : 0);
