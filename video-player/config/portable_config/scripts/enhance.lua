-- 영상 보정
-- E 키(또는 아래쪽 버튼)로 메뉴를 열고, B 키로 원본과 비교한다. 고른 값은 다음 실행에도 유지된다.
-- 모두 그래픽카드에서 처리하며, 끄면 추가 부담이 없다.
local mp = require 'mp'
local msg = require 'mp.msg'
local utils = require 'mp.utils'

local is_windows = package.config:sub(1, 1) == '\\'
local MENU = 'enhance'
local ADJUST = { 'brightness', 'contrast', 'saturation', 'gamma' }
local SHADERS = { 'denoise', 'sharpen' } -- 노이즈를 먼저 없애야 노이즈까지 선명해지지 않는다

local function defaults()
    return { sharpen = 0, denoise = 0, deband = 0, upscale = 0, deinterlace = 0, smooth = 0,
        brightness = 0, contrast = 0, saturation = 0, gamma = 0 }
end

local PRESETS = {
    { id = 'off', title = '보정 끄기 (원본)', set = {} },
    { id = 'clear', title = '선명하게', set = { sharpen = 1, deband = 1, upscale = 1 } },
    { id = 'lowq', title = '저화질·오래된 영상', set = { denoise = 2, sharpen = 2, deband = 1, upscale = 1 } },
    { id = 'dark', title = '어두운 영상 밝게', set = { brightness = 4, gamma = 18, saturation = 6, denoise = 1 } },
    { id = 'vivid', title = '색감 진하게', set = { contrast = 6, saturation = 18, sharpen = 1 } },
}

local FILTERS = {
    { id = 'sharpen', title = '선명도', levels = { '끔', '약하게', '강하게' } },
    { id = 'denoise', title = '노이즈 제거', levels = { '끔', '약하게', '강하게' } },
    { id = 'deband', title = '색 계단 현상 제거', levels = { '끔', '켬' } },
    { id = 'upscale', title = '고화질 확대', levels = { '끔', '켬' } },
    { id = 'deinterlace', title = '가로줄 제거 (TV·캠코더)', levels = { '끔', '켬' } },
    { id = 'smooth', title = '움직임 부드럽게', levels = { '끔', '켬' } },
}
local ADJUST_NAMES = { brightness = '밝기', contrast = '대비', saturation = '채도', gamma = '감마 (어두운 곳)' }

local cur = defaults()
local comparing = false
local touched = false      -- 한 번도 쓰지 않았으면 mpv.conf 값을 그대로 둔다
local original = {}        -- 보정 전 mpv 설정

-- ---------- 적용 ----------
local PROPS = { 'deband', 'scale', 'correct-downscaling', 'deinterlace', 'interpolation', 'video-sync', 'tscale',
    'brightness', 'contrast', 'saturation', 'gamma' }

local function shader(name, level) return ('~~/shaders/%s-%d.glsl'):format(name, level) end

local function apply()
    if not touched then
        touched = true
        for _, p in ipairs(PROPS) do original[p] = mp.get_property(p) end
    end
    local v = comparing and defaults() or cur
    local want = {}
    for _, p in ipairs(PROPS) do want[p] = original[p] end
    if v.deband > 0 then want.deband = 'yes' end
    if v.upscale > 0 then want.scale = 'ewa_lanczossharp'; want['correct-downscaling'] = 'yes' end
    if v.deinterlace > 0 then want.deinterlace = 'yes' end
    if v.smooth > 0 then
        want.interpolation = 'yes'; want['video-sync'] = 'display-resample'; want.tscale = 'oversample'
    end
    for _, p in ipairs(ADJUST) do
        if v[p] ~= 0 then want[p] = tostring(v[p]) end
    end
    for _, p in ipairs(PROPS) do
        if want[p] and mp.get_property(p) ~= want[p] then mp.set_property(p, want[p]) end
    end
    -- 우리가 넣은 필터만 바꾸고, 사용자가 mpv.conf에 넣은 필터는 그대로 둔다.
    for _, name in ipairs(SHADERS) do
        for level = 1, 2 do
            mp.commandv('change-list', 'glsl-shaders', 'remove', shader(name, level))
        end
    end
    for _, name in ipairs(SHADERS) do
        if v[name] > 0 then mp.commandv('change-list', 'glsl-shaders', 'append', shader(name, v[name])) end
    end
end

local function is_on()
    for _, x in pairs(cur) do if x ~= 0 then return true end end
    return false
end

local function same(a, b)
    for k, x in pairs(a) do if b[k] ~= x then return false end end
    return true
end

local function preset_values(p)
    local v = defaults()
    for k, x in pairs(p.set) do v[k] = x end
    return v
end

-- ---------- 저장 ----------
-- Lua의 파일 함수는 Windows에서 한글 사용자 폴더를 열지 못하므로 cmd를 거친다.
local function save_path()
    local p = utils.join_path(mp.command_native({ 'expand-path', '~~home/' }), 'enhance.json')
    return is_windows and p:gsub('/', '\\') or p
end

