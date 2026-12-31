#!/usr/bin/env bash
# 설치할 폴더(dist/app)가 실제 Windows에서 동작하는지 확인한다.
#  1) 설정 파일과 uosc 스크립트가 오류 없이 읽히는지
#  2) 여러 코덱의 시험 영상을 만들어 끝까지 재생되는지
set -uo pipefail
cd "$(dirname "$0")/.."

MPV=dist/mpv/mpv.com          # 콘솔 출력이 되는 실행 파일 (엔진은 dist/app 것과 같다)
# 멈춘 경우에도 시험이 끝나도록 실행마다 제한 시간을 둔다 (종료 코드 124 = 시간 초과).
run() { timeout -k 5 "$1" "$MPV" "${@:2}" < /dev/null; }
# 시험 중 생기는 파일(음성 인식 모델, 이어보기 기록 등)이 설치 파일에 섞이지 않도록 복사본으로 시험한다.
# 사용자 이름이 한글인 PC와 같은 조건이 되도록 폴더 이름에 한글과 빈칸을 넣는다.
rm -rf "dist/한글 시험"
cp -r dist/app "dist/한글 시험"
CONF="dist/한글 시험/portable_config"
OUT=dist/smoke
mkdir -p "$OUT"
fail=0

# 화면과 소리 장치가 없는 러너에서도 돌도록 출력만 끈다. 디코딩은 실제로 수행된다.
# uosc의 autoload는 재생이 끝나도 창을 열어 두므로(keep-open) 시험에서는 끈다.
HEADLESS=(--vo=null --ao=null --force-window=no --idle=no --keep-open=no --save-position-on-quit=no --hwdec=no
  --script-opts=uosc-autoload=no)

echo "== 1. 설정과 스크립트 읽기"
run 60 --config-dir="$CONF" "${HEADLESS[@]}" --log-file="$OUT/config.log" --msg-level=all=warn \
  "av://lavfi:testsrc=duration=1:size=320x240:rate=30" > "$OUT/config.out" 2>&1
code=$?
cat "$OUT/config.out"
if [ $code -ne 0 ]; then echo "FAIL: 종료 코드 $code"; fail=1; echo "--- 로그 끝부분"; tail -40 "$OUT/config.log"; fi
if grep -Ei 'error|unknown option|could not|failed|invalid' "$OUT/config.out"; then
  echo "FAIL: 설정 또는 스크립트 경고/오류"; fail=1
fi
if ! grep -q 'uosc' "$OUT/config.log"; then echo "FAIL: uosc 스크립트가 로드되지 않음"; fail=1; fi

echo "== 2. 코덱별 재생"
SRC="av://lavfi:testsrc=duration=2:size=320x240:rate=30[out0];sine=frequency=440:duration=2[out1]"
# 이름 | 영상 인코더 | 음성 인코더
cases=(
  "hevc_ac3.mkv|libx265|ac3"
  "h264_aac.mp4|libx264|aac"
  "mpeg4_mp3.avi|mpeg4|libmp3lame"
  "wmv2_wma.wmv|wmv2|wmav2"
  "vp9_opus.webm|libvpx-vp9|libopus"
  "mpeg2_mp2.mpg|mpeg2video|mp2"
  "av1_flac.mkv|libsvtav1|flac"
)
# 서로 독립적이므로 동시에 돌리고, 결과는 순서대로 모아서 보여 준다.
play_case() {
  local name vc ac f code
  IFS='|' read -r name vc ac <<< "$1"
  f="$OUT/$name"
  echo "-- $name"
  if ! run 90 --no-config "$SRC" --o="$f" --ovc="$vc" --oac="$ac" --msg-level=all=error > "$OUT/$name.enc" 2>&1 || [ ! -s "$f" ]; then
    echo "SKIP $name (시험 영상을 만들지 못함)"; sed 's/^/    /' "$OUT/$name.enc" | head -5
    return 0
  fi
  run 60 --config-dir="$CONF" "${HEADLESS[@]}" --msg-level=all=warn "$f" > "$OUT/$name.play" 2>&1
  code=$?
  if [ $code -ne 0 ] || grep -Ei 'error|failed|could not' "$OUT/$name.play" > /dev/null; then
    echo "FAIL $name (종료 코드 $code)"; sed 's/^/    /' "$OUT/$name.play" | head -10
  else
    echo "OK   $name"
  fi
}
for i in "${!cases[@]}"; do play_case "${cases[$i]}" > "$OUT/case-$i.res" 2>&1 & done
wait
for i in "${!cases[@]}"; do
  cat "$OUT/case-$i.res"
  if ! grep -Eq '^(OK|SKIP)' "$OUT/case-$i.res"; then fail=1; fi
