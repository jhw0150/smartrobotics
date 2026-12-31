-- 실시간 번역
-- 자막이 켜져 있으면 자막을, 없으면 영상 속 말소리를 인식(whisper.cpp)해서 번역한 자막을 띄운다.
-- T 키로 켜고 끈다. 설정은 script-opts/translate.conf.
local mp = require 'mp'
local msg = require 'mp.msg'
local utils = require 'mp.utils'
local options = require 'mp.options'

local o = {
    target_lang = 'ko',      -- 번역할 언어
    source_lang = 'auto',    -- 원래 언어 (auto = 자동 감지)
    mode = 'auto',           -- auto: 자막이 있으면 자막, 없으면 음성 / subs / speech
    autostart = false,       -- 파일을 열 때 번역을 바로 켤지
    show_original = true,    -- 번역 위에 원문을 작게 함께 보일지
    font_size = 44,
    -- 음성 인식
    model = 'base',          -- tiny / base / small / medium (클수록 정확하지만 느림)
    model_url = 'https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-%s.bin',
    chunk = 30,              -- 한 번에 인식할 길이(초)
    lookahead = 60,          -- 재생 위치보다 얼마나 앞까지 미리 인식할지(초)
    threads = 0,             -- 음성 인식에 쓸 CPU 스레드 (0 = 코어의 절반)
    -- 실행 파일 위치 (설치 폴더 기준)
    curl = 'curl',
    node = '~~home/../translator/node.exe',
    translator = '~~home/../translator/server.cjs',
    whisper = '~~home/../whisper/whisper-cli.exe',
    player = '~~home/../SmartVideoPlayer.exe',
    models_dir = '~~home/models',
    -- 시험용: 끝까지 인식하고 나면 플레이어를 닫는다
    quit_when_idle = false,
}
options.read_options(o, 'translate')

local is_windows = package.config:sub(1, 1) == '\\'
local function expand(p) return mp.command_native({ 'expand-path', p }) end

local IMAGE_SUBS = { hdmv_pgs_subtitle = true, dvd_subtitle = true, dvb_subtitle = true, xsub = true }
-- 말소리가 없는 구간에서 whisper가 지어내는 흔한 문구
local NOISE = { '^%[.*%]$', '^%(.*%)$', '^%*.*%*$', '^♪', 'BLANK_AUDIO' }

local active = false
local state = { mode = nil, gen = 0, saved_sub_visibility = nil }
local overlay = mp.create_osd_overlay('ass-events')
overlay.res_y = 720
local shown = nil
local last_error_at = -1e9

-- ---------- 화면 표시 ----------
local function ass_escape(s)
    s = s:gsub('\\', '\\\239\187\191'):gsub('{', '\\{'):gsub('}', '\\}')
    return (s:gsub('\r', ''):gsub('\n', '\\N'))
end

local function render(trans, orig)
    local key = tostring(trans) .. '\0' .. tostring(orig)
    if key == shown then return end
    shown = key
    if not trans and not orig then
        overlay:remove()
        return
    end
    local style = '{\\an2\\fnMalgun Gothic\\bord2.4\\shad1\\3c&H000000&}'
    local text = style
    if trans and o.show_original and orig and orig ~= trans then
        text = text .. '{\\fs' .. math.floor(o.font_size * 0.55) .. '\\1c&HC8C8C8&}' .. ass_escape(orig) .. '\\N'
    end
    text = text .. '{\\fs' .. o.font_size .. '\\1c&HFFFFFF&}' .. ass_escape(trans or orig)
    overlay.data = text
    overlay:update()
end

local function report_error(what, detail)
    msg.warn(what .. (detail and (': ' .. detail) or ''))
    local now = mp.get_time()
    if now - last_error_at > 30 then
        last_error_at = now
        mp.osd_message('실시간 번역: ' .. what, 4)
    end
end

-- ---------- 외부 프로그램 실행 ----------
local function run(args, stdin, cb)
    mp.command_native_async({
        name = 'subprocess', args = args, playback_only = false,
        capture_stdout = true, capture_stderr = true, stdin_data = stdin,
    }, function(ok, res)
        res = res or {}
        if not ok then res.status = res.status or -1 end
        cb(res)
    end)
