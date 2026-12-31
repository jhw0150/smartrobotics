// 오프라인 번역 서버
// Firefox에 쓰이는 번역 엔진(Bergamot)과 공개 모델로 이 PC 안에서 번역한다. 문장은 밖으로 나가지 않는다.
// translate.lua가 실행하고, 플레이어가 닫히면 함께 끝난다.
//   node server.cjs --port N --token T --parent PID --models 폴더   서버 실행
//   node server.cjs --get 주소 파일                                 파일 하나 내려받기 (음성 인식 모델)
//   node server.cjs --exec 폴더 프로그램 인자...                     폴더 안에서 상대 경로로 프로그램 실행
//   node server.cjs --fetch en-ko                                   번역 자료를 models/ 에 내려받기 (빌드용)
'use strict';
const fs = require('fs');
const path = require('path');
const http = require('http');
const zlib = require('zlib');
const crypto = require('crypto');

const arg = (name) => { const i = process.argv.indexOf('--' + name); return i > 0 ? process.argv[i + 1] : undefined; };
const BUNDLED = path.join(__dirname, 'models');
const USER = arg('models') || BUNDLED;
const manifest = JSON.parse(fs.readFileSync(path.join(__dirname, 'models.json'), 'utf8'));

// ---------- 번역 자료 ----------
const downloads = new Map(); // 'ja-en' → { got, total, error }

function installedDir(pair) {
  return [BUNDLED, USER].map((d) => path.join(d, pair)).find((d) => fs.existsSync(path.join(d, 'model'))) || null;
}

async function download(pair, root) {
  const entry = manifest.models[pair];
  const st = { got: 0, total: 0, error: null };
  downloads.set(pair, st);
  const dir = path.join(root, pair);
  const tmp = `${dir}.part-${process.pid}`;
  try {
    fs.rmSync(tmp, { recursive: true, force: true });
    fs.mkdirSync(tmp, { recursive: true });
    for (const [name, f] of Object.entries(entry.files)) {
      const res = await fetch(`${manifest.baseUrl}/${f.path}`);
      if (!res.ok) throw new Error(`HTTP ${res.status}`);
      if (name === 'model') st.total = Number(res.headers.get('content-length')) || 0;
      const chunks = [];
      for await (const c of res.body) { chunks.push(c); if (name === 'model') st.got += c.length; }
      const data = zlib.gunzipSync(Buffer.concat(chunks));
      if (f.sha256 && crypto.createHash('sha256').update(data).digest('hex') !== f.sha256) throw new Error('받은 파일이 손상됨');
      fs.writeFileSync(path.join(tmp, name), data);
    }
    fs.rmSync(dir, { recursive: true, force: true });
    fs.renameSync(tmp, dir);
    downloads.delete(pair);
  } catch (e) {
    fs.rmSync(tmp, { recursive: true, force: true });
    st.error = String((e.cause && e.cause.code) || e.message || e);
  }
}

// ---------- 번역 엔진 ----------
const GEMM = {
  int8_prepare_a: 'int8PrepareAFallback',
  int8_prepare_b: 'int8PrepareBFallback',
  int8_prepare_b_from_transposed: 'int8PrepareBFromTransposedFallback',
  int8_prepare_b_from_quantized_transposed: 'int8PrepareBFromQuantizedTransposedFallback',
  int8_prepare_bias: 'int8PrepareBiasFallback',
  int8_multiply_and_add_bias: 'int8MultiplyAndAddBiasFallback',
  int8_select_columns_of_b: 'int8SelectColumnsOfBFallback',
};
const CONFIG = `beam-size: 1
normalize: 1.0
word-penalty: 0
cpu-threads: 0
gemm-precision: int8shiftAlphaAll
skip-cost: true
alignment: soft
quiet: true
quiet-translation: true
max-length-break: 128
mini-batch-words: 1024
workspace: 32
max-length-factor: 2.0
`;

let engine = null; // { M, service }
const loaded = new Map();

function startEngine() {
  return new Promise((resolve, reject) => {
    const glue = path.join(__dirname, 'bergamot-translator-worker');
    const Module = {
      print() {}, printErr() {}, onAbort: (why) => reject(new Error(String(why))),
      instantiateWasm(info, accept) {
        let inst;
        const gemm = {};
        for (const [k, name] of Object.entries(GEMM)) gemm[k] = (...a) => inst.exports[name](...a);
        inst = new WebAssembly.Instance(new WebAssembly.Module(fs.readFileSync(glue + '.wasm')), { ...info, wasm_gemm: gemm });
        accept(inst);
        return inst.exports;
      },
      onRuntimeInitialized() {
        engine = { M: Module, service: new Module.BlockingService({ cacheSize: 0 }) };
        resolve();
      },
    };
    new Function('Module', 'require', '__dirname', fs.readFileSync(glue + '.js', 'utf8'))(Module, require, __dirname);
  });
}

