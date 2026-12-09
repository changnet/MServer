-- 全局数据接口

__global_memory  = __global_memory or {}
__global_storage  = __global_storage or {}

local DataShard = require "data.data_shard"

local sid
local query_keys
local is_storage = WORKER[LOCAL_TYPE].storage

local GLOBAL_KEY = "global"
local VERSION = Startup.code_version()
local DB_OPTS = {json = true, delsert = true, transaction = false}

-- 缩容闸门：16 小时内只尝试一次，避免临界值反复试算又失败
local SHRINK_INTERVAL = 16 * 3600

-- 创建一块存储空间，不存库
-- @param key 存储空间key
-- @param initializer 存储空间初始化时默认值或者函数
function memory(key, initializer)
    local object = __global_memory[key]
    if not object then
        if type(initializer) == "function" then
            object = initializer()
        else
            object = initializer or {}
        end

        __global_memory[key] = object
    end

    return object
end

-- 创建一块存储空间，定时自动存库，按worker区分
-- @param key string 存储空间 key
-- @param initializer 初始值或初始化函数
-- @param opts table|nil {save_key = string, key_depth = number, min_shards = number}
--   save_key 省略或为 "global" 时按 storage key 打包存一条记录；
--   数据量大的要独立一个 save_key，此时 data 就是业务 table 本身
--   min_shards 为最小分片数量，默认 1，首次启动即按它分片
-- @return table|nil 业务直接使用的 object
function storage(key, initializer, opts)
    -- 很多线程没有全局数据，但会统一加载这个文件
    if not is_storage then return end

    if opts ~= nil and "table" ~= type(opts) then
        eprint("global_data invalid opts", tostring(key), type(opts))
        error("invalid storage opts")
    end
    opts = opts or {}

    local save_key = opts.save_key or GLOBAL_KEY
    local key_depth = opts.key_depth or 1
    local min_shards = opts.min_shards or 1
    -- 入参校验：分片参数必须是正整数，不静默兜底
    if "number" ~= type(key_depth) or key_depth < 1 or key_depth % 1 ~= 0
        or "number" ~= type(min_shards) or min_shards < 1
        or min_shards % 1 ~= 0
    then
        eprint("global_data invalid shard opts", tostring(key),
            tostring(key_depth), tostring(min_shards))
        error("invalid shard opts")
    end

    local rec = __global_storage[save_key]
    if not rec then
        -- 通用组的 object 按 storage key 索引，独占组的 object 就是业务 table
        local object
        if type(initializer) == "function" then
            object = initializer()
        else
            object = initializer or {}
        end

        rec = {
            version = VERSION,
            object = object,
            manifest = {
                shards = min_shards,          -- 分片数量
                key_depth = key_depth,        -- 分片key深度
                min_shards = min_shards,      -- 最小分片数量
            },
        }
        __global_storage[save_key] = rec
    else
        -- 多个地方声明了同一个storage
        assert(VERSION ~= rec.version)
        -- 一些参数可能会热更：分片策略变更，分片数量要重新推导
        if rec.manifest.key_depth ~= key_depth
            or rec.manifest.min_shards ~= min_shards
        then
            rec.manifest.shards = min_shards
            rec.manifest.key_depth = key_depth
            rec.manifest.min_shards = min_shards
        end
    end

    return rec.object
end

