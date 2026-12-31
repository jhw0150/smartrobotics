// Mozilla의 공개 모델 목록에서 언어쌍마다 배포용 모델 하나씩을 골라 models.json을 만든다.
//   node make-manifest.cjs 출력파일
'use strict';
const BASE = 'https://storage.googleapis.com/moz-fx-translations-data--303e-prod-translations-data';
(async () => {
  const res = await fetch(`${BASE}/db/models.json`);
  if (!res.ok) throw new Error(`HTTP ${res.status}`);
  const all = await res.json();
  const out = { baseUrl: BASE, models: {} };
  for (const [pair, list] of Object.entries(all.models)) {
    const usable = list.filter((m) => /^Release/.test(m.releaseStatus || '') && m.files && m.files.model && m.files.lexicalShortlist);
    const m = usable.find((x) => x.releaseStatus === 'Release Desktop') || usable.find((x) => x.releaseStatus === 'Release') || usable[0];
    if (!m) continue;
    const files = {};
    for (const k of ['model', 'lexicalShortlist', 'vocab', 'srcVocab', 'trgVocab']) {
      if (m.files[k]) files[k] = { path: m.files[k].path, sha256: m.files[k].uncompressedHash };
    }
    out.models[pair] = { files };
  }
  for (const p of ['en-ko', 'ja-en', 'zh-en']) if (!out.models[p]) throw new Error(`${p} 모델이 목록에 없음`);
  require('fs').writeFileSync(process.argv[2], JSON.stringify(out));
  console.log(`번역 모델 ${Object.keys(out.models).length}쌍`);
})().catch((e) => { console.error(e); process.exit(1); });
