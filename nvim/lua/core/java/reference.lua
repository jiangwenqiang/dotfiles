-- Java reference input parsing and detection.
-- Handles IDEA `pkg.Type#member`, jdtls dot FQNs, path:line[:col] inputs,
-- nested `$`/dot type segments, and parameter-list stripping.

local M = {}

local KNOWN_EXTENSIONS = {
  java = true,
  xml = true,
  json = true,
  toml = true,
  yaml = true,
  yml = true,
  properties = true,
  md = true,
  txt = true,
  lua = true,
  sh = true,
  py = true,
  js = true,
  ts = true,
  css = true,
  html = true,
  lock = true,
}

local function trim(s)
  return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

function M.trim(s)
  if type(s) ~= "string" then
    return ""
  end
  s = trim(s)
  local first, last = s:sub(1, 1), s:sub(-1)
  if #s >= 2 and ((first == "`" and last == "`") or (first == '"' and last == '"') or (first == "'" and last == "'")) then
    s = trim(s:sub(2, -2))
  end
  return s
end

-- Java identifier Unicode categories (Unicode letter/number/currency/
-- connector/combining categories; excluding emoji and symbol blocks). Ranges
-- are generated from Unicode categories so decimal digits are allowed only in
-- identifier-part positions, never as a segment start.
local function parse_ranges(spec)
  local out = {}
  for a, b in spec:gmatch("(%x+)%-(%x+)") do
    out[#out + 1] = { tonumber(a, 16), tonumber(b, 16) }
  end
  return out
end

local IDENT_START_RANGES = parse_ranges([[
00a2-00a5 00aa-00aa 00b5-00b5 00ba-00ba 00c0-00d6 00d8-00f6 00f8-02c1 02c6-02d1 02e0-02e4
02ec-02ec 02ee-02ee 0370-0374 0376-0377 037a-037d 037f-037f 0386-0386 0388-038a 038c-038c
038e-03a1 03a3-03f5 03f7-0481 048a-052f 0531-0556 0559-0559 0560-0588 058f-058f 05d0-05ea
05ef-05f2 060b-060b 0620-064a 066e-066f 0671-06d3 06d5-06d5 06e5-06e6 06ee-06ef 06fa-06fc
06ff-06ff 0710-0710 0712-072f 074d-07a5 07b1-07b1 07ca-07ea 07f4-07f5 07fa-07fa 07fe-0815
081a-081a 0824-0824 0828-0828 0840-0858 0860-086a 0870-0887 0889-088e 08a0-08c9 0904-0939
093d-093d 0950-0950 0958-0961 0971-0980 0985-098c 098f-0990 0993-09a8 09aa-09b0 09b2-09b2
09b6-09b9 09bd-09bd 09ce-09ce 09dc-09dd 09df-09e1 09f0-09f3 09fb-09fc 0a05-0a0a 0a0f-0a10
0a13-0a28 0a2a-0a30 0a32-0a33 0a35-0a36 0a38-0a39 0a59-0a5c 0a5e-0a5e 0a72-0a74 0a85-0a8d
0a8f-0a91 0a93-0aa8 0aaa-0ab0 0ab2-0ab3 0ab5-0ab9 0abd-0abd 0ad0-0ad0 0ae0-0ae1 0af1-0af1
0af9-0af9 0b05-0b0c 0b0f-0b10 0b13-0b28 0b2a-0b30 0b32-0b33 0b35-0b39 0b3d-0b3d 0b5c-0b5d
0b5f-0b61 0b71-0b71 0b83-0b83 0b85-0b8a 0b8e-0b90 0b92-0b95 0b99-0b9a 0b9c-0b9c 0b9e-0b9f
0ba3-0ba4 0ba8-0baa 0bae-0bb9 0bd0-0bd0 0bf9-0bf9 0c05-0c0c 0c0e-0c10 0c12-0c28 0c2a-0c39
0c3d-0c3d 0c58-0c5a 0c5d-0c5d 0c60-0c61 0c80-0c80 0c85-0c8c 0c8e-0c90 0c92-0ca8 0caa-0cb3
0cb5-0cb9 0cbd-0cbd 0cdd-0cde 0ce0-0ce1 0cf1-0cf2 0d04-0d0c 0d0e-0d10 0d12-0d3a 0d3d-0d3d
0d4e-0d4e 0d54-0d56 0d5f-0d61 0d7a-0d7f 0d85-0d96 0d9a-0db1 0db3-0dbb 0dbd-0dbd 0dc0-0dc6
0e01-0e30 0e32-0e33 0e3f-0e46 0e81-0e82 0e84-0e84 0e86-0e8a 0e8c-0ea3 0ea5-0ea5 0ea7-0eb0
0eb2-0eb3 0ebd-0ebd 0ec0-0ec4 0ec6-0ec6 0edc-0edf 0f00-0f00 0f40-0f47 0f49-0f6c 0f88-0f8c
1000-102a 103f-103f 1050-1055 105a-105d 1061-1061 1065-1066 106e-1070 1075-1081 108e-108e
10a0-10c5 10c7-10c7 10cd-10cd 10d0-10fa 10fc-1248 124a-124d 1250-1256 1258-1258 125a-125d
1260-1288 128a-128d 1290-12b0 12b2-12b5 12b8-12be 12c0-12c0 12c2-12c5 12c8-12d6 12d8-1310
1312-1315 1318-135a 1380-138f 13a0-13f5 13f8-13fd 1401-166c 166f-167f 1681-169a 16a0-16ea
16ee-16f8 1700-1711 171f-1731 1740-1751 1760-176c 176e-1770 1780-17b3 17d7-17d7 17db-17dc
1820-1878 1880-1884 1887-18a8 18aa-18aa 18b0-18f5 1900-191e 1950-196d 1970-1974 1980-19ab
19b0-19c9 1a00-1a16 1a20-1a54 1aa7-1aa7 1b05-1b33 1b45-1b4c 1b83-1ba0 1bae-1baf 1bba-1be5
1c00-1c23 1c4d-1c4f 1c5a-1c7d 1c80-1c8a 1c90-1cba 1cbd-1cbf 1ce9-1cec 1cee-1cf3 1cf5-1cf6
1cfa-1cfa 1d00-1dbf 1e00-1f15 1f18-1f1d 1f20-1f45 1f48-1f4d 1f50-1f57 1f59-1f59 1f5b-1f5b
1f5d-1f5d 1f5f-1f7d 1f80-1fb4 1fb6-1fbc 1fbe-1fbe 1fc2-1fc4 1fc6-1fcc 1fd0-1fd3 1fd6-1fdb
1fe0-1fec 1ff2-1ff4 1ff6-1ffc 203f-2040 2054-2054 2071-2071 207f-207f 2090-209c 20a0-20c0
2102-2102 2107-2107 210a-2113 2115-2115 2119-211d 2124-2124 2126-2126 2128-2128 212a-212d
212f-2139 213c-213f 2145-2149 214e-214e 2160-2188 2c00-2ce4 2ceb-2cee 2cf2-2cf3 2d00-2d25
2d27-2d27 2d2d-2d2d 2d30-2d67 2d6f-2d6f 2d80-2d96 2da0-2da6 2da8-2dae 2db0-2db6 2db8-2dbe
2dc0-2dc6 2dc8-2dce 2dd0-2dd6 2dd8-2dde 2e2f-2e2f 3005-3007 3021-3029 3031-3035 3038-303c
3041-3096 309d-309f 30a1-30fa 30fc-30ff 3105-312f 3131-318e 31a0-31bf 31f0-31ff 3400-4dbf
4e00-a48c a4d0-a4fd a500-a60c a610-a61f a62a-a62b a640-a66e a67f-a69d a6a0-a6ef a717-a71f
a722-a788 a78b-a7cd a7d0-a7d1 a7d3-a7d3 a7d5-a7dc a7f2-a801 a803-a805 a807-a80a a80c-a822
a838-a838 a840-a873 a882-a8b3 a8f2-a8f7 a8fb-a8fb a8fd-a8fe a90a-a925 a930-a946 a960-a97c
a984-a9b2 a9cf-a9cf a9e0-a9e4 a9e6-a9ef a9fa-a9fe aa00-aa28 aa40-aa42 aa44-aa4b aa60-aa76
aa7a-aa7a aa7e-aaaf aab1-aab1 aab5-aab6 aab9-aabd aac0-aac0 aac2-aac2 aadb-aadd aae0-aaea
aaf2-aaf4 ab01-ab06 ab09-ab0e ab11-ab16 ab20-ab26 ab28-ab2e ab30-ab5a ab5c-ab69 ab70-abe2
ac00-d7a3 d7b0-d7c6 d7cb-d7fb f900-fa6d fa70-fad9 fb00-fb06 fb13-fb17 fb1d-fb1d fb1f-fb28
fb2a-fb36 fb38-fb3c fb3e-fb3e fb40-fb41 fb43-fb44 fb46-fbb1 fbd3-fd3d fd50-fd8f fd92-fdc7
fdf0-fdfc fe33-fe34 fe4d-fe4f fe69-fe69 fe70-fe74 fe76-fefc ff04-ff04 ff21-ff3a ff3f-ff3f
ff41-ff5a ff66-ffbe ffc2-ffc7 ffca-ffcf ffd2-ffd7 ffda-ffdc ffe0-ffe1 ffe5-ffe6 10000-1000b
1000d-10026 10028-1003a 1003c-1003d 1003f-1004d 10050-1005d 10080-100fa 10140-10174
10280-1029c 102a0-102d0 10300-1031f 1032d-1034a 10350-10375 10380-1039d 103a0-103c3
103c8-103cf 103d1-103d5 10400-1049d 104b0-104d3 104d8-104fb 10500-10527 10530-10563
10570-1057a 1057c-1058a 1058c-10592 10594-10595 10597-105a1 105a3-105b1 105b3-105b9
105bb-105bc 105c0-105f3 10600-10736 10740-10755 10760-10767 10780-10785 10787-107b0
107b2-107ba 10800-10805 10808-10808 1080a-10835 10837-10838 1083c-1083c 1083f-10855
10860-10876 10880-1089e 108e0-108f2 108f4-108f5 10900-10915 10920-10939 10980-109b7
109be-109bf 10a00-10a00 10a10-10a13 10a15-10a17 10a19-10a35 10a60-10a7c 10a80-10a9c
10ac0-10ac7 10ac9-10ae4 10b00-10b35 10b40-10b55 10b60-10b72 10b80-10b91 10c00-10c48
10c80-10cb2 10cc0-10cf2 10d00-10d23 10d4a-10d65 10d6f-10d85 10e80-10ea9 10eb0-10eb1
10ec2-10ec4 10f00-10f1c 10f27-10f27 10f30-10f45 10f70-10f81 10fb0-10fc4 10fe0-10ff6
11003-11037 11071-11072 11075-11075 11083-110af 110d0-110e8 11103-11126 11144-11144
11147-11147 11150-11172 11176-11176 11183-111b2 111c1-111c4 111da-111da 111dc-111dc
11200-11211 11213-1122b 1123f-11240 11280-11286 11288-11288 1128a-1128d 1128f-1129d
1129f-112a8 112b0-112de 11305-1130c 1130f-11310 11313-11328 1132a-11330 11332-11333
11335-11339 1133d-1133d 11350-11350 1135d-11361 11380-11389 1138b-1138b 1138e-1138e
11390-113b5 113b7-113b7 113d1-113d1 113d3-113d3 11400-11434 11447-1144a 1145f-11461
11480-114af 114c4-114c5 114c7-114c7 11580-115ae 115d8-115db 11600-1162f 11644-11644
11680-116aa 116b8-116b8 11700-1171a 11740-11746 11800-1182b 118a0-118df 118ff-11906
11909-11909 1190c-11913 11915-11916 11918-1192f 1193f-1193f 11941-11941 119a0-119a7
119aa-119d0 119e1-119e1 119e3-119e3 11a00-11a00 11a0b-11a32 11a3a-11a3a 11a50-11a50
11a5c-11a89 11a9d-11a9d 11ab0-11af8 11bc0-11be0 11c00-11c08 11c0a-11c2e 11c40-11c40
11c72-11c8f 11d00-11d06 11d08-11d09 11d0b-11d30 11d46-11d46 11d60-11d65 11d67-11d68
11d6a-11d89 11d98-11d98 11ee0-11ef2 11f02-11f02 11f04-11f10 11f12-11f33 11fb0-11fb0
11fdd-11fe0 12000-12399 12400-1246e 12480-12543 12f90-12ff0 13000-1342f 13441-13446
13460-143fa 14400-14646 16100-1611d 16800-16a38 16a40-16a5e 16a70-16abe 16ad0-16aed
16b00-16b2f 16b40-16b43 16b63-16b77 16b7d-16b8f 16d40-16d6c 16e40-16e7f 16f00-16f4a
16f50-16f50 16f93-16f9f 16fe0-16fe1 16fe3-16fe3 17000-187f7 18800-18cd5 18cff-18d08
1aff0-1aff3 1aff5-1affb 1affd-1affe 1b000-1b122 1b132-1b132 1b150-1b152 1b155-1b155
1b164-1b167 1b170-1b2fb 1bc00-1bc6a 1bc70-1bc7c 1bc80-1bc88 1bc90-1bc99 1d400-1d454
1d456-1d49c 1d49e-1d49f 1d4a2-1d4a2 1d4a5-1d4a6 1d4a9-1d4ac 1d4ae-1d4b9 1d4bb-1d4bb
1d4bd-1d4c3 1d4c5-1d505 1d507-1d50a 1d50d-1d514 1d516-1d51c 1d51e-1d539 1d53b-1d53e
1d540-1d544 1d546-1d546 1d54a-1d550 1d552-1d6a5 1d6a8-1d6c0 1d6c2-1d6da 1d6dc-1d6fa
1d6fc-1d714 1d716-1d734 1d736-1d74e 1d750-1d76e 1d770-1d788 1d78a-1d7a8 1d7aa-1d7c2
1d7c4-1d7cb 1df00-1df1e 1df25-1df2a 1e030-1e06d 1e100-1e12c 1e137-1e13d 1e14e-1e14e
1e290-1e2ad 1e2c0-1e2eb 1e2ff-1e2ff 1e4d0-1e4eb 1e5d0-1e5ed 1e5f0-1e5f0 1e7e0-1e7e6
1e7e8-1e7eb 1e7ed-1e7ee 1e7f0-1e7fe 1e800-1e8c4 1e900-1e943 1e94b-1e94b 1ecb0-1ecb0
1ee00-1ee03 1ee05-1ee1f 1ee21-1ee22 1ee24-1ee24 1ee27-1ee27 1ee29-1ee32 1ee34-1ee37
1ee39-1ee39 1ee3b-1ee3b 1ee42-1ee42 1ee47-1ee47 1ee49-1ee49 1ee4b-1ee4b 1ee4d-1ee4f
1ee51-1ee52 1ee54-1ee54 1ee57-1ee57 1ee59-1ee59 1ee5b-1ee5b 1ee5d-1ee5d 1ee5f-1ee5f
1ee61-1ee62 1ee64-1ee64 1ee67-1ee6a 1ee6c-1ee72 1ee74-1ee77 1ee79-1ee7c 1ee7e-1ee7e
1ee80-1ee89 1ee8b-1ee9b 1eea1-1eea3 1eea5-1eea9 1eeab-1eebb 20000-2a6df 2a700-2b739
2b740-2b81d 2b820-2cea1 2ceb0-2ebe0 2ebf0-2ee5d 2f800-2fa1d 30000-3134a 31350-323af
]])

local IDENT_PART_RANGES = parse_ranges([[
7f-9f ad-ad 300-36f 483-487 591-5bd 5bf-5bf 5c1-5c2 5c4-5c5 5c7-5c7 600-605
610-61a 61c-61c 64b-669 670-670 6d6-6dd 6df-6e4 6e7-6e8 6ea-6ed 6f0-6f9 70f-70f
711-711 730-74a 7a6-7b0 7c0-7c9 7eb-7f3 7fd-7fd 816-819 81b-823 825-827 829-82d
859-85b 890-891 897-89f 8ca-903 93a-93c 93e-94f 951-957 962-963 966-96f 981-983
9bc-9bc 9be-9c4 9c7-9c8 9cb-9cd 9d7-9d7 9e2-9e3 9e6-9ef 9fe-9fe a01-a03 a3c-a3c
a3e-a42 a47-a48 a4b-a4d a51-a51 a66-a71 a75-a75 a81-a83 abc-abc abe-ac5 ac7-ac9
acb-acd ae2-ae3 ae6-aef afa-aff b01-b03 b3c-b3c b3e-b44 b47-b48 b4b-b4d b55-b57
b62-b63 b66-b6f b82-b82 bbe-bc2 bc6-bc8 bca-bcd bd7-bd7 be6-bef c00-c04 c3c-c3c
c3e-c44 c46-c48 c4a-c4d c55-c56 c62-c63 c66-c6f c81-c83 cbc-cbc cbe-cc4 cc6-cc8
cca-ccd cd5-cd6 ce2-ce3 ce6-cef cf3-cf3 d00-d03 d3b-d3c d3e-d44 d46-d48 d4a-d4d
d57-d57 d62-d63 d66-d6f d81-d83 dca-dca dcf-dd4 dd6-dd6 dd8-ddf de6-def df2-df3
e31-e31 e34-e3a e47-e4e e50-e59 eb1-eb1 eb4-ebc ec8-ece ed0-ed9 f18-f19 f20-f29
f35-f35 f37-f37 f39-f39 f3e-f3f f71-f84 f86-f87 f8d-f97 f99-fbc fc6-fc6 102b-103e
1040-1049 1056-1059 105e-1060 1062-1064 1067-106d 1071-1074 1082-108d 108f-109d 135d-135f 1712-1715
1732-1734 1752-1753 1772-1773 17b4-17d3 17dd-17dd 17e0-17e9 180b-1819 1885-1886 18a9-18a9 1920-192b
1930-193b 1946-194f 19d0-19d9 1a17-1a1b 1a55-1a5e 1a60-1a7c 1a7f-1a89 1a90-1a99 1ab0-1abd 1abf-1ace
1b00-1b04 1b34-1b44 1b50-1b59 1b6b-1b73 1b80-1b82 1ba1-1bad 1bb0-1bb9 1be6-1bf3 1c24-1c37 1c40-1c49
1c50-1c59 1cd0-1cd2 1cd4-1ce8 1ced-1ced 1cf4-1cf4 1cf7-1cf9 1dc0-1dff 200b-200f 202a-202e 2060-2064
2066-206f 20d0-20dc 20e1-20e1 20e5-20f0 2cef-2cf1 2d7f-2d7f 2de0-2dff 302a-302f 3099-309a a620-a629
a66f-a66f a674-a67d a69e-a69f a6f0-a6f1 a802-a802 a806-a806 a80b-a80b a823-a827 a82c-a82c a880-a881
a8b4-a8c5 a8d0-a8d9 a8e0-a8f1 a8ff-a909 a926-a92d a947-a953 a980-a983 a9b3-a9c0 a9d0-a9d9 a9e5-a9e5
a9f0-a9f9 aa29-aa36 aa43-aa43 aa4c-aa4d aa50-aa59 aa7b-aa7d aab0-aab0 aab2-aab4 aab7-aab8 aabe-aabf
aac1-aac1 aaeb-aaef aaf5-aaf6 abe3-abea abec-abed abf0-abf9 fb1e-fb1e fe00-fe0f fe20-fe2f feff-feff
ff10-ff19 fff9-fffb 101fd-101fd 102e0-102e0 10376-1037a 104a0-104a9 10a01-10a03 10a05-10a06 10a0c-10a0f 10a38-10a3a
10a3f-10a3f 10ae5-10ae6 10d24-10d27 10d30-10d39 10d40-10d49 10d69-10d6d 10eab-10eac 10efc-10eff 10f46-10f50 10f82-10f85
11000-11002 11038-11046 11066-11070 11073-11074 1107f-11082 110b0-110ba 110bd-110bd 110c2-110c2 110cd-110cd 110f0-110f9
11100-11102 11127-11134 11136-1113f 11145-11146 11173-11173 11180-11182 111b3-111c0 111c9-111cc 111ce-111d9 1122c-11237
1123e-1123e 11241-11241 112df-112ea 112f0-112f9 11300-11303 1133b-1133c 1133e-11344 11347-11348 1134b-1134d 11357-11357
11362-11363 11366-1136c 11370-11374 113b8-113c0 113c2-113c2 113c5-113c5 113c7-113ca 113cc-113d0 113d2-113d2 113e1-113e2
11435-11446 11450-11459 1145e-1145e 114b0-114c3 114d0-114d9 115af-115b5 115b8-115c0 115dc-115dd 11630-11640 11650-11659
116ab-116b7 116c0-116c9 116d0-116e3 1171d-1172b 11730-11739 1182c-1183a 118e0-118e9 11930-11935 11937-11938 1193b-1193e
11940-11940 11942-11943 11950-11959 119d1-119d7 119da-119e0 119e4-119e4 11a01-11a0a 11a33-11a39 11a3b-11a3e 11a47-11a47
11a51-11a5b 11a8a-11a99 11bf0-11bf9 11c2f-11c36 11c38-11c3f 11c50-11c59 11c92-11ca7 11ca9-11cb6 11d31-11d36 11d3a-11d3a
11d3c-11d3d 11d3f-11d45 11d47-11d47 11d50-11d59 11d8a-11d8e 11d90-11d91 11d93-11d97 11da0-11da9 11ef3-11ef6 11f00-11f01
11f03-11f03 11f34-11f3a 11f3e-11f42 11f50-11f5a 13430-13440 13447-13455 1611e-16139 16a60-16a69 16ac0-16ac9 16af0-16af4
16b30-16b36 16b50-16b59 16d70-16d79 16f4f-16f4f 16f51-16f87 16f8f-16f92 16fe4-16fe4 16ff0-16ff1 1bc9d-1bc9e 1bca0-1bca3
1ccf0-1ccf9 1cf00-1cf2d 1cf30-1cf46 1d165-1d169 1d16d-1d182 1d185-1d18b 1d1aa-1d1ad 1d242-1d244 1d7ce-1d7ff 1da00-1da36
1da3b-1da6c 1da75-1da75 1da84-1da84 1da9b-1da9f 1daa1-1daaf 1e000-1e006 1e008-1e018 1e01b-1e021 1e023-1e024 1e026-1e02a
1e08f-1e08f 1e130-1e136 1e140-1e149 1e2ae-1e2ae 1e2ec-1e2f9 1e4ec-1e4f9 1e5ee-1e5ef 1e5f1-1e5fa 1e8d0-1e8d6 1e944-1e94a
1e950-1e959 1fbf0-1fbf9 e0001-e0001 e0020-e007f e0100-e01ef
]])

local function in_ranges(cp, ranges)
  local lo, hi = 1, #ranges
  while lo <= hi do
    local mid = math.floor((lo + hi) / 2)
    local r = ranges[mid]
    if cp < r[1] then
      hi = mid - 1
    elseif cp > r[2] then
      lo = mid + 1
    else
      return true
    end
  end
  return false
end

local function is_ident_start(cp)
  if cp == 95 or cp == 36 then -- _ $
    return true
  end
  if (cp >= 65 and cp <= 90) or (cp >= 97 and cp <= 122) then
    return true
  end
  if cp < 128 then
    return false
  end
  return in_ranges(cp, IDENT_START_RANGES)
end

local function is_ident_part(cp)
  if is_ident_start(cp) then
    return true
  end
  if cp >= 48 and cp <= 57 then
    return true
  end
  -- Java identifier-ignorable controls and Unicode format characters (Cf).
  if (cp >= 0 and cp <= 8) or (cp >= 0x0E and cp <= 0x1B) or (cp >= 0x7F and cp <= 0x9F) then
    return true
  end
  if cp < 128 then
    return false
  end
  return in_ranges(cp, IDENT_PART_RANGES)
end

---Decode UTF-8 into codepoints; return nil on malformed input.
local function decode_utf8(s)
  local cps = {}
  local i = 1
  local n = #s
  while i <= n do
    local b1 = s:byte(i)
    if b1 < 0x80 then
      cps[#cps + 1] = b1
      i = i + 1
    elseif b1 >= 0xC2 and b1 <= 0xDF then
      if i + 1 > n then
        return nil
      end
      local b2 = s:byte(i + 1)
      if b2 < 0x80 or b2 > 0xBF then
        return nil
      end
      cps[#cps + 1] = (b1 - 0xC0) * 64 + (b2 - 0x80)
      i = i + 2
    elseif b1 >= 0xE0 and b1 <= 0xEF then
      if i + 2 > n then
        return nil
      end
      local b2, b3 = s:byte(i + 1, i + 2)
      if b2 < 0x80 or b2 > 0xBF or b3 < 0x80 or b3 > 0xBF then
        return nil
      end
      if (b1 == 0xE0 and b2 < 0xA0) or (b1 == 0xED and b2 > 0x9F) then
        return nil
      end
      cps[#cps + 1] = (b1 - 0xE0) * 4096 + (b2 - 0x80) * 64 + (b3 - 0x80)
      i = i + 3
    elseif b1 >= 0xF0 and b1 <= 0xF4 then
      if i + 3 > n then
        return nil
      end
      local b2, b3, b4 = s:byte(i + 1, i + 3)
      if b2 < 0x80 or b2 > 0xBF or b3 < 0x80 or b3 > 0xBF or b4 < 0x80 or b4 > 0xBF then
        return nil
      end
      if (b1 == 0xF0 and b2 < 0x90) or (b1 == 0xF4 and b2 > 0x8F) then
        return nil
      end
      cps[#cps + 1] = (b1 - 0xF0) * 262144 + (b2 - 0x80) * 4096 + (b3 - 0x80) * 64 + (b4 - 0x80)
      i = i + 4
    else
      return nil
    end
  end
  return cps
end

function M.valid_identifier_segment(seg)
  if type(seg) ~= "string" or seg == "" then
    return false
  end
  local cps = decode_utf8(seg)
  if not cps or #cps == 0 then
    return false
  end
  if not is_ident_start(cps[1]) then
    return false
  end
  for i = 2, #cps do
    if not is_ident_part(cps[i]) then
      return false
    end
  end
  return true
end

---Remove balanced (...) parameter lists from a string.
---Returns cleaned string or nil, err on unbalanced parentheses.
function M.strip_param_lists(s)
  local out = {}
  local i = 1
  while i <= #s do
    local ch = s:sub(i, i)
    if ch == "(" then
      local depth = 1
      local j = i + 1
      while j <= #s and depth > 0 do
        local c = s:sub(j, j)
        if c == "(" then
          depth = depth + 1
        elseif c == ")" then
          depth = depth - 1
        end
        j = j + 1
      end
      if depth ~= 0 then
        return nil, "unbalanced parameter list"
      end
      i = j
    elseif ch == ")" then
      return nil, "unbalanced parameter list"
    else
      out[#out + 1] = ch
      i = i + 1
    end
  end
  return table.concat(out)
end

-- Expand dot-separated segments into possible `$`/literal interpretations.
local function expand_dollar_segment(seg)
  local variants = {}
  if seg == "" then
    return variants
  end
  if not M.valid_identifier_segment(seg) then
    return variants
  end
  variants[#variants + 1] = { seg }
  if seg:find("$", 1, true) then
    local parts = {}
    for part in seg:gmatch("[^$]+") do
      parts[#parts + 1] = part
    end
    if #parts > 1 then
      local ok = true
      for _, part in ipairs(parts) do
        if not M.valid_identifier_segment(part) then
          ok = false
          break
        end
      end
      -- Only treat as nested-type separator when every chunk is non-empty.
      local reconstructed = table.concat(parts, "$")
      if ok and reconstructed == seg then
        variants[#variants + 1] = parts
      end
    end
  end
  return variants
end

local function expand_dot_segments(raw_segments)
  local results = { {} }
  for _, seg in ipairs(raw_segments) do
    local variants = expand_dollar_segment(seg)
    if #variants == 0 then
      return {}
    end
    local next_results = {}
    for _, prefix in ipairs(results) do
      for _, v in ipairs(variants) do
        local combined = {}
        for _, x in ipairs(prefix) do
          combined[#combined + 1] = x
        end
        for _, x in ipairs(v) do
          combined[#combined + 1] = x
        end
        next_results[#next_results + 1] = combined
      end
    end
    results = next_results
    if #results > 128 then
      -- defensive bound; identifiers rarely have many '$'
      for k = 129, #results do
        results[k] = nil
      end
    end
  end
  return results
end

local function parse_path_line(s)
  local path, rest = s:match("^(.+%.java):(.+)$")
  if not path then
    return nil
  end
  local line, col = rest:match("^(%d+):(%d+)$")
  if not line then
    line = rest:match("^(%d+)$")
  end
  if not line then
    return nil, "malformed path:line reference"
  end
  local line_n = tonumber(line)
  if not line_n or line_n < 1 then
    return nil, "line number must be >= 1"
  end
  local col_n
  if col then
    col_n = tonumber(col)
    if not col_n or col_n < 1 then
      return nil, "column number must be >= 1"
    end
  end
  return {
    kind = "file_line",
    raw = s,
    path = path,
    line = line_n,
    col = col_n,
  }
end

local function parse_hash(s)
  local hash = s:find("#", 1, true)
  if not hash then
    return nil
  end
  local type_part = s:sub(1, hash - 1)
  local member_part = s:sub(hash + 1)
  if type_part == "" or member_part == "" then
    return nil, "empty type or member in # reference"
  end
  if member_part:find("#", 1, true) then
    return nil, "multiple '#' in reference"
  end
  local cleaned_member, merr = M.strip_param_lists(member_part)
  if not cleaned_member then
    return nil, merr
  end
  if cleaned_member == "" then
    return nil, "missing member after #"
  end
  if type_part:find("/", 1, true) or type_part:find("%s") then
    return nil, "whitespace or path separator in type"
  end
  if cleaned_member:find("/", 1, true) or cleaned_member:find("%s") then
    return nil, "whitespace or path separator in member"
  end
  if type_part:sub(1, 1) == "." or type_part:sub(-1) == "." or type_part:find("..", 1, true) then
    return nil, "empty type segment"
  end
  local raw_type_segments = {}
  for seg in type_part:gmatch("[^%.]+") do
    raw_type_segments[#raw_type_segments + 1] = seg
  end
  if #raw_type_segments == 0 then
    return nil, "empty type"
  end
  local type_variants = expand_dot_segments(raw_type_segments)
  if #type_variants == 0 then
    return nil, "invalid type segment"
  end
  if cleaned_member:sub(1, 1) == "." or cleaned_member:sub(-1) == "." or cleaned_member:find("..", 1, true) then
    return nil, "empty member segment"
  end
  local member_segments = {}
  for seg in cleaned_member:gmatch("[^%.]+") do
    if not M.valid_identifier_segment(seg) then
      return nil, "invalid member segment"
    end
    member_segments[#member_segments + 1] = seg
  end
  if #member_segments == 0 then
    return nil, "missing member segments"
  end
  return {
    kind = "hash",
    raw = s,
    has_hash = true,
    type_raw_segments = raw_type_segments,
    type_variants = type_variants,
    type_segments = type_variants[1],
    member_segments = member_segments,
  }
end

local function parse_dot(s)
  if s:find("/", 1, true) then
    return nil, "not a reference"
  end
  local cleaned, err = M.strip_param_lists(s)
  if not cleaned then
    return nil, err
  end
  if cleaned == "" then
    return nil, "empty reference"
  end
  if cleaned:find("%s") then
    return nil, "whitespace in reference"
  end
  if cleaned:sub(1, 1) == "." or cleaned:sub(-1) == "." or cleaned:find("..", 1, true) then
    return nil, "empty segment"
  end
  local raw_segments = {}
  for seg in cleaned:gmatch("[^%.]+") do
    raw_segments[#raw_segments + 1] = seg
  end
  if #raw_segments < 2 then
    return nil, "not a qualified reference"
  end
  local variants = expand_dot_segments(raw_segments)
  if #variants == 0 then
    return nil, "invalid identifier segment"
  end
  return {
    kind = "dot",
    raw = s,
    has_hash = false,
    raw_segments = raw_segments,
    variants = variants,
    segments = variants[1],
  }
end

---Parse a reference string. Returns (ref, err). Syntax errors are returned as
---nil, err; this never throws.
function M.parse_input(input)
  local s = M.trim(input or "")
  if s == "" then
    return nil, "empty input"
  end
  local path_ref, perr = parse_path_line(s)
  if path_ref then
    return path_ref
  elseif perr then
    return nil, perr
  end
  if s:find("#", 1, true) then
    return parse_hash(s)
  end
  return parse_dot(s)
end

function M.is_reference(input)
  local s = M.trim(input or "")
  if s == "" then
    return false
  end
  local ref, err = M.parse_input(s)
  if not ref then
    return false
  end
  if ref.kind == "file_line" or ref.kind == "hash" then
    return true
  end
  if ref.kind == "dot" then
    if s:find("/", 1, true) then
      return false
    end
    local last = ref.raw_segments[#ref.raw_segments]
    if KNOWN_EXTENSIONS[last:lower()] then
      return false
    end
    -- Require at least two dot-separated segments in the raw input.
    if #ref.raw_segments < 2 then
      return false
    end
    return true
  end
  return false
end

function M.is_unambiguous_reference(input)
  local s = M.trim(input or "")
  if s == "" then
    return false
  end
  local ref = M.parse_input(s)
  if not ref then
    return false
  end
  return ref.kind == "file_line" or ref.kind == "hash"
end

---Collect unique identifier segments relevant to basename-based lookup.
function M.collect_symbol_segments(ref)
  local set = {}
  local list = {}
  local function add(seg)
    if seg and not set[seg] then
      set[seg] = true
      list[#list + 1] = seg
    end
  end
  if ref.kind == "hash" then
    for _, variant in ipairs(ref.type_variants or {}) do
      for _, seg in ipairs(variant) do
        add(seg)
      end
    end
    for _, seg in ipairs(ref.member_segments or {}) do
      add(seg)
    end
  elseif ref.kind == "dot" then
    for _, variant in ipairs(ref.variants or {}) do
      for _, seg in ipairs(variant) do
        add(seg)
      end
    end
  end
  return list, set
end

return M