end

-- ---------- 번역 (이 PC 안에서 도는 번역 서버, translator/server.cjs) ----------
local function trim(s) return (s:gsub('^%s+', ''):gsub('%s+$', '')) end

local server = nil -- { port, token, handle, dead }

local function stop_server()
    if not server then return end
    server.stopped = true
    mp.abort_async_command(server.handle)
    server = nil
end

local function start_server()
    math.randomseed(math.floor(os.time() + mp.get_time() * 1000 + utils.getpid()) % 2147483647)
    local token = {}
    for i = 1, 24 do token[i] = string.char(97 + math.random(0, 25)) end
    local s = { port = math.random(20000, 48000), token = table.concat(token), started = mp.get_time() }
    s.handle = mp.command_native_async({
        name = 'subprocess', playback_only = false, capture_stdout = true, capture_stderr = true,
        args = { expand(o.node), expand(o.translator), '--port', tostring(s.port), '--token', s.token,
            '--parent', tostring(utils.getpid()), '--models', utils.join_path(expand(o.models_dir), 'translate') },
    }, function(_, res)
        s.dead = true
        res = res or {}
        s.busy_port = res.status == 9
        s.why = trim((res.stderr or '') .. ' ' .. (res.error_string or '')):sub(-300)
        if not s.stopped then msg.warn(('번역 엔진 종료 (%s) %s'):format(tostring(res.status), s.why)) end
    end)
    server = s
    return s
end

-- 여러 줄을 번역해서 cb(줄 목록) 또는 cb(nil, 오류, 자세한 내용)을 부른다.
local function translate_lines(lines, lang, cb)
    local gen, tries = state.gen, 0
    local body = utils.format_json({ lines = lines, lang = lang or '', target = o.target_lang,
        file = mp.get_property('path', '') })
    local request
    local function again(delay) mp.add_timeout(delay, function() request() end) end
    request = function()
        if gen ~= state.gen or not active then return cb(nil, nil) end
        local s = server
        if s and s.dead then
            server = nil
            tries = tries + 1
            if tries > 3 then return cb(nil, '번역 엔진을 실행하지 못했습니다', s.why) end
            s = nil
        end
        s = s or start_server()
        -- 글자는 표준 입력으로 넘긴다. 명령줄로 넘기면 Windows에서 한글·일본어 등이 깨질 수 있다.
        run({ o.curl, '-s', '-S', '--noproxy', '*', '--max-time', '60', '-H', 'X-Token: ' .. s.token,
            '-H', 'Content-Type: application/json', '--data-binary', '@-',
            ('http://127.0.0.1:%d/'):format(s.port) }, body, function(res)
            if res.status ~= 0 then
                -- 막 실행한 엔진이 준비되는 동안에는 연결이 안 되는 것이 정상이다.
                if s.dead or (not s.ready and mp.get_time() - s.started < 40) then return again(0.3) end
                return cb(nil, '번역 엔진에 연결하지 못했습니다', trim(res.stderr or ''))
            end
            s.ready = true
            local data = utils.parse_json(res.stdout or '')
            if type(data) ~= 'table' then
                return cb(nil, '번역 엔진의 응답을 읽지 못했습니다', trim((res.stdout or ''):sub(1, 120)))
            end
            if data.wait then
                mp.osd_message('실시간 번역: ' .. data.wait, 2)
                return again(1)
            end
            if data.error then return cb(nil, data.error, data.detail) end
            cb(data.lines)
        end)
    end
    request()
end

local function source_hint(track_lang)
    if o.source_lang ~= 'auto' then return o.source_lang end
    return track_lang
end

-- ---------- 자막 번역 ----------
local cache, pending = {}, {}
local cur_sub = nil

