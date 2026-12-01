-- global_data 分存储的分片算法
local DataShard = {}

--[[

需求
0. 数据量比较多时，需要一个机制自动分片存储
2. 手动指定分片比较麻烦，无法预知数据量。一开始即使数据量很小便会创建大量数据库记录，很难维护。因此不用。
1. 没有精确又高效计算数据大小的方法，调用bson库可精准计算但浪费性能。用json估算，然后用json直接存库，不至于重复encode
2. 理论上可以全部格式化为json字符串，然后按字符串大小拆分存库。但这样数据库只能存二进制数据不好维护
3. 自动分片只能用hash按key分，解决不了单个key里数据量极大的情况。因此做功能的人仍要预先设计好存储

数据分片算法
1. 超始时默认分片数量为1
2. json.encode后只要任意分片大于阈值则分片数量*2
3. 如果超过一半的分片体积小于阈值/2，则表示出现了单个key数据量极大的情况，无法自动分片
4. 如果所有分片体积都小于阈值/2，则尝试把分片数量缩小1/2
5. 数据支持按多层key做hash分片，通过key_depth配置。注意数据结构必须能拆分。下面的例子key_depth=2时a无法拆分，是会报错的
6. ```lua
{
	a = 100,
	[101] = {
		[1] = {},
		[2] = {},
	},
	[201] = {
		[1] = {},
		[2] = {},
	},
}
```
PS：虽然也可以支持混合结构（不拆分就按key_depth=1拆分即可），但是把不同数据结构混合在一起的设计更容易混乱，因此故意不支持。

]]

local type = type
local util = require "engine.util"



-- 64 位 FNV-1a 素数，小于 2^63，字面量安全
local HASH_PRIME = 0x100000001b3

-- 把路径上的一层 key 折成整数；数字与字符串天然走不同的哈希
-- @param k string|number 路径上的一层 key
-- @return integer
local function hash_key(k)
    local t = type(k)
    if t == "number" then return util.hashint(k) end
    if t == "string" then return util.hashstr(k) end

    error("invalid shard key type " .. t)
end

-- 增量混合：一次异或 + 一次整数乘法，不拼字符串、不分配临时表
-- @param h integer 上层累计 hash
-- @param k string|number 当前层 key
-- @return integer 新的累计 hash
local function mix_hash(h, k)
    return (h ~ hash_key(k)) * HASH_PRIME
end

-- 一条完整路径的 hash，顺序敏感，供测试与工具使用
-- @param path table 路径数组
-- @return integer
local function hash_path(path)
    local h = 0
    for i = 1, #path do h = mix_hash(h, path[i]) end
    return h
end

DataShard.hash_key = hash_key
DataShard.mix_hash = mix_hash
DataShard.hash_path = hash_path

-- 分片里的 key 统一用字符串。
-- cjson 会把纯数字 key 的密集 table 编成 json 数组，而 bson 不接受顶层数组；
-- 转成字符串后一定编成 object，加载时由 sys.restore_table 统一还原
-- @param k string|number 业务 key
-- @return string
local function shard_key(k)
    if type(k) == "number" then return tostring(k) end
    return k
end

-- 按 path 在分片里建稀疏子树，叶子整体赋值（不深拷贝）
-- @param shard table 目标分片
-- @param path table 路径数组，长度 depth
-- @param depth number key_depth
-- @param value 叶子值
local function set_path(shard, path, depth, value)
    local node = shard
    for i = 1, depth - 1 do
        local k = shard_key(path[i])
        local sub = node[k]
        if not sub then
            sub = {}
            node[k] = sub
        end
        node = sub
    end
    node[shard_key(path[depth])] = value
end

