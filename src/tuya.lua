--- Tuya local protocol, version 3.3, over TCP 6668.
---
--- Only what this driver needs: query the data points, and write one.
--- Protocol 3.3 is the simple one. 3.4 and 3.5 negotiate a session key
--- first; this module does not implement that and says so rather than
--- failing in a confusing way further down.

-- Edge drivers run on cosock's cooperative scheduler, and network calls have
-- to go through it. The plain luasocket module blocks the whole driver thread
-- instead of yielding, which showed up here as every connect timing out while
-- the same device answered a PC in 0.01s.
local cosock = require "cosock"
local socket = cosock.socket
local json = require "st.json"
local security = require "st.security"
local log = require "log"

local M = {}

local PORT = 6668
local PREFIX = "\x00\x00\x55\xAA"
local SUFFIX = "\x00\x00\xAA\x55"
local VERSION_HEADER = "3.3"

-- Commands we use. CONTROL writes a data point, DP_QUERY reads them all.
local CMD_CONTROL = 7
local CMD_DP_QUERY = 10

-- AES-128-ECB. st.security is OpenSSL-backed but the set of cipher names it
-- accepts is not documented, and "aes128-ecb" may not be among them. Rather
-- than depend on it, encrypt_ecb falls back to building ECB out of CBC:
-- with a zero IV and one block at a time, CBC *is* ECB, because the only
-- difference between the two is that CBC xors each block with the previous
-- ciphertext. Which path worked is logged once, so this stops being a guess.
local BLOCK = 16
local ZERO_IV = string.rep("\0", BLOCK)
local ecb_supported = nil  -- nil = not yet tried, true/false once measured