local function on_sub_text(_, text)
    if state.mode ~= 'subs' then return end
    if not text or trim(text) == '' then
        cur_sub = nil
        return render(nil)
    end
    cur_sub = text
    -- 한 문장이 여러 줄로 나뉜 자막은 한 줄로 이어서 번역해야 자연스럽다.
    local key = trim(text:gsub('%s*\n%s*', ' '))
    if cache[key] then return render(cache[key], text) end
    render(nil, text) -- 번역이 올 때까지 원문을 보여 준다
    if pending[key] then return end
    pending[key] = true
    local gen = state.gen
    translate_lines({ key }, source_hint(mp.get_property('current-tracks/sub/lang')), function(out, err, detail)
        pending[key] = nil
        if gen ~= state.gen then return end
        if not out then return err and report_error(err, detail) end
        cache[key] = out[1]
        msg.info(('번역: %s => %s'):format(key, out[1]))
        if cur_sub == text and state.mode == 'subs' then render(out[1], text) end
    end)
end

-- ---------- 음성 인식 + 번역 ----------
local sp = { cues = {}, done = {}, busy = false, failed = false }

local function cpu_threads()
    if o.threads > 0 then return o.threads end
    local n = tonumber(os.getenv('NUMBER_OF_PROCESSORS') or '') or 4
    return math.max(1, math.min(8, math.floor(n / 2)))
end

-- cmd의 move/del은 경로의 '/'를 옵션으로 읽으므로 '\\'로 바꿔 넘긴다.
local function win_path(p) return (p:gsub('/', '\\')) end

local function move_file(src, dst, cb)
    local args = is_windows and { 'cmd', '/d', '/c', 'move', '/y', win_path(src), win_path(dst) }
        or { 'mv', '-f', src, dst }
    run(args, nil, function(res) cb(res.status == 0, trim((res.stderr or '') .. (res.stdout or ''))) end)
end

-- 창을 여러 개 띄워도 서로 덮어쓰지 않도록 임시 파일 이름에 프로세스 번호를 넣는다.
local wav_used = {}
local function wav_path(gen)
    local p = utils.join_path(expand('~~home/'), ('translate-%d-%d.wav'):format(utils.getpid(), gen))
    wav_used[p] = true
    return p
end

local function remove_file(p)
    wav_used[p] = nil
    mp.command_native({ name = 'subprocess', playback_only = false, detach = true,
        args = is_windows and { 'cmd', '/d', '/c', 'del', '/q', win_path(p) } or { 'rm', '-f', p } })
end

mp.register_event('shutdown', function()
    for p in pairs(wav_used) do remove_file(p) end
end)

-- 내려받기는 한 번만 돌리고, 그사이 들어온 요청은 끝날 때까지 기다리게 한다.
local model_waiters = nil