function getModel(pair) {
  if (loaded.has(pair)) return loaded.get(pair);
  const { M } = engine;
  const dir = installedDir(pair);
  const mem = (name, align) => {
    const data = fs.readFileSync(path.join(dir, name));
    const m = new M.AlignedMemory(data.length, align);
    m.getByteArrayView().set(data);
    return m;
  };
  const vocabs = new M.AlignedMemoryList();
  for (const v of ['vocab', 'srcVocab', 'trgVocab']) if (fs.existsSync(path.join(dir, v))) vocabs.push_back(mem(v, 64));
  const model = new M.TranslationModel(CONFIG, mem('model', 256), mem('lexicalShortlist', 64), vocabs, null);
  loaded.set(pair, model);
  return model;
}

function translate(pairs, texts) {
  const { M, service } = engine;
  const input = new M.VectorString();
  const opts = new M.VectorResponseOptions();
  for (const t of texts) { input.push_back(t); opts.push_back({ qualityScores: false, alignment: false, html: false }); }
  // 지금 쓰지 않는 언어는 내려서 메모리가 쌓이지 않게 한다.
  for (const [p, m] of loaded) if (!pairs.includes(p) && p !== 'en-ko') { m.delete(); loaded.delete(p); }
  const models = pairs.map(getModel);
  const res = models.length > 1 ? service.translateViaPivoting(...models, input, opts) : service.translate(models[0], input, opts);
  const out = texts.map((_, i) => res.get(i).getTranslatedText().trim());
  input.delete(); opts.delete(); res.delete();
  return out;
}

// ---------- 언어 알아내기 ----------
const ISO3 = { eng: 'en', jpn: 'ja', chi: 'zh', zho: 'zh', kor: 'ko', spa: 'es', fre: 'fr', fra: 'fr', ger: 'de', deu: 'de',
  rus: 'ru', ita: 'it', por: 'pt', dut: 'nl', nld: 'nl', pol: 'pl', tur: 'tr', vie: 'vi', ind: 'id', tha: 'th', ara: 'ar',
  ukr: 'uk', swe: 'sv', dan: 'da', fin: 'fi', nor: 'nb', nob: 'nb', no: 'nb', cze: 'cs', ces: 'cs', hun: 'hu', gre: 'el',
  ell: 'el', heb: 'he', hin: 'hi', rum: 'ro', ron: 'ro', bul: 'bg' };
const SCRIPTS = [[/\p{Script=Cyrillic}/u, 'ru', ['ru', 'uk', 'bg', 'sr', 'be', 'mk']], [/\p{Script=Arabic}/u, 'ar', ['ar', 'fa', 'ur']],
  [/\p{Script=Thai}/u, 'th', []], [/\p{Script=Greek}/u, 'el', []], [/\p{Script=Hebrew}/u, 'he', []],
  [/\p{Script=Devanagari}/u, 'hi', ['hi', 'mr']]];
const NOT_LATIN = new Set(['ja', 'zh', 'zh_hant', 'ko', 'th', 'el', 'he', ...SCRIPTS.flatMap((s) => s[2])]);
const HANT = /[這個們來時說對會為國學開關問還沒過嗎讓從後點麼樣聽見話愛給誰錢]/;
const WORDS = {
  en: 'the you and is to of it that what in we are this for have not do be my your with he she was',
  es: 'que de no la el es y en lo un por qué me una te los se con para mi está si bien pero yo eso las su tu al',
  fr: 'je de est pas le vous la tu que un il et à ne les en ce une on pour des moi qui nous dans elle du mais c’est',
  de: 'ich sie das ist du nicht die und es der wir zu ein er in mir mit was wie den mich auf dass so hier eine wenn',
  it: 'non che di è la il un per una mi sono ho lo ma ti si con cosa le ha da se no come io ci questo bene hai',
  pt: 'que não o de a é você e eu um se para me uma está com do por te os bem em ele isso mas da as no sim',
};
for (const k in WORDS) WORDS[k] = new Set(WORDS[k].split(' '));
let score = {}; // 짧은 자막 한 줄로는 알기 어려우므로 파일이 바뀔 때까지 점수를 모은다
let scoreKey = null;

function detect(text, hint) {
  const letters = (text.match(/\p{L}/gu) || []).length;
  if (!letters) return null;
  if ((text.match(/\p{Script=Hangul}/gu) || []).length > letters * 0.3) return 'ko';
  if (/[\p{Script=Hiragana}\p{Script=Katakana}]/u.test(text)) return 'ja';
  if (/\p{Script=Han}/u.test(text)) return hint === 'ja' ? 'ja' : HANT.test(text) ? 'zh_hant' : 'zh';
  for (const [re, lang, family] of SCRIPTS) if (re.test(text)) return family.includes(hint) ? hint : lang;
  if (hint && !NOT_LATIN.has(hint)) return hint;
  for (const w of text.toLowerCase().match(/[\p{L}’]+/gu) || []) {
    for (const k in WORDS) if (WORDS[k].has(w)) score[k] = (score[k] || 0) + 1;
  }
  const best = Object.entries(score).sort((a, b) => b[1] - a[1])[0];
  // 다른 언어로 보려면 영어보다 확실히 앞서야 한다.
  return best && best[1] >= 3 && best[1] > 1.5 * (score.en || 0) ? best[0] : 'en';
}