done

echo "== 3. CP949 한글 자막"
printf '1\n00:00:00,000 --> 00:00:02,000\n\xc7\xd1\xb1\xdb \xc0\xda\xb8\xb7\n' > "$OUT/h264_aac.srt"
run 60 --config-dir="$CONF" "${HEADLESS[@]}" --msg-level=all=warn,cplayer=info "$OUT/h264_aac.mp4" > "$OUT/sub.play" 2>&1
code=$?
cat "$OUT/sub.play"
if [ $code -ne 0 ] || grep -Ei 'error|failed|invalid' "$OUT/sub.play" > /dev/null; then echo "FAIL 자막 (종료 코드 $code)"; fail=1
elif ! grep -Eq 'Subs.*external' "$OUT/sub.play"; then echo "FAIL 자막 파일이 로드되지 않음"; fail=1
else echo "OK   자막 파일 자동 로드"; fi

# 번역 결과 판정: Lua 오류는 실패, 번역 서버 거절(데이터센터 IP 차단 등)은 경고로만 본다.
judge_translation() {
  local log=$1 what=$2
  if grep -Eq 'stack traceback|Lua error|\[translate\].*attempt to' "$log"; then
    echo "FAIL $what: 스크립트 오류"; sed 's/^/    /' "$log" | head -20; fail=1
  elif grep '번역: ' "$log" | sed 's/.*=> //' | LC_ALL=C grep -q $'[\xea-\xed][\x80-\xbf][\x80-\xbf]'; then # 한글이 들어 있는지
    echo "OK   $what"; grep '번역: ' "$log" | head -3 | sed 's/^/    /'
  else
    echo "FAIL $what: 번역이 실행되지 않음"; sed 's/^/    /' "$log" | head -20; fail=1
  fi
}

echo "== 4. 자막 실시간 번역"
"$MPV" --no-config "av://lavfi:testsrc=duration=6:size=320x240:rate=30[out0];sine=duration=6[out1]" \
  --o="$OUT/trans.mp4" --ovc=libx264 --oac=aac --msg-level=all=error > /dev/null 2>&1
printf '1\n00:00:00,300 --> 00:00:02,500\nGood morning, how are you today?\n\n2\n00:00:03,000 --> 00:00:05,500\nThe weather is very nice.\n' > "$OUT/trans.srt"
printf '1\n00:00:00,300 --> 00:00:05,500\n今日はとてもいい天気ですね。\n' > "$OUT/japanese.srt"
# 일본어 자료는 처음 쓸 때 내려받으므로 그동안 반복 재생한다.
sub_translation() {
  run 90 --config-dir="$CONF" "${HEADLESS[@]}" --script-opts-append=translate-autostart=yes --loop-file=4 \
    --sub-auto=no --sub-file="$OUT/$1" --msg-level=all=warn,translate=info "$OUT/trans.mp4" > "$OUT/trans-$1.play" 2>&1
}
sub_translation trans.srt &
sub_translation japanese.srt &
wait
judge_translation "$OUT/trans-trans.srt.play" "영어 자막 번역"
judge_translation "$OUT/trans-japanese.srt.play" "일본어 자막 번역"

echo "== 5. 음성 인식 + 번역"
if command -v powershell > /dev/null; then
  # Windows 내장 음성 합성으로 영어 음성을 만든다.
  powershell -NoProfile -Command "Add-Type -AssemblyName System.Speech; \$s = New-Object System.Speech.Synthesis.SpeechSynthesizer; \$s.Rate = -1; \$s.SetOutputToWaveFile('$OUT/speech.wav'); \$s.Speak('Good morning everyone. Today the weather is very nice, so we will go to the park.'); \$s.Dispose()" > "$OUT/tts.out" 2>&1