local function save()
    local args = is_windows and { 'cmd', '/d', '/c', 'more', '>', save_path() }
        or { 'sh', '-c', 'cat > "$0"', save_path() }
    mp.command_native_async({ name = 'subprocess', args = args, playback_only = false, capture_stderr = true,
        stdin_data = utils.format_json(cur) .. '\n' }, function(ok, res)
        if not ok or res.status ~= 0 then msg.warn('보정 값을 저장하지 못했습니다: ' .. tostring(res and res.stderr)) end
    end)
end

local save_timer = mp.add_timeout(1, save)
save_timer:kill()
mp.register_event('shutdown', function()
    if save_timer:is_enabled() then
        save_timer:kill()
        local args = is_windows and { 'cmd', '/d', '/c', 'more', '>', save_path() }
            or { 'sh', '-c', 'cat > "$0"', save_path() }
        mp.command_native({ name = 'subprocess', args = args, playback_only = false,
            stdin_data = utils.format_json(cur) .. '\n' })
    end
end)

-- ---------- 메뉴와 버튼 ----------
-- format_json은 값을 두 개 돌려주므로 첫 번째만 쓴다.
local function to_uosc(...)
    local args = { 'script-message-to', 'uosc', ... }
    local n = #args
    args[n] = (utils.format_json(args[n]))
    mp.command_native_async(args, function() end) -- uosc가 아직 준비되지 않았으면 조용히 넘어간다
end

local function cmd(...) return { 'script-message-to', mp.get_script_name(), ... } end

local function menu_data()
    local items = {}
    for i, p in ipairs(PRESETS) do
        items[#items + 1] = { title = p.title, icon = p.id == 'off' and 'block' or 'auto_fix_high',
            active = same(preset_values(p), cur), value = cmd('preset', p.id), separator = i == #PRESETS }
    end
    for i, f in ipairs(FILTERS) do
        items[#items + 1] = { title = f.title, hint = f.levels[cur[f.id] + 1], active = cur[f.id] > 0,
            value = cmd('cycle', f.id), separator = i == #FILTERS }
    end
    for _, a in ipairs(ADJUST) do
        items[#items + 1] = { title = ADJUST_NAMES[a] .. ' +', hint = tostring(cur[a]), value = cmd('add', a, '2') }
        items[#items + 1] = { title = ADJUST_NAMES[a] .. ' -', hint = tostring(cur[a]), value = cmd('add', a, '-2') }
    end
    return { type = MENU, title = '영상 보정 (B: 원본과 비교)', items = items, keep_open = true, search_style = 'disabled' }
end

local function send_button()
    to_uosc('set-button', 'enhance', {
        icon = 'auto_fix_high', tooltip = '영상 보정 (E)', active = is_on() and not comparing,
        command = 'script-binding ' .. mp.get_script_name() .. '/menu',
    })
end

local function changed(text)
    comparing = false
    apply()
    save_timer:kill()
    save_timer:resume()
    send_button()
    to_uosc('update-menu', menu_data())
    if text then mp.osd_message(text, 1.5) end
end

mp.register_script_message('preset', function(id)
    for _, p in ipairs(PRESETS) do
        if p.id == id then
            cur = preset_values(p)
            return changed('영상 보정: ' .. p.title)
        end
    end
end)
mp.register_script_message('cycle', function(id)
    for _, f in ipairs(FILTERS) do
        if f.id == id then
            cur[id] = (cur[id] + 1) % #f.levels
            return changed(f.title .. ': ' .. f.levels[cur[id] + 1])
        end
    end
end)
mp.register_script_message('add', function(id, by)
    if not ADJUST_NAMES[id] or not tonumber(by) then return end
    cur[id] = math.max(-100, math.min(100, cur[id] + tonumber(by)))
    changed(ADJUST_NAMES[id] .. ': ' .. cur[id])
end)
mp.register_script_message('uosc-version', send_button)

mp.add_key_binding(nil, 'menu', function()
    to_uosc('open-menu', menu_data())
end)
mp.add_key_binding(nil, 'compare', function()
    if not is_on() then return mp.osd_message('켜진 영상 보정이 없습니다 (E: 보정 메뉴)', 2) end
    comparing = not comparing
    apply()
    send_button()
    mp.osd_message(comparing and '원본 화면' or '보정 화면', 1.5)
end)

-- ---------- 지난번 값 불러오기 ----------
if utils.file_info(save_path()) then
    local args = is_windows and { 'cmd', '/d', '/c', 'type', save_path() } or { 'cat', save_path() }
    mp.command_native_async({ name = 'subprocess', args = args, playback_only = false, capture_stdout = true },
        function(ok, res)
            local data = ok and res.status == 0 and utils.parse_json(res.stdout or '') or nil
            if type(data) ~= 'table' or touched then return end
            local limit = { sharpen = 2, denoise = 2, deband = 1, upscale = 1, deinterlace = 1, smooth = 1 }
            for k in pairs(cur) do
                local x = tonumber(data[k])
                if x and x == math.floor(x) then
                    cur[k] = math.max(limit[k] and 0 or -100, math.min(limit[k] or 100, x))
                end
            end
            msg.verbose('저장된 보정 값을 불러왔습니다')
            if is_on() then apply() end
            send_button()
        end)
end
send_button()
