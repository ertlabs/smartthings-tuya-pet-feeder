local Driver = require "st.driver"
local capabilities = require "st.capabilities"
local log = require "log"

local discovery = require "discovery"
local tuya = require "tuya"

-- Data points, taken from the device itself (tinytuya name map + live query),
-- not from the generic `cwwsq` template. DP 14 is reported by the device but
-- is absent from Tuya's own name map; see tuya.describe_unknown.
local DP_MANUAL_FEED = 3   -- integer 1..40, write to dispense that many portions
local DP_FEED_STATE = 4    -- enum standby / feeding / done
local DP_FEED_REPORT = 15  -- integer 0..40, how much actually came out

local DEFAULT_PORTION = 1
local MIN_PORTION, MAX_PORTION = 1, 40

-- Bump both of these together whenever profiles/*.yaml changes. The profile
-- must be RENAMED, not just edited: try_update_metadata matches on the name,
-- and asked to move a device to the name it is already on the platform
-- reports success and does nothing, so edits never reach a paired device.
local PROFILE_NAME = "tuya-feeder-v5"
local PROFILE_REV = 5

--- Copy-and-paste picks up stray spaces and newlines, and a local key with
--- one on the end is not 16 bytes any more, which fails as an encryption
--- error rather than as anything that points at the setting.
local function trim(value)
    if type(value) ~= "string" then return value end
    return (value:gsub("^%s+", ""):gsub("%s+$", ""))
end

local function settings(device)
    local p = device.preferences or {}
    return trim(p.ipAddress), trim(p.deviceId), trim(p.localKey)
end

--- The local key arrived nine bytes long once, cut mid-value, because the
--- profile left the text preferences without an explicit maxLength and the
--- platform applied a short default. This reports the shape of what actually
--- arrives -- length and the two end characters, not the key itself -- so a
--- short key is read off the log instead of guessed at again.
local function report_key_shape(device, key)
    if type(key) ~= "string" then
        log.warn("local key setting is empty")
        return
    end
    local shape = #key .. " bytes"
    if #key > 0 then
        shape = shape .. ", starts '" .. key:sub(1, 1) .. "', ends '" .. key:sub(-1) .. "'"
    end
    if #key == 16 then
        log.info("local key looks right: " .. shape)
    else
        log.warn("local key is the wrong length (" .. shape .. "); a Tuya local key is 16 bytes")
    end
end

local function configured(device)
    local ip, id, key = settings(device)
    return ip and ip ~= "" and id and id ~= "" and key and key ~= ""
end

local function current_portion(device)
    local stored = device:get_field("portion")
    if type(stored) == "number" then return stored end
    local pref = (device.preferences or {}).defaultPortion
    if type(pref) == "number" then return pref end
    return DEFAULT_PORTION
end

local function clamp_portion(value)
    value = math.floor(tonumber(value) or DEFAULT_PORTION)
    if value < MIN_PORTION then return MIN_PORTION end
    if value > MAX_PORTION then return MAX_PORTION end
    return value
end

--- Map the device's three states onto the two the capability allows.
--- `done` means the last portion finished, which leaves the feeder idle;
--- there is no separate "finished" state in feederOperatingState.
local function emit_state(device, raw)
    local state = "idle"
    if raw == "feeding" then
        state = "feeding"
    elseif raw == "standby" or raw == "done" then
        state = "idle"
    elseif raw ~= nil then
        log.warn("unexpected feed_state from the device: " .. tostring(raw))
        state = "error"
    end
    device:emit_event(capabilities.feederOperatingState.feederOperatingState(state))
end

local function emit_from_dps(device, dps)
    if not dps then return end
    tuya.describe_unknown(dps)

    if dps[tostring(DP_FEED_STATE)] ~= nil then
        emit_state(device, dps[tostring(DP_FEED_STATE)])
    end

    local report = dps[tostring(DP_FEED_REPORT)]
    if type(report) == "number" then
        device:emit_event(capabilities.feederPortion.feedPortion({ value = report, unit = "servings" }))
    end

    -- The device remembers the last amount it was told to dispense; adopt it
    -- so the driver and the Tuya app agree after a feed started from the app.
    local commanded = dps[tostring(DP_MANUAL_FEED)]
    if type(commanded) == "number" and commanded >= MIN_PORTION then
        device:set_field("portion", clamp_portion(commanded), { persist = true })
    end
end

local function poll(device)
    if not configured(device) then
        device:offline()
        return
    end
    local ip, id, key = settings(device)
    report_key_shape(device, key)
    local dps, err = tuya.query(ip, id, key)
    if not dps then
        log.warn("could not read the feeder: " .. tostring(err))
        device:offline()
        return
    end
    device:online()
    emit_from_dps(device, dps)
end

--- After a feed, the device turns the auger for a few seconds. Rather than
--- read once on a fixed timer, poll in a short burst and stop the moment the
--- device reports it has finished, so the "feeding" label clears close to when
--- the food actually stops. A single late read makes a finished feed look
--- stuck; clearing early would be worse, so the first check waits for the
--- auger to start, then the rest follow quickly.
local FEED_FOLLOW_FIRST = 3   -- let the auger start before the first check
local FEED_FOLLOW_STEP = 2    -- seconds between the checks after that
local FEED_FOLLOW_MAX = 7     -- ~3s + 6*2s covers even the largest portion

local function feed_follow_up(device, attempt)
    if not configured(device) then return end
    local ip, id, key = settings(device)
    local dps, err = tuya.query(ip, id, key)
    if not dps then
        log.warn("could not read the feeder after feeding: " .. tostring(err))
        device:offline()
        return
    end
    device:online()
    emit_from_dps(device, dps)
    -- Still turning the auger: check again shortly. Once it is no longer
    -- feeding, emit_from_dps has already set idle and the regular poll resumes.
    if dps[tostring(DP_FEED_STATE)] == "feeding" and attempt < FEED_FOLLOW_MAX then
        device.thread:call_with_delay(FEED_FOLLOW_STEP, function()
            feed_follow_up(device, attempt + 1)
        end, "feed follow-up")
    end
end

local function stop_polling(device)
    local timer = device:get_field("poll_timer")
    if timer then
        device.thread:cancel_timer(timer)
        device:set_field("poll_timer", nil)
    end
end

local function start_polling(driver, device)
    stop_polling(device)
    local interval = (device.preferences or {}).pollingInterval or 60
    local timer = device.thread:call_on_schedule(interval, function()
        poll(device)
    end, "feeder poll")
    device:set_field("poll_timer", timer)
end

--- A device stays on the profile version it was created with. Updating the
--- driver does not move it, and for an already paired device the hub sends
--- infoChanged rather than init, so this runs from both.
local function ensure_current_profile(device)
    if device:get_field("profile_rev") == PROFILE_REV then return end
    local ok, err = pcall(function()
        device:try_update_metadata({ profile = PROFILE_NAME })
    end)
    if ok then
        device:set_field("profile_rev", PROFILE_REV, { persist = true })
    else
        log.warn("could not move the device to the current profile: " .. tostring(err))
    end
end

local function device_init(driver, device)
    ensure_current_profile(device)
    if configured(device) then
        poll(device)
        start_polling(driver, device)
    else
        device:offline()
        log.info("waiting for the IP address, device id and local key to be filled in")
    end
end

local function device_removed(_, device)
    stop_polling(device)
end

local function info_changed(driver, device, _, _)
    ensure_current_profile(device)
    if configured(device) then
        poll(device)
        start_polling(driver, device)
    else
        stop_polling(device)
        device:offline()
    end
end

--- Dispense the stored portion.
local function start_feeding_handler(driver, device)
    if not configured(device) then
        log.warn("cannot feed: the IP address, device id or local key is missing")
        return
    end
    local ip, id, key = settings(device)
    local portion = current_portion(device)
    local ok, err = tuya.set(ip, id, key, DP_MANUAL_FEED, portion)
    if not ok then
        log.warn("the feed command failed: " .. tostring(err))
        device:emit_event(capabilities.feederOperatingState.feederOperatingState("error"))
        return
    end
    device:emit_event(capabilities.feederOperatingState.feederOperatingState("feeding"))
    -- Follow the dispense with a short burst of reads that stops as soon as the
    -- device reports done, so the label clears when the food does.
    device.thread:call_with_delay(FEED_FOLLOW_FIRST, function()
        feed_follow_up(device, 1)
    end, "feed follow-up")
end

--- Set how much the next feed dispenses. The device takes the amount with
--- the command, so nothing is sent here; it is remembered for startFeeding.
local function set_portion_handler(driver, device, command)
    local portion = clamp_portion((command.args or {}).portion)
    device:set_field("portion", portion, { persist = true })
    device:emit_event(capabilities.feederPortion.feedPortion({ value = portion, unit = "servings" }))
end

local function refresh_handler(driver, device)
    poll(device)
end

local driver = Driver("tuya-feeder", {
    discovery = discovery.handle_discovery,
    lifecycle_handlers = {
        init = device_init,
        removed = device_removed,
        infoChanged = info_changed,
    },
    capability_handlers = {
        [capabilities.feederOperatingState.ID] = {
            [capabilities.feederOperatingState.commands.startFeeding.NAME] = start_feeding_handler,
        },
        [capabilities.feederPortion.ID] = {
            [capabilities.feederPortion.commands.setPortion.NAME] = set_portion_handler,
        },
        [capabilities.refresh.ID] = {
            [capabilities.refresh.commands.refresh.NAME] = refresh_handler,
        },
    },
})

driver:run()