fi
if [ -s "$OUT/speech.wav" ]; then
  # 멈춘 상태로 열어 두고, 끝까지 인식하면 스스로 닫히게 한다. 처음에는 모델(약 150MB)을 내려받는다.
  run 180 --config-dir="$CONF" "${HEADLESS[@]}" --pause --sub-auto=no \
    --script-opts-append=translate-autostart=yes --script-opts-append=translate-quit_when_idle=yes \
    --msg-level=all=warn,translate=info "$OUT/speech.wav" > "$OUT/trans-speech.play" 2>&1
  code=$?
  grep -E '^\[translate\]' "$OUT/trans-speech.play" | head -12 | sed 's/^/    /'
  if [ $code -ne 0 ]; then
    echo "FAIL 음성 인식: 종료 코드 $code"; tail -20 "$OUT/trans-speech.play" | sed 's/^/    /'; fail=1
  elif ! grep -q '인식: ' "$OUT/trans-speech.play"; then
    echo "FAIL 음성 인식: 인식된 문장이 없음"; fail=1
  elif [ "$(grep -c '모델 내려받기' "$OUT/trans-speech.play")" -gt 1 ]; then
    echo "FAIL 음성 인식: 모델을 두 번 내려받음"; fail=1
  elif ! grep -iq 'weather' "$OUT/trans-speech.play"; then
    echo "FAIL 음성 인식: 내용이 맞지 않음 ('weather'가 없음)"; fail=1
  else
    echo "OK   음성 인식"
    judge_translation "$OUT/trans-speech.play" "음성 번역"
  fi
else
  echo "SKIP 음성 인식 (음성 합성을 쓸 수 없음)"; cat "$OUT/tts.out" 2>/dev/null | head -5
fi

echo "== 6. 영상 보정"
# 한글과 빈칸이 있는 폴더에서, 실제 그리기(D3D11 소프트웨어 렌더러)로 필터가 컴파일되는지와
# 고른 값이 다음 실행에 유지되는지 확인한다.
KDIR="$OUT/한글 사용자"
mkdir -p "$KDIR"
cp -r config/portable_config "$KDIR/conf"
cat > "$OUT/enhance-drive.lua" <<'EOF'
local function report(tag)
    mp.msg.info(('%s shaders=%s deband=%s scale=%s gamma=%s vo=%s'):format(tag, mp.get_property('glsl-shaders') or '',
        mp.get_property('deband'), mp.get_property('scale'), mp.get_property('gamma'), tostring(mp.get_property('current-vo'))))
end
local first = mp.get_opt('enhance_drive') == 'first'
mp.add_timeout(2, function()
    if first then mp.command('script-message-to enhance preset lowq') end
end)
mp.add_timeout(5, function() report(first and '적용' or '복원'); mp.command('quit') end)
EOF
draw() {
  timeout -k 5 60 "$MPV" --config-dir="$KDIR/conf" --vo=gpu-next --gpu-api=d3d11 --d3d11-warp=yes --ao=null --hwdec=no \
    --loop-file=inf --sub-auto=no --save-position-on-quit=no --script="$OUT/enhance-drive.lua" --script-opts=enhance_drive="$1" \
    --msg-level=all=warn,enhance_drive=info,enhance=v "$OUT/h264_aac.mp4" < /dev/null > "$OUT/enhance-$1.play" 2>&1
}
draw first; draw second
cat "$OUT/enhance-first.play" "$OUT/enhance-second.play" | cut -c1-300
ls -la "$KDIR/conf" | grep -i json
echo "저장된 값: $(cat "$KDIR/conf/enhance.json" 2>/dev/null)"
if ! grep -q 'vo=gpu-next' "$OUT/enhance-first.play"; then
  echo "FAIL 영상 보정: 화면을 그리지 못함"; fail=1
elif grep -Eiq 'stack traceback|shader|compil|error' <(grep -v 'shaders=' "$OUT/enhance-first.play" "$OUT/enhance-second.play"); then
  echo "FAIL 영상 보정: 필터 또는 스크립트 오류"; fail=1
elif ! grep -q '적용 .*denoise-2.*sharpen-2.*deband=yes' "$OUT/enhance-first.play"; then
  echo "FAIL 영상 보정: 적용되지 않음"; fail=1
elif ! grep -q '복원 .*denoise-2.*sharpen-2.*deband=yes' "$OUT/enhance-second.play"; then
  echo "FAIL 영상 보정: 다음 실행에 유지되지 않음"; fail=1
else
  echo "OK   영상 보정 적용, 저장, 복원 (한글 폴더)"
fi

if command -v tasklist > /dev/null; then
  echo "== 7. 플레이어가 닫힌 뒤 번역 엔진도 끝나는지"
  sleep 4
  left=$(powershell -NoProfile -Command "@(Get-CimInstance Win32_Process -Filter \"Name='node.exe'\" | Where-Object { \$_.CommandLine -like '*server.cjs*' }).Count" | tr -d '\r')
  if [ "$left" = 0 ]; then echo "OK   남은 번역 엔진 없음"; else echo "FAIL 번역 엔진이 $left개 남아 있음"; fail=1; fi
fi

exit $fail
