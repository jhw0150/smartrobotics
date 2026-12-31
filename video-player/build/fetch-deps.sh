#!/usr/bin/env bash
# 재생 엔진(mpv), 화면 조작부(uosc), 음성 인식(whisper.cpp)을 내려받아 dist/app 에 설치할 폴더를 만든다.
# 필요한 도구: gh(GH_TOKEN 설정), 7z. GitHub Actions의 Windows 러너에서 실행한다.
set -euo pipefail
cd "$(dirname "$0")/.."

MPV_REPO=shinchiro/mpv-winbuild-cmake
UOSC_REPO=tomasklaen/uosc
WHISPER_REPO=ggml-org/whisper.cpp

rm -rf dist
mkdir -p dist/dl dist/app

# 일반 x86-64용 mpv 빌드를 고른다 (v3 빌드는 구형 CPU에서 실행되지 않는다).
assets=$(gh release view --repo "$MPV_REPO" --json assets --jq '.assets[].name')
mpv_asset=$(echo "$assets" | grep -E '^mpv-x86_64-[0-9]{8}-git-[0-9a-f]+\.7z$' | head -1)
if [ -z "$mpv_asset" ]; then
  echo "mpv 빌드를 찾지 못했습니다. 릴리스 파일 목록:" >&2
  echo "$assets" >&2
  exit 1
fi
echo "mpv: $mpv_asset"
gh release download --repo "$MPV_REPO" --pattern "$mpv_asset" --dir dist/dl
gh release download --repo "$UOSC_REPO" --pattern 'uosc.zip' --dir dist/dl

7z x -y -bso0 -odist/mpv "dist/dl/$mpv_asset"
cp dist/mpv/mpv.exe dist/app/SmartVideoPlayer.exe
# 일부 그래픽 드라이버에서 필요한 셰이더 컴파일러
if [ -f dist/mpv/d3dcompiler_43.dll ]; then cp dist/mpv/d3dcompiler_43.dll dist/app/; fi

cp -r config/portable_config dist/app/
7z x -y -bso0 -odist/app/portable_config dist/dl/uosc.zip
test -f dist/app/portable_config/scripts/uosc/main.lua

# 음성 인식: CPU용 x64 빌드. 모델(약 150MB)은 처음 쓸 때 플레이어가 내려받는다.
# 최신 릴리스에 Windows 빌드가 아직 안 올라와 있을 수 있으므로, 빌드가 있는 가장 최근 릴리스를 고른다.
w_tag=
for tag in $(gh release list --repo "$WHISPER_REPO" --limit 15 --exclude-drafts --exclude-pre-releases --json tagName --jq '.[].tagName'); do
  if gh release view "$tag" --repo "$WHISPER_REPO" --json assets --jq '.assets[].name' | grep -qx 'whisper-bin-x64.zip'; then
    w_tag=$tag
    break
  fi
  echo "whisper.cpp $tag: Windows 빌드 없음, 이전 릴리스 확인"
done
if [ -z "$w_tag" ]; then
  echo "whisper.cpp Windows 빌드(whisper-bin-x64.zip)를 최근 릴리스에서 찾지 못했습니다." >&2
  exit 1
fi
echo "whisper.cpp: $w_tag"
gh release download "$w_tag" --repo "$WHISPER_REPO" --pattern 'whisper-bin-x64.zip' --dir dist/dl
7z x -y -bso0 -odist/whisper dist/dl/whisper-bin-x64.zip
cli=$(find dist/whisper -iname 'whisper-cli.exe' | head -1)
test -n "$cli"
mkdir -p dist/app/whisper
cp "$cli" dist/app/whisper/
cp "$(dirname "$cli")"/*.dll dist/app/whisper/
ls -la dist/app/whisper

# 오프라인 번역: Node.js 실행기 + Firefox의 번역 엔진(Bergamot) + 영어→한국어 모델
NODE_BASE=https://nodejs.org/dist/latest-v22.x
BERGAMOT=0.4.9
mkdir -p dist/app/translator dist/bergamot
curl -fsS --retry 5 --retry-all-errors "$NODE_BASE/SHASUMS256.txt" -o dist/dl/SHASUMS256.txt
curl -fsS --retry 5 --retry-all-errors "$NODE_BASE/win-x64/node.exe" -o dist/app/translator/node.exe
want=$(awk '$2 == "win-x64/node.exe" { print $1 }' dist/dl/SHASUMS256.txt)
got=$(sha256sum dist/app/translator/node.exe | cut -d' ' -f1)
if [ -z "$want" ] || [ "$want" != "$got" ]; then echo "node.exe 확인값이 다릅니다" >&2; exit 1; fi
curl -fsS --retry 5 --retry-all-errors "https://registry.npmjs.org/@browsermt/bergamot-translator/-/bergamot-translator-$BERGAMOT.tgz" -o dist/dl/bergamot.tgz
tar -xzf dist/dl/bergamot.tgz -C dist/bergamot
cp dist/bergamot/package/worker/bergamot-translator-worker.{js,wasm} dist/app/translator/
cp translator/server.cjs dist/app/translator/
node translator/make-manifest.cjs dist/app/translator/models.json
node dist/app/translator/server.cjs --fetch en-ko
test -s dist/app/translator/models/en-ko/model
ls -la dist/app/translator dist/app/translator/models/en-ko

printf '%s\nwhisper.cpp %s\nbergamot-translator '"$BERGAMOT"'\n' "$mpv_asset" "$w_tag" > dist/app/portable_config/engine-version.txt
ls -la dist/app dist/app/portable_config