local function load_one(save_key)
    print("loading data:", save_key, "...")

    local rec = __global_storage[save_key]
    query_keys[6] = save_key
    -- 不传 ikey：禁止逐行还原数字 key，合并成完整表后统一还原一次
    local e, rows = Call[DATA_ADDR].DataMgr.load("global_data", query_keys)
    if e ~= 0 then
        eprint("load global_data error", e, save_key)
        return
    end

    if 0 == #rows then return true end -- 新服没有数据

    -- key_depth 从行字段恢复，并校验各行一致
    local depth = rows[1].key_depth
    for i = 2, #rows do
        if rows[i].key_depth ~= depth then
            eprint("global_data key_depth mismatch",
                save_key, depth, rows[i].key_depth)
            error("key_depth mismatch")
        end
    end

    -- 逐片解码，按 index 升序合并（MongoDB.find 不保证返回顺序）
    local shards = {}
    for i = 1, #rows do
        local row = rows[i]
        local index = row.index

        local data = row.data
        shards[#shards + 1] = {index = index, data = data}
    end

    -- 原地清空 object，保住 storage() 已返回给业务的引用
    local object = rec.object
    table.clear(object)
    for _, shard in ipairs(shards) do
        DataShard.merge_shard(object, shard.data, depth, save_key)
    end
    -- 合并成完整表后，只对整表还原一次数字 key
    sys.restore_table(object)

    -- 如果分片策略没变，则记住分片数量。变了就要重新推导
    -- 从库里恢复的上轮片数不能低于配置的最小分片
    if rec.manifest.key_depth == depth then
        rec.manifest.shards = math.max(#shards, rec.manifest.min_shards)
    end

    return true
end

--[[
    起服时，需要用注册过来的key加载数据，这说明文件加载的时候，是不能执行业务逻辑的
    业务逻辑如果要初始化应该放SCRIPT_LOADED事件
]]
local function load_storage(retry)
    if retry then
        print("loading data:",
            query_keys and query_keys[6] or "unknow global data")
        return false
    end

    local keys = table.keys(__global_storage)

    -- 保持加载顺序一致，避免每次日志都不一样，眼都看瞎
    table.sort(keys)

    for _, key in ipairs(keys) do
        if not load_one(key) then return false end
    end

    return true
end

local function save_one(save_key)
    print("saving data:", save_key, "...")

    local rec = __global_storage[save_key]
    local object = rec.object
    local manifest = rec.manifest
    local depth = manifest.key_depth
    query_keys[6] = save_key

    -- 从上一次的片数起步，按本次数据体积决定扩缩容
    -- 缩容闸门只在内存：16 小时内（含试算失败）只尝试一次
    local now = Engine.time()
    local allow_shrink = not manifest.shrink_tm
        or now >= manifest.shrink_tm
    local n, datas, shrink_tried = DataShard.resolve(object, depth,
        manifest.shards, save_key, nil,
        {min_shards = manifest.min_shards, allow_shrink = allow_shrink})

    local shards = {}
    for i = 1, n do
        shards[i] = {index = i, key_depth = depth, data = datas[i]}
    end

    -- 一次 RPC 提交全部 N 片：按不含 index 的前缀删全部旧片，再插入新片
    local e = Call[DATA_ADDR].DataMgr.save_bulk("global_data", query_keys,
        shards, DB_OPTS)
    if 0 ~= e then
        eprint("save global data error", save_key, e)
        -- 已有兜底：一个 key 一个完整表文件，写完整 object、不分片
        Json.save(string.format("%s_%s", LOCAL_NAME, save_key), object)
        return -- 失败时不更新 manifest.shards
    end

    manifest.shards = n
    -- 只有保存成功后才冷却：失败时下一轮保存仍可重试缩容
    if shrink_tried then manifest.shrink_tm = now + SHRINK_INTERVAL end
end

local function save_storage()
    local keys = table.keys(__global_storage)

    table.sort(keys)
    for _, key in ipairs(keys) do
        save_one(key)
    end

    query_keys = nil
end

local this = memory("global_data")

local function timer_save_storage(now)
    local INTERVAL = 30 * 60

    local next_tm = this.next_tm
    if not next_tm then
        this.next_tm = now + INTERVAL
        return
    elseif now < next_tm then
        return
    end

    local keys = this.keys or table.keys(__global_storage)

    -- 全局数据都比较大，一次只存一个
    local key = keys[ #keys ]
    if key then save_one(key) end
    if #keys <= 1 then
        this.keys = nil
        this.next_tm = now + INTERVAL
    end
end

if is_storage then
    script_loaded(function()
        sid = Engine.get_server_id()
        query_keys = {"sid", sid, "name", LOCAL_NAME, "key"}

        Startup.reg(load_storage, 0)
        Event.reg(EV.MIN_TIMER, timer_save_storage)
        Shutdown.reg({name = "global_data", func = save_storage}, 0xFFFF)
    end)
end