-- 把 object 按当前片数切成 N 个稀疏子树并 json 编码。
-- 同一个字符串既用于预估大小，也直接作为落库数据，不重复编码
-- @param object table 完整业务 table
-- @param depth number key_depth
-- @param n number 片数
-- @return table datas 每片的 json 字符串
-- @return table sizes 每片字节数
-- @return number max_size 最大片字节数
function DataShard.split(object, depth, n)
    local shards = {}
    for i = 1, n do shards[i] = {} end

    -- 路径数组全程复用，不为每个条目分配临时表
    local path = {}
    local function walk(tbl, level, h)
        for k, v in pairs(tbl) do
            path[level] = k
            local nh = mix_hash(h, k)
            if level < depth then
                walk(v, level + 1, nh)
            else
                local idx = (nh % n) + 1
                set_path(shards[idx], path, depth, v)
            end
        end
    end
    walk(object, 1, 0)

    local datas = {}
    local sizes = {}
    local max_size = 0
    for i = 1, n do
        local str = Json.encode(shards[i])
        datas[i] = str
        sizes[i] = #str
        if #str > max_size then max_size = #str end
    end

    return datas, sizes, max_size
end

-- 把一片稀疏子树合并进目标 table（原地修改）
-- @param dest table 目标
-- @param src table 分片数据
-- @param depth number 剩余路径层数
-- @param save_key string 记录 key，仅用于日志
function DataShard.merge_shard(dest, src, depth, save_key)
    for k, v in pairs(src) do
        if depth > 1 then
            if type(v) ~= "table" then
                eprint("global_data shard path not table", save_key,
                    tostring(k), depth)
                error("invalid shard structure")
            end
            local sub = dest[k]
            if type(sub) ~= "table" then
                sub = {}
                dest[k] = sub
            end
            DataShard.merge_shard(sub, v, depth - 1, save_key)
        else
            -- 同一路径出现在两片，说明分配不稳定，打日志但不静默覆盖
            if dest[k] ~= nil then
                eprint("global_data shard duplicate path", save_key,
                    tostring(k))
            end
            dest[k] = v
        end
    end
end

-- 按体积决定本次保存的片数与数据：扩容 ×2、偏斜停止、缩容试算
-- @param object table 完整业务 table
-- @param depth number key_depth
-- @param n number 起始片数（manifest.shards）
-- @param save_key string 记录 key，仅用于日志
-- @param warn_size number|nil 单片阈值，默认 DB_WARN_SIZE（测试可传小值）
-- @return number 片数
-- @return table datas 每片 json 字符串
function DataShard.resolve(object, depth, n, save_key, warn_size)
    warn_size = warn_size or DB_WARN_SIZE
    local half_warn = warn_size / 2
    local datas, sizes, max_size =
        DataShard.split(object, depth, n, save_key)

    -- 扩容：任一片超过阈值就翻倍，直到全部不超或判定 hash 偏斜
    while max_size > warn_size do
        local small = 0
        for i = 1, n do
            if sizes[i] <= half_warn then small = small + 1 end
        end
        -- 多数片已经很小却仍有一片撑爆：hash 分布不准或单个条目本身超大
        if small * 2 >= n then
            eprint("global_data shard hash skew", save_key, n, depth,
                max_size, warn_size)
            break
        end

        local old_n = n
        n = n * 2
        print("global_data reshard expand", save_key, old_n, n,
            "max_size", max_size, "warn", warn_size)
        datas, sizes, max_size =
            DataShard.split(object, depth, n, save_key)
    end

    -- 缩容：所有片都小于阈值一半时试算减半，试算后仍超限则放弃缩容
    if n >= 2 and max_size <= warn_size then
        local all_small = true
        for i = 1, n do
            if sizes[i] >= half_warn then
                all_small = false
                break
            end
        end
        if all_small then
            local half_n = n // 2
            local t_datas, _, t_max =
                DataShard.split(object, depth, half_n, save_key)
            if t_max <= warn_size then
                print("global_data reshard shrink", save_key, n, half_n,
                    "max_size", t_max, "warn", warn_size)
                n, datas = half_n, t_datas
            end
        end
    end

    return n, datas
end

return DataShard
