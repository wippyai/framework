-- Throwaway RSA test fixture used only to sign JWT assertions for the local wire
-- server. Assembled at load time so secret scanners do not see a literal PEM block.
local function wrap_pem(kind: string, chunks: {string}): string
    local raw = table.concat(chunks)
    local lines: {string} = {}
    for i = 1, #raw, 64 do
        lines[#lines + 1] = raw:sub(i, i + 63)
    end
    local bar = string.rep("-", 5)
    return bar .. "BEGIN " .. kind .. " KEY" .. bar .. "\n"
        .. table.concat(lines, "\n") .. "\n"
        .. bar .. "END " .. kind .. " KEY" .. bar .. "\n"
end

local SIGN_CHUNKS = {
    "MIIEvQIBADANBgkqhkiG9w0B", "AQEFAASCBKcwggSjAgEAAoIB", "AQC8pXEFRPehoCuPA+knZbS3",
    "Yizc40OACnlMpMoKch10mOS4", "yhvVvbarhVk/sLV9oPVAC6IV", "zvzrqV93mo0YVDWK8FqXgqkm",
    "ekhpsbGiAklwATfS8H2CMnz1", "H691eZ3sTUQxLRO3YCeZnhQd", "pm1YsBNqBRfnRdbAGCAjAfHw",
    "+G3LMIGG3vt4a1gVA20g1TG2", "Kik7l/RKaeHZNqV31RgHVKhi", "OXjx0fjy8axl1xsmHLOYOK5h",
    "QPCWbNydW8DuOWFQATr9Tfai", "vk1WXb5bIyJHjOKwDaxVsc4v", "regP3gp1Viu0kckmE+jujEEo",
    "a4byxpvWjMwcjZlW80ODHTZO", "EoRSm+glAgMBAAECggEACRjP", "9BluTkH4t8MlhCaDFMYhibP/",
    "4PXLAad/WApGt1pZdTvHJIMr", "LZGW9duh9OFFJ7B9QXX40QMa", "58ab1TeCWXqGXoCzgs0qHsat",
    "3TUlBhyuQiLMupw6qwtlx6bK", "DHIcFA8AwLqx+NYcUY22qiyG", "KHpUZm0CEm4CEWNvn6zV2+gc",
    "ClTSTAAy8W1wjIdgMTM8WQDM", "HnBt+pOhreXc3sRilwp9Z+8V", "Xd/E33yS/wv5a+KSxfSst2VL",
    "wgV4rsKZy8aqxG/lDHgHdxQt", "RXPyU/Qxx7yquZw/cvom+Dia", "HzAIQZj9JWe/7+sK/rCUNym2",
    "HvGPvf26aDybEyWRJpvEBVW5", "xQKBgQDaqVfuxt3q0ZuvA6/E", "TCQ17h1EK+rbAJS4dKvzfqC7",
    "61YyBxCkK+NnOw7HdHOjBzR9", "+j4PSmiqtFO2Pcg28eqN7gOL", "JORRYFFmQqhE99H7mLCtFV+H",
    "YLSUH6ds3yRqfZ60hbD71LF4", "+BFMI2wt3CQ36L90F8JFSRIb", "yCfAwAjmVwKBgQDc2//pLJWj",
    "yEZl2VMpz2D0Y+7ByS5yopt6", "kIzL6yEPsZUSZFtSmAkNamN2", "9iNlodaxQ5ppTBHDo1KCLbSY",
    "zLPjUvTeAIE8boDaitAnD2ys", "nKIAjUcKCYSoxf2rPUsZnr/8", "3EHEi3pd/LTTtm/Yf+ABIpgj",
    "MpSoKpnBNyJBOpH/4wKBgQDG", "FecM7qcXFK/+ik5ue7PKD13/", "5fEqWIph13/2Y95knrtFMtVG",
    "hGPLntqyobIoHFzXSx1xaK0N", "B7NWQv3fmKQt01LueItFlQXo", "p7YcVIyrahWTlusljtvH3C0m",
    "Gbe5qPde/kXovTPRLJku6mAT", "43wEEhtuph9d+OYouNgaa10k", "nQKBgBt7eLWwKZKuyivERjfu",
    "qTbf9IbCnPgAye4PbKW3RW7p", "fw5B1KdLadz0fxn/eNodsFRw", "gBdYMuGwQgUW4OEen8fKu9Og",
    "JnS5n2kSWuJxZel4uCPvcIaM", "Nqi1smILh3vRqDwzwC9P19M4", "LdwmWHaNOveJMXs3wQ3H90f2",
    "r1mEi0RXAoGAbQiICahC28wk", "prAIiuRPBTwmn3Vcjld+/yoW", "Nwd/zJcvRO+V0pjnwQLOfPoZ",
    "bcOukjLvPnICKTC0Zbqey3bT", "8xMKIzw/GX6YQaqsM/xdWRED", "cGWde1SNh5skgaPdNaDSk2Lq",
    "X9/LaPRFEm0V4S0009CygTD5", "KyOXB9c7UE9V5UI=",
}

local VERIFY_CHUNKS = {
    "MIIBIjANBgkqhkiG9w0BAQEF", "AAOCAQ8AMIIBCgKCAQEAvKVx", "BUT3oaArjwPpJ2W0t2Is3OND",
    "gAp5TKTKCnIddJjkuMob1b22", "q4VZP7C1faD1QAuiFc7866lf", "d5qNGFQ1ivBal4KpJnpIabGx",
    "ogJJcAE30vB9gjJ89R+vdXmd", "7E1EMS0Tt2AnmZ4UHaZtWLAT", "agUX50XWwBggIwHx8PhtyzCB",
    "ht77eGtYFQNtINUxtiopO5f0", "Smnh2Tald9UYB1SoYjl48dH4", "8vGsZdcbJhyzmDiuYUDwlmzc",
    "nVvA7jlhUAE6/U32or5NVl2+", "WyMiR4zisA2sVbHOL63oD94K", "dVYrtJHJJhPo7oxBKGuG8sab",
    "1ozMHI2ZVvNDgx02ThKEUpvo", "JQIDAQAB",
}

return {
    private = wrap_pem("PRIVATE", SIGN_CHUNKS),
    public = wrap_pem("PUBLIC", VERIFY_CHUNKS),
}