local function pkcs7_pad(data)
    local pad = BLOCK - (#data % BLOCK)
    return data .. string.rep(string.char(pad), pad)
end

local function pkcs7_unpad(data)
    if #data == 0 then return data end
    local pad = string.byte(data, #data)
    if pad < 1 or pad > BLOCK or pad > #data then return data end
    return data:sub(1, #data - pad)
end

local function try_native(fn, data, key, cipher, padding)
    local ok, out = pcall(fn, data, key, { cipher = cipher, padding = padding })
    if ok and out then return out end
    return nil, out
end

local function blockwise(fn, data, key)
    local parts = {}
    for i = 1, #data, BLOCK do
        local block = data:sub(i, i + BLOCK - 1)
        if #block < BLOCK then return nil, "input is not a whole number of blocks" end
        local ok, out = pcall(fn, block, key, { cipher = "aes128-cbc", iv = ZERO_IV, padding = false })
        if not ok or not out then return nil, tostring(out) end
        parts[#parts + 1] = out:sub(1, BLOCK)
    end
    return table.concat(parts)
end

local function encrypt_ecb(plain, key)
    if ecb_supported ~= false then
        local out, err = try_native(security.encrypt_bytes, plain, key, "aes128-ecb", true)
        if out then
            if ecb_supported == nil then
                ecb_supported = true
                log.info("AES: st.security accepts aes128-ecb")
            end
            return out
        end
        if ecb_supported == nil then
            ecb_supported = false
            log.info("AES: aes128-ecb refused (" .. tostring(err) .. "); using CBC with a zero IV per block")
        end
    end
    return blockwise(security.encrypt_bytes, pkcs7_pad(plain), key)
end

local function decrypt_ecb(cipher_text, key)
    if ecb_supported ~= false then
        local out = try_native(security.decrypt_bytes, cipher_text, key, "aes128-ecb", true)
        if out then return out end
    end
    local out, err = blockwise(security.decrypt_bytes, cipher_text, key)
    if not out then return nil, err end
    return pkcs7_unpad(out)
end

-- CRC-32 (IEEE 802.3), built once on load. Tuya frames carry it unmasked.
local CRC_TABLE = {}
do
    for i = 0, 255 do
        local c = i
        for _ = 1, 8 do
            if c & 1 == 1 then
                c = (c >> 1) ~ 0xEDB88320
            else
                c = c >> 1
            end
        end
        CRC_TABLE[i] = c
    end
end

local function crc32(bytes)
    local crc = 0xFFFFFFFF
    for i = 1, #bytes do
        local b = string.byte(bytes, i)
        crc = (crc >> 8) ~ CRC_TABLE[(crc ~ b) & 0xFF]
    end
    return (crc ~ 0xFFFFFFFF) & 0xFFFFFFFF
end

local function uint32_be(n)
    return string.char((n >> 24) & 0xFF, (n >> 16) & 0xFF, (n >> 8) & 0xFF, n & 0xFF)
end

local function read_uint32_be(s, pos)
    local a, b, c, d = string.byte(s, pos, pos + 3)
    if not d then return nil end
    return a * 0x1000000 + b * 0x10000 + c * 0x100 + d
end

--- Wrap a payload in the 3.3 frame: prefix, sequence, command, length,
--- payload, CRC-32 of everything before it, suffix.
local function build_frame(command, payload, sequence)
    local body = payload .. uint32_be(0) .. SUFFIX  -- CRC placeholder + suffix
    local header = PREFIX .. uint32_be(sequence) .. uint32_be(command) .. uint32_be(#body)
    local without_crc = header .. payload
    local crc = crc32(without_crc)
    return header .. payload .. uint32_be(crc) .. SUFFIX
end

--- Pull the payloads out of a response. One read can carry several frames,
--- and the device sometimes answers a query with an unrelated status push
--- first, so every frame is returned and the caller picks.
local function parse_frames(data)
    local out = {}
    local pos = 1
    while true do
        local start = data:find(PREFIX, pos, true)
        if not start then break end
        local length = read_uint32_be(data, start + 12)
        if not length then break end
        local payload_start = start + 16
        local payload_end = payload_start + length - 9  -- minus CRC(4) + suffix(4), 1-based
        if payload_end < payload_start then
            pos = start + 4
        else
            local return_code = read_uint32_be(data, payload_start)
            local payload = data:sub(payload_start, payload_end)
            -- A zero return code occupies the first four bytes of the payload.
            if return_code == 0 and #payload > 4 then
                payload = payload:sub(5)
            end
            out[#out + 1] = payload
            pos = payload_end + 9
        end
    end
    return out
end

local function decrypt_payload(payload, key)
    if #payload == 0 then return nil end
    -- A 3.3 device prefixes pushed status with "3.3" and 12 bytes of padding.
    if payload:sub(1, 3) == VERSION_HEADER then
        payload = payload:sub(16)
    end
    local plain = decrypt_ecb(payload, key)
    if not plain then return nil end
    return plain
end

--- Talk to the device once: connect, send, read, close.
--- Edge drivers cannot hold a socket open across the polling interval
--- reliably, and the device drops idle connections anyway.
local function request(ip, key, command, payload_table, sequence)
    local plain = json.encode(payload_table)
    local encrypted, enc_err = encrypt_ecb(plain, key)
    if not encrypted then
        return nil, "could not encrypt the request (key is " .. #key .. " bytes): " .. tostring(enc_err)
    end

    -- Writes carry the version header; plain queries do not.
    local body = encrypted
    if command == CMD_CONTROL then
        body = VERSION_HEADER .. string.rep("\0", 12) .. encrypted
    end

    local sock, err = socket.tcp()
    if not sock then return nil, "no socket: " .. tostring(err) end
    sock:settimeout(8)

    local connected, cerr = sock:connect(ip, PORT)
    if not connected then
        sock:close()
        return nil, "could not reach " .. ip .. ":" .. PORT .. " (" .. tostring(cerr) .. ")"
    end

    local sent, serr = sock:send(build_frame(command, body, sequence))
    if not sent then
        sock:close()
        return nil, "could not send: " .. tostring(serr)
    end

    -- Read exactly one frame: the 16-byte header, then the body length the
    -- header declares. receive(n) returns as soon as n bytes have arrived, so
    -- this never blocks on a fixed 1024-byte request until the socket times
    -- out. The old loop did, which made every write wait the full 8s timeout
    -- twice (~16s) even though the device had already acknowledged it, and the
    -- late "feeding" event looked like a stuck or laggy feed in the app.
    local function recv_exact(n)
        local parts, got = {}, 0
        while got < n do
            local chunk, rerr, partial = sock:receive(n - got)
            local piece = chunk or partial
            if piece and #piece > 0 then
                parts[#parts + 1] = piece
                got = got + #piece
            end
            if not chunk then
                if rerr ~= "timeout" then break end          -- closed or error
                if not piece or #piece == 0 then break end   -- timed out, no progress
            end
        end
        return table.concat(parts)
    end

    local header = recv_exact(16)
    local data = header
    if #header == 16 then
        -- The length field is the last four bytes of the header.
        local length = read_uint32_be(header, 13)
        if length and length > 0 and length <= 20000 then
            data = header .. recv_exact(length)
        end
    end
    sock:close()

    if #data == 0 then
        return nil, "no answer from " .. ip
    end

    for _, payload in ipairs(parse_frames(data)) do
        local plaintext = decrypt_payload(payload, key)
        if plaintext then
            local decoded_ok, decoded = pcall(json.decode, plaintext)
            if decoded_ok and type(decoded) == "table" and decoded.dps then
                return decoded.dps
            end
        end
    end
    return nil, "the device answered but no data points could be read"
end

--- Read every data point.
function M.query(ip, device_id, key)
    return request(ip, key, CMD_DP_QUERY, {
        gwId = device_id, devId = device_id, uid = device_id, t = tostring(os.time()),
    }, 1)
end

--- Write one data point. `value` must already have the type the device wants.
function M.set(ip, device_id, key, dp, value)
    local dps = {}
    dps[tostring(dp)] = value
    -- gwId is sent alongside devId and uid to match the query. The cwwsq
    -- feeder writes fine without it, but some Tuya 3.3 devices (e.g. the
    -- ygwsq fish/turtle feeders) only execute the write when gwId is present.
    local result, err = request(ip, key, CMD_CONTROL, {
        gwId = device_id, devId = device_id, uid = device_id, t = tostring(os.time()), dps = dps,
    }, 2)
    -- A write is acknowledged with an empty payload as often as with data,
    -- so "no data points could be read" is not a failure here.
    if result then return result end
    if err and err:find("no data points") then return {} end
    return nil, err
end

function M.describe_unknown(dps)
    -- DP 14 is reported by the device but absent from Tuya's own name map.
    -- Logged on every poll so that the value it takes during a real fault
    -- (an empty hopper, a jam) gets captured instead of guessed at.
    if dps and dps["14"] ~= nil then
        log.debug("undocumented DP 14 = " .. tostring(dps["14"]))
    end
end

return M
