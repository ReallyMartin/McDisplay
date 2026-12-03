-- mcsecure.lua
-- Shared security helpers for every McDisplay program (controller,
-- displays, order terminals, pockets). The installer and pairing put it
-- next to each program.
--
--   sha256, hmac (HMAC-SHA256), pbkdf2 (PBKDF2-HMAC-SHA256),
--   randomBytes, equals (constant time), toHex/fromHex,
--   seal/open: signed messages with replay protection.
--
-- Messages are authenticated, not encrypted: anyone can read a menu, but
-- nobody without the key can forge or change one.
--
-- Limits: ComputerCraft has no OS random source, so randomBytes mixes
-- clocks, timing jitter, table addresses and input timings into a hash pool.
-- That is good enough against other players, not against server admins
-- (who can read any computer's files anyway).

local M = {}

local band, bor, bxor, bnot = bit32.band, bit32.bor, bit32.bxor, bit32.bnot
local rrotate, rshift = bit32.rrotate, bit32.rshift
local floor = math.floor
local MOD = 4294967296

M.PBKDF2_ITERATIONS = 3000   -- admin password (stays on the controller); lower if too slow

local function yield()
  os.queueEvent("mcs_yield")
  os.pullEventRaw("mcs_yield")
end

---------------------------------------------------------------------------
-- SHA-256 (FIPS 180-4)
---------------------------------------------------------------------------
local K = {
  0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
  0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
  0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
  0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
  0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
  0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
  0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
  0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
}

local H0 = {
  0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a,
  0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19,
}

local function copyState(H)
  return { H[1], H[2], H[3], H[4], H[5], H[6], H[7], H[8] }
end

local function u32be(n)
  return string.char(band(rshift(n, 24), 255), band(rshift(n, 16), 255),
                     band(rshift(n, 8), 255), band(n, 255))
end

-- Process the 64-byte block of `data` starting at index i into state H
local function compress(H, data, i)
  local w = {}
  for j = 1, 16 do
    local p = i + (j - 1) * 4
    local b1, b2, b3, b4 = data:byte(p, p + 3)
    w[j] = ((b1 * 256 + b2) * 256 + b3) * 256 + b4
  end
  for j = 17, 64 do
    local v15, v2 = w[j - 15], w[j - 2]
    local s0 = bxor(rrotate(v15, 7), rrotate(v15, 18), rshift(v15, 3))
    local s1 = bxor(rrotate(v2, 17), rrotate(v2, 19), rshift(v2, 10))
    w[j] = (w[j - 16] + s0 + w[j - 7] + s1) % MOD
  end

  local a, b, c, d, e, f, g, h = H[1], H[2], H[3], H[4], H[5], H[6], H[7], H[8]
  for j = 1, 64 do
    local S1 = bxor(rrotate(e, 6), rrotate(e, 11), rrotate(e, 25))
    local ch = bxor(band(e, f), band(bnot(e), g))
    local t1 = (h + S1 + ch + K[j] + w[j]) % MOD
    local S0 = bxor(rrotate(a, 2), rrotate(a, 13), rrotate(a, 22))
    local maj = bxor(band(a, b), band(a, c), band(b, c))
    local t2 = (S0 + maj) % MOD
    h, g, f, e = g, f, e, (d + t1) % MOD
    d, c, b, a = c, b, a, (t1 + t2) % MOD
  end

  H[1] = (H[1] + a) % MOD; H[2] = (H[2] + b) % MOD
  H[3] = (H[3] + c) % MOD; H[4] = (H[4] + d) % MOD
  H[5] = (H[5] + e) % MOD; H[6] = (H[6] + f) % MOD
  H[7] = (H[7] + g) % MOD; H[8] = (H[8] + h) % MOD
end

-- Finish hashing `data` into H, where `prefixLen` bytes (a multiple of 64)
-- were already compressed into H
local function finish(H, data, prefixLen)
  local bits = (prefixLen + #data) * 8
  local extra = (64 - (#data + 9) % 64) % 64
  data = data .. "\128" .. string.rep("\0", extra)
    .. u32be(floor(bits / MOD)) .. u32be(bits % MOD)
  for i = 1, #data, 64 do compress(H, data, i) end
  return u32be(H[1]) .. u32be(H[2]) .. u32be(H[3]) .. u32be(H[4])
    .. u32be(H[5]) .. u32be(H[6]) .. u32be(H[7]) .. u32be(H[8])
end

-- Raw 32-byte digest
function M.sha256(data)
  return finish(copyState(H0), data, 0)
end

---------------------------------------------------------------------------
-- HMAC-SHA256 (RFC 2104), with the padded key blocks pre-compressed
---------------------------------------------------------------------------
local function xorBlock(key, c)
  local t = {}
  for i = 1, 64 do t[i] = string.char(bxor(key:byte(i), c)) end
  return table.concat(t)
end

local function hmacPrep(key)
  if #key > 64 then key = M.sha256(key) end
  key = key .. string.rep("\0", 64 - #key)
  local inner, outer = copyState(H0), copyState(H0)
  compress(inner, xorBlock(key, 0x36), 1)
  compress(outer, xorBlock(key, 0x5c), 1)
  return { inner = inner, outer = outer }
end

local function hmacWith(p, msg)
  local ih = finish(copyState(p.inner), msg, 64)
  return finish(copyState(p.outer), ih, 64)
end

function M.hmac(key, msg)
  return hmacWith(hmacPrep(key), msg)
end

-- PBKDF2-HMAC-SHA256 with a 32-byte result
function M.pbkdf2(password, salt, iterations)
  local p = hmacPrep(password)
  local u = hmacWith(p, salt .. "\0\0\0\1")
  local t = { u:byte(1, 32) }
  for i = 2, iterations do
    u = hmacWith(p, u)
    for j = 1, 32 do t[j] = bxor(t[j], u:byte(j)) end
    if i % 50 == 0 then yield() end
  end
  return string.char(table.unpack(t))
end

---------------------------------------------------------------------------
-- Helpers
---------------------------------------------------------------------------
function M.toHex(s)
  return (s:gsub(".", function(c) return string.format("%02x", c:byte()) end))
end

function M.fromHex(h)
  if type(h) ~= "string" or #h % 2 == 1 or h:find("[^%x]") then return nil end
  return (h:gsub("%x%x", function(x) return string.char(tonumber(x, 16)) end))
end

-- Constant-time comparison
function M.equals(a, b)
  if type(a) ~= "string" or type(b) ~= "string" or #a ~= #b then return false end
  local r = 0
  for i = 1, #a do r = bor(r, bxor(a:byte(i), b:byte(i))) end
  return r == 0
end

---------------------------------------------------------------------------
-- Randomness: a hash pool fed with whatever unpredictable input exists
---------------------------------------------------------------------------
local pool = M.sha256(tostring(os.epoch("utc")) .. tostring({}) .. os.getComputerID())
local counter, seeded = 0, false

-- Mix more input into the pool (e.g. the time of every key press)
function M.addEntropy(s)
  pool = M.hmac(pool, tostring(s) .. "|" .. os.epoch("utc") .. "|" .. os.clock())
end

local function seed()
  local parts = {}
  for i = 1, 64 do
    yield()
    parts[i] = os.epoch("utc") .. ":" .. os.clock() .. ":" .. tostring({})
      .. ":" .. math.random(0, 2147483646)
  end
  M.addEntropy(table.concat(parts, "|"))
  seeded = true
end

function M.randomBytes(n)
  if not seeded then seed() end
  local out = {}
  for i = 1, math.ceil(n / 32) do
    counter = counter + 1
    out[i] = M.hmac(pool, "out|" .. counter .. "|" .. os.epoch("utc"))
  end
  pool = M.hmac(pool, "next|" .. counter)
  return table.concat(out):sub(1, n)
end

---------------------------------------------------------------------------
-- Passwords
---------------------------------------------------------------------------
-- New admin record { salt, iter, hash } (hex strings) for a password
function M.newPassword(password)
  local salt = M.randomBytes(16)
  local iter = M.PBKDF2_ITERATIONS
  return { salt = M.toHex(salt), iter = iter, hash = M.toHex(M.pbkdf2(password, salt, iter)) }
end

function M.checkPassword(admin, password)
  if type(admin) ~= "table" then return false end
  local salt = M.fromHex(admin.salt)
  local iter = tonumber(admin.iter)
  if not salt or not iter or iter < 1 then return false end
  return M.equals(M.toHex(M.pbkdf2(password, salt, iter)), admin.hash)
end

---------------------------------------------------------------------------
-- Keys stored encrypted with a password (pocket computers, whose files
-- anyone holding them can read)
--
-- The 32-byte key is XORed with PBKDF2(password, salt). Each wrapping uses a
-- fresh salt and protects exactly one key, so the PBKDF2 output is used only
-- once. `check` lets a wrong password be detected without revealing the key.
---------------------------------------------------------------------------
M.WRAP_ITERATIONS = 3000

local function xorBytes(a, b)
  local t = {}
  for i = 1, #a do t[i] = string.char(bxor(a:byte(i), b:byte(i))) end
  return table.concat(t)
end

function M.wrapKey(key, password)
  local salt = M.randomBytes(16)
  local iter = M.WRAP_ITERATIONS
  local pad = M.pbkdf2(password, salt, iter)
  return {
    salt  = M.toHex(salt),
    iter  = iter,
    data  = M.toHex(xorBytes(key, pad)),
    check = M.toHex(M.hmac(key, "mcpocket-check")),
  }
end

-- Returns the key, or nil for a wrong password or damaged data
function M.unwrapKey(w, password)
  if type(w) ~= "table" then return nil end
  local salt, data, iter = M.fromHex(w.salt), M.fromHex(w.data), tonumber(w.iter)
  if not salt or not data or #data ~= 32 or not iter or iter < 1 then return nil end
  local key = xorBytes(data, M.pbkdf2(password, salt, iter))
  if not M.equals(M.toHex(M.hmac(key, "mcpocket-check")), w.check) then return nil end
  return key
end

---------------------------------------------------------------------------
-- Key rotation over the air
--
-- The new key travels XORed with HMAC(current key, "mcrekey|" .. nonce),
-- a pad only holders of the current key can compute; a fresh random nonce
-- per offer keeps every pad different. `check` proves the result is right.
-- (Someone who already has the current key and listens at that moment
-- learns the new one too: for a stolen key, pair again by disk.)
---------------------------------------------------------------------------
function M.rekeyOffer(oldKey, newKey)
  local nonce = M.randomBytes(16)
  return {
    nonce = M.toHex(nonce),
    data  = M.toHex(xorBytes(newKey, M.hmac(oldKey, "mcrekey|" .. nonce))),
    check = M.toHex(M.hmac(newKey, "mcrekey-check|" .. nonce)),
  }
end

-- The new key from an offer, or nil when it is damaged or not for this key
function M.rekeyAccept(oldKey, o)
  if type(o) ~= "table" then return nil end
  local nonce, data = M.fromHex(o.nonce), M.fromHex(o.data)
  if not nonce or #nonce ~= 16 or not data or #data ~= 32 then return nil end
  local key = xorBytes(data, M.hmac(oldKey, "mcrekey|" .. nonce))
  if not M.equals(M.toHex(M.hmac(key, "mcrekey-check|" .. nonce)), o.check) then return nil end
  return key
end

---------------------------------------------------------------------------
-- Signed messages
--
-- Envelope: { v = 1, name = <device name>, body = <serialized table>,
--             mac = hex(HMAC(key, name .. "|" .. body)) }
-- The body holds `dir` ("c2d" controller->display/terminal, "d2c" back,
-- "c2p" controller->pocket, "p2c" back)
-- and `seq`, a number that only grows and stays close to the current time.
-- Receivers drop anything with a bad MAC, the wrong direction, a seq not
-- above the last one seen, or a seq more than 60 s away from now.
---------------------------------------------------------------------------
local lastSent = 0
local MAX_AGE = 60000

function M.seal(key, name, dir, msg)
  lastSent = math.max(lastSent + 1, os.epoch("utc"))
  msg.dir, msg.seq = dir, lastSent
  -- Compact (no indentation): less to sign and to send. Older CC versions
  -- without the option get the normal form.
  local ok, body = pcall(textutils.serialize, msg, { compact = true })
  if not ok then body = textutils.serialize(msg) end
  return { v = 1, name = name, body = body, mac = M.toHex(M.hmac(key, name .. "|" .. body)) }
end

-- Returns the message table, or nil and a reason
function M.open(key, env, dir, lastSeq)
  if type(env) ~= "table" or env.v ~= 1 or type(env.name) ~= "string"
      or type(env.body) ~= "string" or type(env.mac) ~= "string"
      or #env.body > 262144 then
    return nil, "malformed"
  end
  local mac = M.toHex(M.hmac(key, env.name .. "|" .. env.body))
  if not M.equals(mac, env.mac) then return nil, "bad signature" end
  local msg = textutils.unserialize(env.body)
  if type(msg) ~= "table" or msg.dir ~= dir or type(msg.seq) ~= "number" then
    return nil, "bad body"
  end
  if msg.seq <= (lastSeq or 0) or math.abs(msg.seq - os.epoch("utc")) > MAX_AGE then
    return nil, "replayed or stale"
  end
  return msg
end

---------------------------------------------------------------------------
-- Self-test with published test vectors, so a broken port fails loudly
---------------------------------------------------------------------------
assert(M.toHex(M.sha256("abc")) ==
  "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
  "mcsecure: SHA-256 self-test failed")
assert(M.toHex(M.sha256("")) ==
  "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855",
  "mcsecure: SHA-256 self-test failed")
assert(M.toHex(M.hmac("Jefe", "what do ya want for nothing?")) ==
  "5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843",
  "mcsecure: HMAC self-test failed")
-- RFC 6070-style PBKDF2-HMAC-SHA256 vector (P="password", S="salt", c=2)
assert(M.toHex(M.pbkdf2("password", "salt", 2)) ==
  "ae4d0c95af6b46d32d0adff928f06dd02a303f8ef3c251dfd6e2d85a95474c43",
  "mcsecure: PBKDF2 self-test failed")

return M