function route(src, tgt) {
  for (const r of [[`${src}-${tgt}`], [`${src}-en`, `en-${tgt}`]]) if (r.every((p) => manifest.models[p])) return r;
  return null;
}

// ---------- 요청 처리 ----------
function handle({ lines, lang, target, file }) {
  let hint = (lang || '').toLowerCase().split('-')[0];
  hint = ISO3[hint] || hint;
  if (hint === 'auto' || hint === 'und') hint = '';
  if (file !== scoreKey) { scoreKey = file; score = {}; }
  const groups = new Map();
  const out = lines.slice();
  lines.forEach((t, i) => {
    const src = detect(t, hint);
    if (!src || src === target) return;
    if (!groups.has(src)) groups.set(src, []);
    groups.get(src).push(i);
  });
  for (const [src, idx] of groups) {
    const pairs = route(src, target);
    if (!pairs) return { error: `아직 지원하지 않는 언어입니다 (${src})` };
    for (const p of pairs) {
      if (installedDir(p)) continue;
      const st = downloads.get(p);
      if (st && st.error) { downloads.delete(p); return { error: '번역 자료를 내려받지 못했습니다', detail: st.error }; }
      if (!st) download(p, USER);
      const pct = st && st.total ? ` ${Math.floor((100 * st.got) / st.total)}%` : '';
      return { wait: `번역 자료를 내려받는 중입니다 (처음 한 번만, ${p})${pct}` };
    }
    translate(pairs, idx.map((i) => lines[i])).forEach((t, k) => { out[idx[k]] = t || lines[idx[k]]; });
  }
  return { lines: out };
}

async function serve() {
  const token = arg('token');
  const parent = Number(arg('parent'));
  const server = http.createServer((req, res) => {
    const chunks = [];
    req.on('data', (c) => chunks.push(c));
    req.on('end', () => {
      let body;
      if (req.method !== 'POST' || req.headers['x-token'] !== token) { res.statusCode = 403; return res.end(); }
      try { body = JSON.parse(decodeURIComponent(Buffer.concat(chunks).toString('utf8'))); }
      catch (e) { res.statusCode = 400; return res.end(JSON.stringify({ error: '번역 요청을 읽지 못했습니다', detail: String(e) })); }
      try { body = handle(body); }
      catch (e) {
        // 엔진은 한 번 멈추면 되살릴 수 없으므로 끝낸다. 플레이어가 새로 실행해서 다시 시도한다.
        console.error(String((e && e.stack) || e));
        process.exit(5);
      }
      res.setHeader('content-type', 'application/json');
      res.end(JSON.stringify(body));
    });
  });
  server.on('error', (e) => { console.error(String(e)); process.exit(e.code === 'EADDRINUSE' || e.code === 'EACCES' ? 9 : 1); });
  await startEngine();
  if (installedDir('en-ko')) translate(['en-ko'], ['Hello.']); // 첫 자막이 늦지 않게 미리 준비한다
  server.listen(Number(arg('port')), '127.0.0.1');
  // 플레이어가 비정상 종료되어도 혼자 남지 않게 한다.
  if (parent) setInterval(() => { try { process.kill(parent, 0); } catch (e) { if (e.code === 'ESRCH') process.exit(0); } }, 3000);
}

async function get(url, dest) {
  const part = `${dest}.part-${process.pid}`;
  fs.mkdirSync(path.dirname(dest), { recursive: true });
  try {
    const res = await fetch(url);
    if (!res.ok) throw new Error(`HTTP ${res.status}`);
    const size = Number(res.headers.get('content-length')) || 0;
    await require('stream/promises').pipeline(res.body, fs.createWriteStream(part));
    if (size && !res.headers.get('content-encoding') && fs.statSync(part).size !== size) throw new Error('받다가 끊김');
    fs.renameSync(part, dest);
  } catch (e) {
    fs.rmSync(part, { force: true });
    throw e;
  }
}

function exec(cwd, exe, ...args) {
  cwd = path.resolve(cwd);
  const short = (a) => (path.isAbsolute(a) && path.resolve(a).startsWith(cwd + path.sep) ? path.relative(cwd, a) : a);
  const r = require('child_process').spawnSync(path.resolve(exe), args.map(short), { cwd, stdio: ['ignore', 'inherit', 'inherit'], windowsHide: true });
  if (r.error) console.error(String(r.error));
  process.exit(r.status === null ? 1 : r.status);
}

if (process.argv[2] === '--get') {
  get(process.argv[3], process.argv[4]).catch((e) => { console.error(String((e.cause && e.cause.code) || e)); process.exit(1); });
} else if (process.argv[2] === '--exec') {
  exec(...process.argv.slice(3));
} else if (arg('fetch')) {
  const pair = arg('fetch');
  download(pair, BUNDLED).then(() => {
    const st = downloads.get(pair);
    if (st) { console.error(`${pair}: ${st.error}`); process.exit(1); }
    console.log(`${pair}: 준비 완료`);
  });
} else {
  serve().catch((e) => { console.error(e); process.exit(1); });
}