local function ensure_model(done)
    local model = utils.join_path(expand(o.models_dir), 'ggml-' .. o.model .. '.bin')
    if utils.file_info(model) then return done(model) end
    if model_waiters then
        model_waiters[#model_waiters + 1] = done
        return
    end
    model_waiters = { done }
    local function cb(...)
        local waiters = model_waiters
        model_waiters = nil
        for _, w in ipairs(waiters) do w(...) end
    end
    mp.osd_message('음성 인식 모델을 내려받는 중입니다 (처음 한 번만, 약 150MB)...', 30)
    msg.info('모델 내려받기: ' .. o.model_url:format(o.model))
    local part = model .. '.part'
    run({ o.curl, '-L', '--fail', '-s', '-S', '--create-dirs', '-o', part, o.model_url:format(o.model) }, nil, function(res)
        local info = utils.file_info(part)
        if res.status ~= 0 or not info or info.size < 1000000 then
            return cb(nil, '음성 인식 모델을 내려받지 못했습니다', trim(res.stderr or ''))
        end
        move_file(part, model, function(ok, why)
            if not ok then return cb(nil, '음성 인식 모델을 저장하지 못했습니다', why) end
            mp.osd_message('음성 인식 모델 준비 완료', 2)
            cb(model)
        end)
    end)
end

local function is_noise(text)
    for _, pat in ipairs(NOISE) do
        if text:find(pat) then return true end
    end
    return false
end

local function last_chunk()
    local dur = mp.get_property_number('duration')
    return dur and math.floor(math.max(dur - 0.05, 0) / o.chunk) or nil
end

local speech_schedule -- 아래에서 정의

-- i번째 구간: 소리를 꺼내고 → 인식하고 → 번역한다.
local function process_chunk(i)
    local path = mp.get_property('path')
    local aid = mp.get_property('current-tracks/audio/id')
    if not path or not aid then return end
    sp.busy = true
    sp.aid = aid
    local gen = state.gen
    local start = i * o.chunk
    local function finish()
        if gen ~= state.gen then return end
        sp.done[i] = true
        sp.busy = false
        speech_schedule()
    end
    ensure_model(function(model, err, detail)
        if gen ~= state.gen then return end
        if not model then
            sp.busy, sp.failed = false, true
            report_error(err, detail)
            if o.quit_when_idle then mp.commandv('quit', '3') end
            return
        end
        local wav = wav_path(gen)
        run({ expand(o.player), '--no-config', '--really-quiet', '--start=' .. start, '--length=' .. o.chunk,
            '--vid=no', '--sid=no', '--aid=' .. aid, '--o=' .. wav, '--of=wav', '--oac=pcm_s16le',
            '--audio-channels=mono', '--audio-samplerate=16000', '--', path }, nil, function(ex)
            if gen ~= state.gen then return remove_file(wav) end
            if ex.status ~= 0 then
                report_error('소리를 꺼내지 못했습니다', trim(ex.stderr or ''))
                return finish()
            end
            run({ expand(o.whisper), '-m', model, '-f', wav, '-l', o.source_lang, '-t', tostring(cpu_threads()) },
                nil, function(wr)
                remove_file(wav)
                if gen ~= state.gen then return end
                if wr.status ~= 0 then
                    report_error('음성 인식에 실패했습니다', trim(wr.stderr or ''):sub(-300))
                    return finish()
                end
                local spoken = (wr.stderr or ''):match('auto%-detected language: (%a+)')
                local segs = {}
                for line in (wr.stdout or ''):gmatch('[^\r\n]+') do
                    local h1, m1, s1, h2, m2, s2, text = line:match(
                        '^%[(%d+):(%d+):([%d%.]+)%s*%-%->%s*(%d+):(%d+):([%d%.]+)%]%s*(.-)%s*$')
                    if h1 and text ~= '' and not is_noise(text) then
                        segs[#segs + 1] = {
                            start = start + h1 * 3600 + m1 * 60 + tonumber(s1),
                            stop = math.min(start + h2 * 3600 + m2 * 60 + tonumber(s2), start + o.chunk),
                            orig = text,
                        }
                        msg.info(('인식: [%.1f-%.1f] %s'):format(segs[#segs].start, segs[#segs].stop, text))
                    end
                end
                if #segs == 0 then return finish() end
                local lines = {}
                for k, s in ipairs(segs) do lines[k] = s.orig end
                translate_lines(lines, source_hint(spoken), function(out, terr, tdetail)
                    if gen ~= state.gen then return end
                    if not out and terr then report_error(terr, tdetail) end
                    for k, s in ipairs(segs) do
                        s.text = out and out[k] or nil
                        if s.text then msg.info(('번역: %s => %s'):format(s.orig, s.text)) end
                        sp.cues[#sp.cues + 1] = s
                    end
                    table.sort(sp.cues, function(a, b) return a.start < b.start end)
                    finish()
                end)
            end)
        end)
    end)
end

speech_schedule = function()
    if state.mode ~= 'speech' or sp.busy or sp.failed then return end
    local pos = mp.get_property_number('time-pos', 0)
    local last = last_chunk()
    local first = math.floor(pos / o.chunk)
    local upto = math.floor((pos + o.lookahead) / o.chunk)
    if last then upto = math.min(upto, last) end
    for i = first, upto do
        if not sp.done[i] then return process_chunk(i) end
    end
    if o.quit_when_idle and last then
        for i = 0, last do
            if not sp.done[i] then return end
        end
        msg.info('끝까지 인식했습니다')
        mp.command('quit')
    end
end

local function speech_render()
    if state.mode ~= 'speech' then return end
    local t = mp.get_property_number('time-pos')
    if not t then return end
    for _, c in ipairs(sp.cues) do
        if c.start > t then break end
        if t < c.stop then return render(c.text, c.orig) end
    end
    render(nil)
end

local schedule_timer = mp.add_periodic_timer(1, function() speech_schedule() end)
local render_timer = mp.add_periodic_timer(0.2, speech_render)
schedule_timer:kill()
render_timer:kill()

-- ---------- 켜기 / 끄기 ----------
local function pick_mode()
    if o.mode ~= 'auto' then return o.mode end
    local codec = mp.get_property('current-tracks/sub/codec')
    if codec and not IMAGE_SUBS[codec] then return 'subs' end
    if mp.get_property('current-tracks/audio/id') then return 'speech' end
    return nil
end

local function apply_mode()
    local m = active and pick_mode() or nil
    if m == state.mode then return end
    if state.mode == 'subs' and state.saved_sub_visibility ~= nil then
        mp.set_property_bool('sub-visibility', state.saved_sub_visibility)
        state.saved_sub_visibility = nil
    end
    schedule_timer:kill()
    render_timer:kill()
    state.mode = m
    render(nil)
    if m == 'subs' then
        -- 원래 자막은 숨기고 번역한 자막을 대신 그린다.
        state.saved_sub_visibility = mp.get_property_bool('sub-visibility')
        mp.set_property_bool('sub-visibility', false)
        on_sub_text(nil, mp.get_property('sub-text'))
    elseif m == 'speech' then
        if not utils.file_info(expand(o.whisper)) then
            state.mode = nil
            return report_error('음성 인식 프로그램이 설치되어 있지 않습니다', expand(o.whisper))
        end
        schedule_timer:resume()
        render_timer:resume()
        speech_schedule()
    end
end

local MODE_NAMES = { subs = '자막 번역', speech = '음성 인식 번역' }

local function send_button()
    -- format_json은 값을 두 개 돌려주므로 괄호로 첫 번째만 쓴다.
    local json = (utils.format_json({
        icon = 'translate', tooltip = '실시간 번역 (T)', active = active,
        command = 'script-binding ' .. mp.get_script_name() .. '/toggle',
    }))
    mp.command_native_async({ 'script-message-to', 'uosc', 'set-button', 'translate', json }, function() end)
end
mp.register_script_message('uosc-version', send_button)
send_button()

local function set_active(on, quiet)
    active = on
    sp.failed = false -- 다시 켜면 실패했던 내려받기도 다시 시도한다
    apply_mode()
    if not on then stop_server() end -- 끄면 번역 엔진의 메모리를 돌려준다
    send_button()
    if quiet then return end
    if not on then
        mp.osd_message('실시간 번역: 끔', 2)
    elseif state.mode then
        mp.osd_message('실시간 번역: 켬 (' .. MODE_NAMES[state.mode] .. ')', 2)
    else
        mp.osd_message('실시간 번역: 번역할 자막이나 소리가 없습니다', 3)
    end
end

mp.add_key_binding(nil, 'toggle', function() set_active(not active) end)

mp.observe_property('sub-text', 'string', on_sub_text)
mp.observe_property('current-tracks/sub/id', 'native', function() if active then apply_mode() end end)
mp.observe_property('current-tracks/audio/id', 'native', function()
    local aid = mp.get_property('current-tracks/audio/id')
    if state.mode == 'speech' and aid and sp.aid and aid ~= sp.aid then
        -- 음성 트랙을 바꾸면 처음부터 다시 인식한다.
        state.gen = state.gen + 1
        sp = { cues = {}, done = {}, busy = false, failed = false }
    end
    if active then apply_mode() end
end)
mp.register_event('seek', function() if state.mode == 'speech' then speech_schedule() end end)
mp.register_event('file-loaded', function()
    state.gen = state.gen + 1
    sp = { cues = {}, done = {}, busy = false, failed = false }
    cur_sub = nil
    if o.autostart then active = true end
    -- 파일마다 자막 유무가 다르므로 처음부터 다시 고른다.
    local was = active
    active = false
    apply_mode()
    active = was
    apply_mode()
    send_button()
end)
