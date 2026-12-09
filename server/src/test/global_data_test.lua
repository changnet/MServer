-- global_data 分存储（分片）单元测试
-- 只测纯逻辑：路径 hash、稀疏子树拆分、深合并、数字 key 还原、扩缩容。
-- 涉及数据库的用例（delsert 范围、存库失败兜底、重启恢复）需要在集成环境验证

local Shard = require "data.data_shard"

-- 深比较：拆分再合并后必须与原表完全一致
local function deep_equal(a, b)
    if type(a) ~= type(b) then return false end
    if type(a) ~= "table" then return a == b end
    for k, v in pairs(a) do
        if not deep_equal(v, b[k]) then return false end
    end
    for k in pairs(b) do
        if nil == a[k] then return false end
    end
    return true
end

-- 模拟加载：逐片解码，合并完所有分片后只对完整表还原一次数字 key
local function load_shards(datas, depth, save_key)
    local object = {}
    for i = 1, #datas do
        Shard.merge_shard(object, Json.decode(datas[i]), depth, save_key)
    end
    sys.restore_table(object)
    return object
end

Test.describe("global_data shard test", function()
    Test.it("path_hash", function()
        -- 顺序敏感、类型区分、确定性
        Test.assert(Shard.hash_path({1, 2}) ~= Shard.hash_path({2, 1}))
        Test.assert(Shard.hash_path({1}) ~= Shard.hash_path({"1"}))
        Test.equal(Shard.hash_path({1, 2}), Shard.hash_path({1, 2}))

        -- 溢出后 hash 可能为负，取模结果仍必须落在 1..N
        for i = 1, 200 do
            local h = Shard.hash_path({i, "k" .. i})
            local idx = (h % 8) + 1
            Test.assert(idx >= 1 and idx <= 8)
        end
    end)

    Test.it("key_depth_1_roundtrip", function()
        -- 通用组：按 storage key 索引，其中含稀疏数字 key
        local object = {
            Durable = {x = 1},
            ikeytest = {[1] = "a", [2] = "b", [99] = "c"},
        }
        local datas, sizes, max_size = Shard.split(object, 1, 1, "global")
        Test.equal(1, #datas)
        Test.equal(#datas[1], sizes[1])
        Test.equal(sizes[1], max_size)
        Test.assert(deep_equal(object, load_shards(datas, 1, "global")))
    end)

    Test.it("key_depth_2_sparse_merge", function()
        -- 第一层只有 2 个 key，按第二层才打得散
        local object = {
            [1] = {[101] = {v = 1}, [102] = {v = 2}, [201] = {v = 3}},
            [2] = {[101] = {v = 4}, [102] = {v = 5}, [201] = {v = 6}},
        }
        local datas = Shard.split(object, 2, 8, "rank")
        Test.equal(8, #datas)

        -- 每片都是保留完整路径前缀的稀疏子树
        local merged = {}
        for _, str in ipairs(datas) do
            local piece = Json.decode(str)
            for _, sub in pairs(piece) do
                -- 带空洞的数字 key table 会被编成 array 并补 null
                if sub ~= Json.null then
                    Test.equal("table", type(sub))
                end
            end
            Shard.merge_shard(merged, piece, 2, "rank")
        end
        sys.restore_table(merged)
        Test.assert(deep_equal(object, merged))
    end)

    Test.it("number_key_restore_once", function()
        -- 数字 key 只在合并成完整表后还原一次，不能出现 "101" 与 101 两份
        local object = {[1] = {[101] = {a = 1}, [102] = {a = 2}}}
        local datas = Shard.split(object, 2, 4, "rank")
        local dest = load_shards(datas, 2, "rank")

        Test.equal("number", type(next(dest)))
        local sub = dest[1]
        Test.equal("table", type(sub))
        Test.equal("number", type(next(sub)))
        Test.equal(2, table.size(sub))
        Test.equal(nil, sub["101"])
        Test.assert(deep_equal(object, dest))
    end)

    Test.it("empty_shard", function()
        -- 片数多于条目数时，空片写 data = {}，合并无副作用
        local object = {A = {x = 1}, B = {x = 2}}
        local datas = Shard.split(object, 1, 8, "global")

        local empty = 0
        for _, str in ipairs(datas) do
            if "{}" == str then empty = empty + 1 end
        end
        Test.assert(empty > 0)
        Test.assert(deep_equal(object, load_shards(datas, 1, "global")))
    end)

    Test.it("split_deterministic", function()
        local object = {}
        for i = 1, 100 do object[i] = {v = i} end
        local a = Shard.split(object, 1, 7, "rank")
        local b = Shard.split(object, 1, 7, "rank")
        for i = 1, 7 do Test.equal(a[i], b[i]) end
    end)

    Test.it("expand_shards", function()
        local object = {}
        for i = 1, 200 do object[i] = {v = string.rep("x", 20)} end

        -- 阈值取小值，强制扩容；片数必须是 2 的幂且所有片不超阈值
        local n, datas = Shard.resolve(object, 1, 1, "rank", 300)
        Test.assert(n > 1)
        Test.equal(0, n % 2)
        Test.equal(n, #datas)
        for _, str in ipairs(datas) do Test.assert(#str <= 300) end
        Test.assert(deep_equal(object, load_shards(datas, 1, "rank")))
    end)

    Test.it("shrink_shards", function()
        local object = {A = {x = 1}, B = {x = 2}}
        -- 起始 8 片，所有片远小于阈值一半，试算 4 片仍不超限则缩容
        local n, datas = Shard.resolve(object, 1, 8, "global", 100000)
        Test.equal(4, n)
        Test.equal(4, #datas)
        Test.assert(deep_equal(object, load_shards(datas, 1, "global")))
    end)

    Test.it("min_shards_floor", function()
        local object = {}
        for i = 1, 20 do object[i] = {v = i} end

        -- 首次即按最小分片数量分，不再从 1 片起步
        local n, datas = Shard.resolve(object, 1, 1, "rank", 100000,
            {min_shards = 4})
        Test.equal(4, n)
        Test.equal(4, #datas)
        Test.assert(deep_equal(object, load_shards(datas, 1, "rank")))

        -- 缩容不能低于下限
        local n2, datas2 = Shard.resolve(object, 1, 8, "rank", 100000,
            {min_shards = 4})
        Test.equal(4, n2)
        Test.equal(4, #datas2)
        Test.assert(deep_equal(object, load_shards(datas2, 1, "rank")))
    end)

    Test.it("shrink_gate", function()
        local object = {A = {x = 1}, B = {x = 2}}

        -- 闸门关闭时不缩容，也不算一次尝试
        local n, _, tried = Shard.resolve(object, 1, 8, "global", 100000,
            {allow_shrink = false})
        Test.equal(8, n)
        Test.equal(false, tried)

        -- 闸门打开时试算成功，返回 tried = true
        local n2, _, tried2 = Shard.resolve(object, 1, 8, "global", 100000,
            {allow_shrink = true})
        Test.equal(4, n2)
        Test.equal(true, tried2)
    end)

    Test.it("hash_skew_stop_and_save", function()
        -- 单个条目本身远超阈值：偏斜判据生效后停止拆分，但仍返回可存库的数据
        local object = {
            huge = {v = string.rep("x", 1000)},
            a = {v = "a"}, b = {v = "b"}, c = {v = "c"},
        }
        local n, datas = Shard.resolve(object, 1, 1, "rank", 200)
        Test.assert(n <= 4)
        Test.equal(n, #datas)
        Test.assert(deep_equal(object, load_shards(datas, 1, "rank")))
    end)

    Test.it("invalid_path_type", function()
        -- key_depth = 2 时第一层必须是 table，不能静默跳过
        local ok = pcall(Shard.split, {a = 1}, 2, 1, "rank")
        Test.equal(false, ok)

        local ok2 = pcall(Shard.hash_key, true)
        Test.equal(false, ok2)
    end)

    Test.it("save_bulk_argument_validation", function()
        -- data_mgr 是全局注册型模块，require 后使用全局 DataMgr
        require "data.data_mgr"
        local keys = {"sid", 1, "name", "game1", "key", "rank"}

        Test.equal(1, DataMgr.save_bulk("global_data", nil, {}, {}))
        Test.equal(1, DataMgr.save_bulk("global_data", keys, {}, {}))
        Test.equal(1, DataMgr.save_bulk("global_data", keys,
            {{index = 2, key_depth = 1, data = "{}"}}, {}))
        Test.equal(1, DataMgr.save_bulk("global_data", keys,
            {{index = 1, key_depth = 1, data = {}}}, {json = true}))
        -- 引擎尚未支持事务，不能静默当作非事务写入
        Test.equal(1, DataMgr.save_bulk("global_data", keys,
            {{index = 1, key_depth = 1, data = "{}"}}, {transaction = true}))
    end)
end)

-- 数据库集成：验证 C++ insert_many 能接整行 json 字符串、分片数据可往返合并
if g_sharedata:get("__ENABLE_MONGODB__") == "true" then
    Test.describe("global_data mongo test", function()
        local MongoDB = require "mongodb.mongodb"
        local collection = "gdata_shard_test"
        local mongodb

        -- 与 DataMgr.save_bulk 的 opt.json 分支一致：公共字段 + 分片字段 + data
        local function make_doc(index, depth, data)
            return string.format(
                '{"sid":%d,"name":%s,"key":%s,"index":%d,"key_depth":%d,"data":%s}',
                101, Json.encode("game1"), Json.encode("rank"),
                index, depth, data)
        end

        local function find_all()
            local e, rows = mongodb:find(collection,
                {sid = 101, name = "game1", key = "rank"})
            Test.equal(0, e)
            return rows
        end

        -- before/after 是按 describe 执行一次，不是每个用例，故每个用例自己清库
        local function reset()
            Test.equal(0, mongodb:remove(collection,
                MongoDB.REMOVE_NONE, "{}"))
        end

        Test.before(function()
            mongodb = MongoDB()
            local conf = g_setting.mongodb
            local e = mongodb:connect(
                conf.ip, conf.port, conf.user, conf.pwd, conf.db)
            Test.equal(0, e)
            mongodb:remove(collection, MongoDB.REMOVE_NONE, "{}")
        end)

        Test.after(function()
            mongodb:remove(collection, MongoDB.REMOVE_NONE, "{}")
            mongodb:disconnect()
        end)

        Test.it("insert_many_json_roundtrip", function()
            reset()
            local object = {
                [1] = {[101] = {v = 1}, [102] = {v = 2}},
                [2] = {[101] = {v = 3}},
            }
            local datas = Shard.split(object, 2, 3, "rank")
            local docs = {}
            for i = 1, #datas do docs[i] = make_doc(i, 2, datas[i]) end

            Test.equal(0, mongodb:insert_many(collection, docs))

            local rows = find_all()
            Test.equal(3, #rows)
            table.sort(rows, function(a, b) return a.index < b.index end)

            local dest = {}
            for _, row in ipairs(rows) do
                -- json 已被驱动转成嵌套 bson，读回来直接是 table
                Test.equal("table", type(row.data))
                Test.equal(2, row.key_depth)
                Shard.merge_shard(dest, row.data, row.key_depth, "rank")
            end
            sys.restore_table(dest)
            Test.assert(deep_equal(object, dest))
        end)

        Test.it("delsert_all_shards", function()
            reset()
            local docs = {}
            for i = 1, 4 do docs[i] = make_doc(i, 1, "{}") end
            Test.equal(0, mongodb:insert_many(collection, docs))
            Test.equal(4, #find_all())

            -- 按不含 index 的前缀删除该 key 的全部旧分片
            Test.equal(0, mongodb:remove(collection, MongoDB.REMOVE_NONE,
                {sid = 101, name = "game1", key = "rank"}))
            local fresh = {}
            for i = 1, 2 do fresh[i] = make_doc(i, 1, "{}") end
            Test.equal(0, mongodb:insert_many(collection, fresh))

            local rows = find_all()
            Test.equal(2, #rows)
            table.sort(rows, function(a, b) return a.index < b.index end)
            Test.equal(1, rows[1].index)
            Test.equal(2, rows[2].index)
        end)
    end)
end
