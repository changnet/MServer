-- 导出引擎中的接口，用于代码提示和 luacheck

-- 在 project 目录执行 lua engine_api.lua

-- 入口文件，所有导出的符号都是从这里开始查找的
local entrance = "../engine/src/lpp/llib.cpp"

-- C++ 源码目录，要导出的符号肯定在这个目录的源码中
local cpp_dir = "../engine/src/"
-- 外部依赖目录
local deps_dir = "../engine/deps/"
local deps_include_dirs = {
    deps_dir .. "lua_rapidxml/",
}

-- 导出目录
local export_dir = "../server/engine/"

local error_count = 0

local function log_error(fmt, ...)
    error_count = error_count + 1
    print("Error: " .. string.format(fmt, ...))
end

local function log_warning(fmt, ...)
    print("Warning: " .. string.format(fmt, ...))
end

local function trim(str)
    return (str:gsub("^%s+", ""):gsub("%s+$", ""))
end

local function split_qualified(cpp_symbol)
    cpp_symbol = trim(cpp_symbol):gsub("^[&*]+", "")
    local scope, name = cpp_symbol:match("^(.*)::([^:]+)$")
    if not scope then
        return "", cpp_symbol
    end
    return scope, name
end

local function bare_name(name)
    return name:match("([%w_]+)$") or name
end

-- 路径统一用 / 分隔，并折叠 . 与 ..
local function norm_path(path)
    path = path:gsub("\\", "/")
    local prefix = ""
    if path:sub(1, 1) == "/" then
        prefix = "/"
    end

    local parts = {}
    for seg in path:gmatch("[^/]+") do
        if seg == "." then
            -- 忽略
        elseif seg == ".." then
            if #parts > 0 and parts[#parts] ~= ".." then
                table.remove(parts)
            else
                parts[#parts + 1] = ".."
            end
        else
            parts[#parts + 1] = seg
        end
    end
    return prefix .. table.concat(parts, "/")
end

local function dirname(path)
    return path:match("^(.*)/[^/]+$") or ""
end

local function display_path(path)
    local p = path:gsub("\\", "/"):gsub("^%.%./", "")
    return p:gsub("/", "\\")
end

----------------------- 文件读取与去注释 -----------------------

local raw_cache = {}
local missing_cache = {}
local strip_cache = {}
local code_cache = {}
local line_starts_cache = {}

local function read_file(path)
    if missing_cache[path] then
        return nil
    end
    local cached = raw_cache[path]
    if cached ~= nil then
        return cached
    end

    local f = io.open(path, "rb")
    if not f then
        missing_cache[path] = true
        return nil
    end
    local content = f:read("*a")
    f:close()
    raw_cache[path] = content
    return content
end

local function spaces_fragment(frag)
    return (frag:gsub("[^\n]", " "))
end

-- 去掉注释（keep_strings=false 时字符串也替换为空格），保持字节偏移和换行不变
local function strip_text(content, keep_strings)
    local out = {}
    local n = #content
    local i = 1

    local function emit_blank(frag)
        out[#out + 1] = spaces_fragment(frag)
    end

    while i <= n do
        local p = content:find("[/\"']", i)
        if not p then
            out[#out + 1] = content:sub(i)
            break
        end

        if p > i then
            out[#out + 1] = content:sub(i, p - 1)
        end

        local c = content:sub(p, p)
        local next_c = content:sub(p + 1, p + 1)

        if c == "/" and next_c == "/" then
            local e = content:find("\n", p + 2, true)
            if e then
                emit_blank(content:sub(p, e - 1))
                i = e
            else
                emit_blank(content:sub(p, n))
                i = n + 1
            end
        elseif c == "/" and next_c == "*" then
            local e = content:find("*/", p + 2, true)
            if e then
                emit_blank(content:sub(p, e + 1))
                i = e + 2
            else
                emit_blank(content:sub(p, n))
                i = n + 1
            end
        elseif c == "/" then
            out[#out + 1] = "/"
            i = p + 1
        else
            -- 字符串或字符字面量
            local quote = c
            local j = p + 1
            local end_pos = n
            while j <= n do
                local q = content:find(quote, j, true)
                if not q then
                    end_pos = n
                    break
                end

                local backslashes = 0
                local k = q - 1
                while k > p and content:sub(k, k) == "\\" do
                    backslashes = backslashes + 1
                    k = k - 1
                end
                if backslashes % 2 == 0 then
                    end_pos = q
                    break
                end
                j = q + 1
            end

            local frag = content:sub(p, end_pos)
            if keep_strings then
                out[#out + 1] = frag
            else
                emit_blank(frag)
            end
            i = end_pos + 1
        end
    end

    return table.concat(out)
end

local function get_strip(path)
    local c = strip_cache[path]
    if c ~= nil then
        return c
    end
    local raw = read_file(path)
    if not raw then
        return nil
    end
    c = strip_text(raw, true) -- 保留字符串，用于 #include 和 lua 注册名
    strip_cache[path] = c
    return c
end

local function get_code(path)
    local c = code_cache[path]
    if c ~= nil then
        return c
    end
    local raw = read_file(path)
    if not raw then
        return nil
    end
    c = strip_text(raw, false) -- 注释与字符串都替换为空格，用于结构扫描
    code_cache[path] = c
    return c
end

local function get_line_starts(path)
    local starts = line_starts_cache[path]
    if starts then
        return starts
    end
    local raw = read_file(path)
    starts = { 1 }
    if raw then
        local pos = 1
        while true do
            local nl = raw:find("\n", pos, true)
            if not nl then
                break
            end
            starts[#starts + 1] = nl + 1
            pos = nl + 1
        end
    end
    line_starts_cache[path] = starts
    return starts
end

-- 1-based 行号
local function line_at(path, pos)
    local starts = get_line_starts(path)
    local lo, hi = 1, #starts
    while lo <= hi do
        local mid = math.floor((lo + hi) / 2)
        if starts[mid] <= pos then
            lo = mid + 1
        else
            hi = mid - 1
        end
    end
    return hi >= 1 and hi or 1
end

----------------------- 1. 解析 INCLUDE -----------------------

local header_paths = {}
local header_seen = {}

local function find_include_path(cur_dir, inc)
    local candidates = {
        norm_path(cur_dir .. "/" .. inc),
        norm_path(cpp_dir .. inc),
    }
    for _, dep in ipairs(deps_include_dirs) do
        candidates[#candidates + 1] = norm_path(dep .. inc)
    end

    for _, path in ipairs(candidates) do
        if read_file(path) then
            return path
        end
    end
    return nil
end

local function load_includes()
    local start = norm_path(entrance)
    if not read_file(start) then
        log_error("entrance file not found: %s", entrance)
        return false
    end

    local queue = { start }
    header_seen[start] = true
    local head = 1
    while head <= #queue do
        local file = queue[head]
        head = head + 1

        local stripped = get_strip(file)
        local cur_dir = dirname(file)
        -- 忽略预处理条件，所有 #include 都加载
        for inc in stripped:gmatch('#include%s*[<"]([^>"]+)[>"]') do
            local path = find_include_path(cur_dir, inc)
            if path and not header_seen[path] then
                header_seen[path] = true
                header_paths[#header_paths + 1] = path
                queue[#queue + 1] = path
            end
        end
    end

    print("loaded headers: " .. #header_paths)
    return true
end

local sibling_cpp_cache = {}

local function get_sibling_cpps(header_path)
    local cached = sibling_cpp_cache[header_path]
    if cached then
        return cached
    end

    local paths = {}
    local base = header_path:match("^(.*)%.[hH][pP]?[pP]?$")
    if base then
        for _, ext in ipairs({ ".cpp", ".c" }) do
            local p = base .. ext
            if read_file(p) then
                paths[#paths + 1] = p
            end
        end
    end
    sibling_cpp_cache[header_path] = paths
    return paths
end

----------------------- 2. 基础扫描辅助 -----------------------

local function find_matching(code, open_pos, open_ch, close_ch)
    local depth = 0
    local i = open_pos
    local n = #code
    while i <= n do
        local c = code:sub(i, i)
        if c == open_ch then
            depth = depth + 1
        elseif c == close_ch then
            depth = depth - 1
            if depth == 0 then
                return i
            end
        end
        i = i + 1
    end
    return nil
end

local function find_matching_brace(code, open_pos)
    return find_matching(code, open_pos, "{", "}")
end

local function find_matching_paren(code, open_pos)
    return find_matching(code, open_pos, "(", ")")
end

local function skip_ws(code, i, limit)
    while i <= limit and code:sub(i, i):match("%s") do
        i = i + 1
    end
    return i
end

-- 跳过参数列表后的 const/noexcept/override 等，返回终止符 ; / {
local function skip_decl_tail(code, pos, limit)
    local i = pos
    while i <= limit do
        i = skip_ws(code, i, limit)
        if i > limit then
            return nil
        end

        local c = code:sub(i, i)
        if c == ";" then
            return ";", i
        elseif c == "{" then
            return "{", i
        elseif c == "=" then
            -- = default / = delete / = 0 视为声明
            return ";", i
        elseif c == "&" then
            i = i + 1
        elseif c == "-" and code:sub(i + 1, i + 1) == ">" then
            i = i + 2
            while i <= limit do
                local ch = code:sub(i, i)
                if ch == ";" or ch == "{" then
                    return ch, i
                end
                i = i + 1
            end
            return nil
        elseif c == ":" then
            return nil
        else
            local word = code:sub(i):match("^([%a_][%w_]*)")
            if word == "const" or word == "noexcept" or word == "override"
                or word == "final" or word == "volatile" or word == "mutable" then
                i = i + #word
            elseif word == "throw" then
                i = i + #word
                local j = skip_ws(code, i, limit)
                if code:sub(j, j) == "(" then
                    local close = find_matching_paren(code, j)
                    if not close then
                        return nil
                    end
                    i = close + 1
                end
            else
                return nil
            end
        end
    end
    return nil
end

local bad_prev_words = {
    ["return"] = true,
    ["if"] = true,
    ["while"] = true,
    ["for"] = true,
    ["switch"] = true,
    ["catch"] = true,
    ["sizeof"] = true,
    ["new"] = true,
    ["delete"] = true,
    ["else"] = true,
    ["throw"] = true,
    ["static_assert"] = true,
}

-- 在 code 的 [range_start, range_end] 范围内查找函数名出现位置
local function find_occurrences(code, name, range_start, range_end, opts)
    opts = opts or {}
    local result = {}
    local init = range_start
    local pat = "%f[%w_]" .. name .. "%f[^%w_]"
    while init <= range_end do
        local a, b = code:find(pat, init)
        if not a or a > range_end then
            break
        end
        init = b + 1

        local pre = code:sub(range_start, a - 1)
        local prev_nonspace = pre:match("(%S)%s*$")
        local prev_word = pre:match("([%w_]+)%s*$")
        local skip = false

        if prev_word and bad_prev_words[prev_word] then
            skip = true
        end
        if prev_nonspace == "." or prev_nonspace == "=" or prev_nonspace == "!"
            or prev_nonspace == "," or prev_nonspace == "(" or prev_nonspace == "?" then
            skip = true
        end
        if pre:match("->%s*$") or pre:match("%.%s*$") then
            skip = true
        end

        local is_qualified = pre:match("::%s*$") ~= nil
        if is_qualified and opts.reject_qualified then
            skip = true
        end

        if not skip then
            local j = skip_ws(code, b + 1, range_end)
            if code:sub(j, j) == "(" then
                local close = find_matching_paren(code, j)
                if close and close <= range_end then
                    local term, term_pos = skip_decl_tail(code, close + 1, range_end)
                    if term then
                        if (not opts.require_def) or term == "{" then
                            result[#result + 1] = {
                                name_start = a,
                                name_end = b,
                                open = j,
                                close = close,
                                term = term,
                                term_pos = term_pos,
                                qualified = is_qualified,
                            }
                        end
                    end
                end
            end
        end
    end
    return result
end

-- 查找 namespace xxx { ... } 的范围（支持一层或多层）
local function find_namespace_ranges(code, qualifier, start_pos, end_pos)
    local parts = {}
    for part in qualifier:gmatch("[^:]+") do
        parts[#parts + 1] = part
    end

    local function search_part(idx, s, e)
        if idx > #parts then
            return { { s = s, e = e } }
        end

        local part = parts[idx]
        local pat = "%f[%w_]namespace%s+" .. part .. "%f[^%w_]"
        local ranges = {}
        local init = s
        while init <= e do
            local a, b = code:find(pat, init)
            if not a or a > e then
                break
            end
            local brace = code:find("{", b + 1, true)
            local semi = code:find(";", b + 1, true)
            if brace and brace <= e and (not semi or brace < semi) then
                local close = find_matching_brace(code, brace)
                if close and close <= e then
                    local inner = search_part(idx + 1, brace + 1, close - 1)
                    for _, r in ipairs(inner) do
                        ranges[#ranges + 1] = r
                    end
                end
                init = close and close + 1 or b + 1
            else
                init = b + 1
            end
        end
        return ranges
    end

    return search_part(1, start_pos or 1, end_pos or #code)
end

-- 取声明语句的起始位置与所在行起始位置（跳过 public: 之类的访问限定）
local function decl_start_pos(code, name_start, min_pos)
    min_pos = min_pos or 1

    local function line_start_of(pos)
        local p = pos
        while p > min_pos and code:sub(p - 1, p - 1) ~= "\n" do
            p = p - 1
        end
        return p
    end

    local line_start = line_start_of(name_start)
    -- 函数名与返回类型分行书写时，向上合并声明前缀行
    while line_start > min_pos do
        local prev_nl = line_start - 1
        local prev_start = line_start_of(prev_nl)
        local prev_line = trim(code:sub(prev_start, prev_nl - 1))
        if prev_line == "" or prev_line:sub(1, 1) == "#"
            or prev_line:match("[;{}]$") or prev_line:match("^%a+%s*:$") then
            break
        end
        line_start = prev_start
    end

    local s = line_start
    while s < name_start and code:sub(s, s):match("%s") do
        s = s + 1
    end

    local seg = code:sub(s, name_start - 1)
    local off = seg:match("^%s*public%s*:%s*()")
        or seg:match("^%s*private%s*:%s*()")
        or seg:match("^%s*protected%s*:%s*()")
    if off then
        s = s + off - 1
        while s < name_start and code:sub(s, s):match("%s") do
            s = s + 1
        end
    end
    return s, line_start
end

local function get_args(path, open_pos, close_pos)
    local raw = read_file(path)
    local args = raw:sub(open_pos + 1, close_pos - 1)
    args = args:gsub("\r", ""):gsub("\n", " ")
    args = args:gsub("%s+", " ")
    return trim(args)
end

----------------------- 3. 注释提取 -----------------------

-- 从 func_pos 之前的行提取紧邻的文档注释
local function extract_comments(content, func_pos)
    local before = content:sub(1, func_pos - 1)

    local lines = {}
    local s = 1
    while true do
        local e = before:find("\n", s, true)
        if not e then
            lines[#lines + 1] = before:sub(s)
            break
        end
        lines[#lines + 1] = before:sub(s, e - 1)
        s = e + 1
    end

    local cs = {}
    for i = #lines, 1, -1 do
        local line = lines[i]:gsub("\r", "")
        if line:match("^%s*$") then
            if #cs > 0 then
                break
            end
        else
            local lcmt = line:match("^%s*//+[%s]*(.*)")
            if lcmt then
                cs[#cs + 1] = lcmt
            else
                if line:match("%*/%s*$") then
                    local bcmt = line:match("^%s*%*+(.-)%*/%s*$")
                        or line:match("^%s*(.-)%*/%s*$")
                    if line:match("/%*") then
                        bcmt = line:match("/%*%*?[%s]*(.*)%*/%s*$")
                    end
                    if bcmt and bcmt:match("%S") then
                        table.insert(cs, 1, bcmt)
                    end
                elseif line:match("^%s*/%*%*?[%s]*(.*)") then
                    local bcmt = line:match("^%s*/%*%*?[%s]*(.*)")
                    if bcmt and bcmt:match("%S") then
                        table.insert(cs, 1, bcmt)
                    end
                elseif line:match("^%s*%*[%s]*(.*)") then
                    local bcmt = line:match("^%s*%*[%s]*(.*)")
                    table.insert(cs, 1, bcmt)
                else
                    break
                end
            end
        end
    end

    if #cs > 0 then
        return table.concat(cs, "\n")
    end
    return nil
end

local function comment_before_decl(path, code, name_start, min_pos)
    local raw = read_file(path)
    local stmt_start, line_start = decl_start_pos(code, name_start, min_pos)
    return extract_comments(raw, line_start), stmt_start
end

----------------------- 4. 类定义查找 -----------------------

local direct_class_cache = {}
local alias_cache = {}
local class_members_cache = {}

local function parse_template_params(code, keyword_pos)
    local params = {}
    local prefix = code:sub(math.max(1, keyword_pos - 240), keyword_pos - 1)
    local tparams = prefix:match("template%s*<([^>]*)>%s*$")
    if not tparams then
        return params
    end
    for _, p in tparams:gmatch("(typename|class)%s+([%w_]+)") do
        params[#params + 1] = p
    end
    return params
end

local function parse_bases(code, keyword_start, brace_pos)
    local head = code:sub(keyword_start, brace_pos - 1)
    local bases = {}
    local colon = head:find(":", 1, true)
    if not colon then
        return bases
    end

    local seg = head:sub(colon + 1)
    local parts = {}
    local depth = 0
    local start_i = 1
    for i = 1, #seg do
        local c = seg:sub(i, i)
        if c == "<" or c == "(" then
            depth = depth + 1
        elseif c == ">" or c == ")" then
            depth = depth - 1
        elseif c == "," and depth == 0 then
            parts[#parts + 1] = seg:sub(start_i, i - 1)
            start_i = i + 1
        end
    end
    parts[#parts + 1] = seg:sub(start_i)

    for _, part in ipairs(parts) do
        local p = trim(part)
        p = p:gsub("^public%s+", ""):gsub("^protected%s+", "")
            :gsub("^private%s+", ""):gsub("^virtual%s+", "")
        local token = p:match("^([%w_:]+)")
        if token then
            bases[#bases + 1] = {
                raw = token,
                bare = bare_name(token),
            }
        end
    end
    return bases
end

local function find_direct_class(name)
    local cached = direct_class_cache[name]
    if cached ~= nil then
        return cached or nil
    end
    direct_class_cache[name] = false

    for _, header in ipairs(header_paths) do
        local code = get_code(header)
        for _, kw in ipairs({ "class", "struct" }) do
            local pat = "%f[%w_]" .. kw .. "%s+" .. name .. "%f[^%w_]"
            local init = 1
            while true do
                local a, b = code:find(pat, init)
                if not a then
                    break
                end
                init = b + 1

                local after = code:sub(b + 1, b + 1)
                if after:match("[%s:{]") then
                    local brace = code:find("{", b + 1, true)
                    local semi = code:find(";", b + 1, true)
                    if brace and (not semi or brace < semi) then
                        local close = find_matching_brace(code, brace)
                        if close then
                            local info = {
                                name = name,
                                header = header,
                                keyword_start = a,
                                body_start = brace + 1,
                                body_end = close - 1,
                                template_params = parse_template_params(code, a),
                                bases = parse_bases(code, a, brace),
                            }
                            direct_class_cache[name] = info
                            return info
                        end
                    end
                end
            end
        end
    end
    return nil
end

local function find_alias(name)
    local cached = alias_cache[name]
    if cached ~= nil then
        return cached or nil
    end
    alias_cache[name] = false

    for _, header in ipairs(header_paths) do
        local code = get_code(header)
        local pat = "%f[%w_]using%s+" .. name .. "%f[^%w_]%s*=%s*([%w_:]+)%s*<([^>]*)>"
        local a = code:find(pat)
        if a then
            local target, args_str = code:match(pat, a)
            local args = {}
            local depth = 0
            local start_i = 1
            for i = 1, #args_str do
                local c = args_str:sub(i, i)
                if c == "<" or c == "(" then
                    depth = depth + 1
                elseif c == ">" or c == ")" then
                    depth = depth - 1
                elseif c == "," and depth == 0 then
                    args[#args + 1] = trim(args_str:sub(start_i, i - 1))
                    start_i = i + 1
                end
            end
            args[#args + 1] = trim(args_str:sub(start_i))

            local info = {
                header = header,
                target = bare_name(target),
                args = args,
            }
            alias_cache[name] = info
            return info
        end

        local pat2 = "%f[%w_]using%s+" .. name .. "%f[^%w_]%s*=%s*([%w_:]+)%s*;"
        local a2 = code:find(pat2)
        if a2 then
            local target = code:match(pat2, a2)
            local info = {
                header = header,
                target = bare_name(target),
                args = {},
            }
            alias_cache[name] = info
            return info
        end
    end
    return nil
end

-- 解析类或别名，返回 { direct=类信息, subst=模板参数替换 }
local function resolve_class_info(name, visited)
    visited = visited or {}
    if visited[name] then
        return nil
    end
    visited[name] = true

    local direct = find_direct_class(name)
    if direct then
        return { direct = direct, subst = {} }
    end

    local alias = find_alias(name)
    if alias then
        local target = alias.target
        local direct_target = find_direct_class(target)
        if direct_target then
            local subst = {}
            for idx, pname in ipairs(direct_target.template_params) do
                if alias.args[idx] then
                    subst[pname] = alias.args[idx]
                end
            end
            return { direct = direct_target, subst = subst }
        end
        return resolve_class_info(target, visited)
    end
    return nil
end

-- 扫描类体深度 0 处的方法声明/定义
local function get_class_members(direct)
    local key = direct.header .. "|" .. tostring(direct.body_start)
    local cached = class_members_cache[key]
    if cached then
        return cached
    end

    local code = get_code(direct.header)
    local members = {}
    local depth = 0
    local i = direct.body_start
    local limit = direct.body_end
    while i <= limit do
        local c = code:sub(i, i)
        if c == "{" then
            depth = depth + 1
            i = i + 1
        elseif c == "}" then
            depth = depth - 1
            i = i + 1
        elseif depth == 0 and c:match("[%a_]") then
            local word = code:sub(i):match("^([%a_][%w_]*)")
            local word_end = i + #word - 1
            local j = skip_ws(code, word_end + 1, limit)
            if code:sub(j, j) == "(" then
                local close = find_matching_paren(code, j)
                if close and close <= limit then
                    local term, term_pos = skip_decl_tail(code, close + 1, limit)
                    if term then
                        members[word] = members[word] or {}
                        members[word][#members[word] + 1] = {
                            name = word,
                            name_start = i,
                            name_end = word_end,
                            open = j,
                            close = close,
                            term = term,
                            term_pos = term_pos,
                        }
                    end
                end
            end
            i = word_end + 1
        else
            i = i + 1
        end
    end

    class_members_cache[key] = members
    return members
end

local function split_params(args_text)
    local params = {}
    local depth = 0
    local start_i = 1
    local s = args_text or ""
    for i = 1, #s do
        local c = s:sub(i, i)
        if c == "(" or c == "<" or c == "[" or c == "{" then
            depth = depth + 1
        elseif c == ")" or c == ">" or c == "]" or c == "}" then
            depth = depth - 1
        elseif c == "," and depth == 0 then
            params[#params + 1] = trim(s:sub(start_i, i - 1))
            start_i = i + 1
        end
    end
    local tail = trim(s:sub(start_i))
    if tail ~= "" then
        params[#params + 1] = tail
    end
    return params
end

local function param_type_text(param)
    local p = trim(param:gsub("%s*=.*$", ""))
    if p == "" or p == "void" then
        return ""
    end
    local type_part, name_part = p:match("^(.-)([%a_][%w_]*)%s*$")
    if type_part and name_part then
        local tp = trim(type_part)
        if tp ~= "" and tp ~= "const" and tp ~= "struct" then
            p = tp
        end
    end
    p = p:gsub("%s+", "")
    return p
end

local function cast_expected_params(cast_type)
    if not cast_type then
        return nil
    end
    local parens = cast_type:match("(%b())%s*$")
    if not parens then
        return nil
    end
    local inner = trim(parens:sub(2, -2))
    if inner == "" then
        return {}
    end
    return split_params(inner)
end

local function select_overload(candidates, cast_type, owner)
    if #candidates == 1 then
        return candidates[1]
    end

    local expected = cast_expected_params(cast_type)
    if expected then
        local matched = {}
        for _, cand in ipairs(candidates) do
            local params = split_params(cand.args_cache)
            if #params == #expected then
                local ok = true
                for idx = 1, #expected do
                    if param_type_text(params[idx]) ~= param_type_text(expected[idx]) then
                        ok = false
                        break
                    end
                end
                if ok then
                    matched[#matched + 1] = cand
                end
            end
        end
        if #matched == 1 then
            return matched[1]
        end
    end

    log_warning("overload ambiguous for %s, use first declaration", owner)
    return candidates[1]
end

local function select_overload_with_header(candidates, cast_type, owner, header)
    for _, cand in ipairs(candidates) do
        cand.args_cache = get_args(header, cand.open, cand.close)
    end
    return select_overload(candidates, cast_type, owner)
end

----------------------- 5. 声明查找 -----------------------

local function find_declaration_in_headers(qualifier, name)
    for _, header in ipairs(header_paths) do
        local code = get_code(header)
        local ranges
        if qualifier == "" then
            ranges = { { s = 1, e = #code } }
        else
            ranges = find_namespace_ranges(code, qualifier)
        end

        for _, r in ipairs(ranges) do
            local occurrences = find_occurrences(code, name, r.s, r.e, { reject_qualified = true })
            if #occurrences > 0 then
                return header, occurrences, r.s
            end
        end
    end
    return nil
end

-- 构造导出符号信息：以头文件声明为准，不跟踪 cpp 中的实现
local function build_symbol(header, occ, min_pos, owner)
    local code = get_code(header)
    local comment, stmt_start = comment_before_decl(header, code, occ.name_start, min_pos)
    local args = get_args(header, occ.open, occ.close)
    local decl_line = line_at(header, stmt_start)
    return {
        name = occ.name,
        args = args,
        comment = comment,
        header_file = header,
        header_line = decl_line,
        def_file = header,
        def_line = decl_line,
        owner = owner,
    }
end

local function resolve_free_function(symbol, owner)
    local qualifier, name = split_qualified(symbol)
    local header, occurrences, range_start = find_declaration_in_headers(qualifier, name)
    if not header then
        log_error("function not found for %s -> %s", owner, symbol)
        return nil
    end

    local occ = occurrences[1]
    occ.name = name
    return header, occ, range_start
end

local function resolve_method_in_class(class_name, method_name, cast_type, owner)
    local info = resolve_class_info(bare_name(class_name))
    if not info then
        return nil, class_name .. " (class definition not found)"
    end

    local visited = {}
    visited[bare_name(class_name)] = true
    visited[info.direct.name] = true
    local searched = {}

    local function search(cur_info)
        local d = cur_info.direct
        searched[#searched + 1] = d.name
        local members = get_class_members(d)
        local cands = members[method_name]
        if cands and #cands > 0 then
            return cur_info, cands
        end

        for _, base in ipairs(d.bases) do
            local raw = base.raw
            if cur_info.subst and cur_info.subst[raw] then
                raw = cur_info.subst[raw]
            end
            local bare = bare_name(raw)
            if not visited[bare] then
                visited[bare] = true
                local binfo = resolve_class_info(bare)
                if binfo then
                    visited[binfo.direct.name] = true
                    local rinfo, rcands = search(binfo)
                    if rcands then
                        return rinfo, rcands
                    end
                else
                    searched[#searched + 1] = bare .. "(missing)"
                end
            end
        end
        return nil
    end

    local found_info, cands = search(info)
    if not cands then
        return nil, "searched: " .. table.concat(searched, ", ")
    end

    local cand = select_overload_with_header(cands, cast_type, owner, found_info.direct.header)
    return found_info, cand
end

local function build_method_symbol(found_info, cand, method_name, owner)
    cand.name = method_name
    local direct = found_info.direct
    return build_symbol(direct.header, cand, direct.body_start, owner)
end

----------------------- 6. luaL_Reg 模块解析 -----------------------

local function find_function_body(cpp_path, func_name)
    local nocomment = get_strip(cpp_path)
    local code = get_code(cpp_path)
    local occurrences = find_occurrences(code, func_name, 1, #code, { require_def = true })
    for _, occ in ipairs(occurrences) do
        if not occ.qualified then
            local close = find_matching_brace(code, occ.term_pos)
            if close then
                return nocomment:sub(occ.term_pos + 1, close - 1)
            end
        end
    end
    return nil
end

local function find_cpp_static_symbol(cpp_path, func_name, owner)
    local code = get_code(cpp_path)
    local occurrences = find_occurrences(code, func_name, 1, #code, { require_def = true })
    for _, occ in ipairs(occurrences) do
        if not occ.qualified then
            occ.name = func_name
            local comment = comment_before_decl(cpp_path, code, occ.name_start, 1)
            local args = get_args(cpp_path, occ.open, occ.close)
            return {
                name = func_name,
                args = args,
                comment = comment,
                header_file = nil,
                header_line = nil,
                def_file = cpp_path,
                def_line = line_at(cpp_path, occ.name_start),
            }
        end
    end
    log_error("function definition not found in %s for %s -> %s",
        display_path(cpp_path), owner, func_name)
    return nil
end

local function parse_lua_lib_open(llib_clean, modules)
    for mod_name, entry_func in llib_clean:gmatch('LUA_LIB_OPEN%(%s*"([^"]+)"%s*,%s*([%w_]+)%s*%)') do
        local lua_name = mod_name:gsub("^engine%.", "")

        local header = find_declaration_in_headers("", entry_func)
        local cpp_path = nil
        if header then
            local cpps = get_sibling_cpps(header)
            if #cpps > 0 then
                cpp_path = cpps[1]
            end
        end
        if not cpp_path then
            log_error("luaL_Reg module %s entry %s cpp not found", mod_name, entry_func)
        else
            local body = find_function_body(cpp_path, entry_func)
            if not body then
                log_error("entry function body not found for %s in %s",
                    entry_func, display_path(cpp_path))
            else
                local arr_name = body:match("luaL_newlib%s*%(%s*L%s*,%s*([%w_]+)%s*%)")
                    or body:match("luaL_setfuncs%s*%(%s*L%s*,%s*([%w_]+)%s*,")
                if not arr_name then
                    log_error("luaL_Reg array not found for %s (%s)",
                        mod_name, entry_func)
                else
                    local nocomment = get_strip(cpp_path)
                    local code = get_code(cpp_path)
                    local a = code:find("%f[%w_]" .. arr_name .. "%f[^%w_]%s*%[%s*%]%s*=%s*{")
                    if not a then
                        log_error("luaL_Reg array definition not found: %s in %s",
                            arr_name, display_path(cpp_path))
                    else
                        local brace = code:find("{", a, true)
                        local close = find_matching_brace(code, brace)
                        local arr_body = nocomment:sub(brace + 1, close - 1)
                        local mod = { lua_name = lua_name, funcs = {}, vars = {} }
                        for lua_fn, cpp_fn in arr_body:gmatch('{%s*"([^"]+)"%s*,%s*([%w_]+)%s*}') do
                            if cpp_fn ~= "nullptr" and cpp_fn ~= "NULL" then
                                local func = {
                                    cpp_symbol = cpp_fn,
                                    lua_name = lua_fn,
                                }
                                func.sym = find_cpp_static_symbol(
                                    cpp_path, cpp_fn, mod_name .. "." .. lua_fn)
                                mod.funcs[#mod.funcs + 1] = func
                            end
                        end
                        modules[#modules + 1] = mod
                    end
                end
            end
        end
    end
end

----------------------- 7. 解析 llib.cpp 注册信息 -----------------------

local function extract_angle(content, lt_pos)
    local depth = 0
    local i = lt_pos
    local n = #content
    while i <= n do
        local c = content:sub(i, i)
        if c == "<" then
            depth = depth + 1
        elseif c == ">" then
            depth = depth - 1
            if depth == 0 then
                return content:sub(lt_pos + 1, i - 1), i
            end
        end
        i = i + 1
    end
    return nil, nil
end

local function parse_llib()
    local llib_clean = get_strip(norm_path(entrance))

    local modules = {}
    local classes = {}
    local cur_module = nil
    local cur_class = nil

    local event_patterns = {
        {
            kind = "module_begin",
            pat = 'lcpp::module_begin%s*%(%s*L%s*,%s*"([^"]+)"%s*%)',
        },
        {
            kind = "module_function",
            pat = 'lcpp::module_function%s*<%s*&([^>]-)%s*>%s*%(%s*L%s*,%s*"([^"]+)"%s*%)',
        },
        {
            kind = "module_end",
            pat = 'lcpp::module_end%s*%(%s*L%s*%)',
        },
        {
            kind = "class",
            pat = 'lcpp::Class%s*<%s*([^>]-)%s*>%s*([%w_]+)%s*%(%s*L%s*,%s*"([^"]+)"%s*%)',
        },
        {
            kind = "def_pointer_call",
            pat = 'lc%.def_pointer_call%s*<%s*&([^>]-)%s*>%s*%(%s*"([^"]+)"%s*%)',
        },
        {
            kind = "set",
            pat = 'lc%.set%s*%(%s*([^,]+),%s*"([^"]+)"%s*%)',
        },
    }

    local init = 1
    while init <= #llib_clean do
        local best = nil
        for _, ev in ipairs(event_patterns) do
            local s, e, c1, c2, c3 = llib_clean:find(ev.pat, init)
            if s and (not best or s < best.s) then
                best = {
                    kind = ev.kind,
                    s = s,
                    e = e,
                    c1 = c1,
                    c2 = c2,
                    c3 = c3,
                }
            end
        end

        local def_pos = llib_clean:find("lc%.def%s*<", init)
        if def_pos and (not best or def_pos < best.s) then
            best = { kind = "def", s = def_pos }
        end

        if not best then
            break
        end

        if best.kind == "module_begin" then
            cur_module = { lua_name = best.c1, funcs = {}, vars = {} }
            modules[#modules + 1] = cur_module
            cur_class = nil
            init = best.e + 1
        elseif best.kind == "module_function" then
            if cur_module then
                cur_module.funcs[#cur_module.funcs + 1] = {
                    cpp_symbol = trim(best.c1),
                    lua_name = best.c2,
                }
            end
            init = best.e + 1
        elseif best.kind == "module_end" then
            cur_module = nil
            init = best.e + 1
        elseif best.kind == "class" then
            local lua_name = best.c3:gsub("^engine%.", "")
            cur_class = {
                lua_name = lua_name,
                cpp_name = trim(best.c1),
                methods = {},
                vars = {},
            }
            classes[#classes + 1] = cur_class
            cur_module = nil
            init = best.e + 1
        elseif best.kind == "def_pointer_call" then
            if cur_class then
                cur_class.methods[#cur_class.methods + 1] = {
                    cpp_symbol = trim(best.c1),
                    lua_name = best.c2,
                }
            end
            init = best.e + 1
        elseif best.kind == "set" then
            if cur_class then
                cur_class.vars[#cur_class.vars + 1] = {
                    expr = trim(best.c1),
                    lua_name = best.c2,
                }
            end
            init = best.e + 1
        elseif best.kind == "def" then
            local lt = llib_clean:find("<", best.s, true)
            local content, gt = extract_angle(llib_clean, lt)
            if not content then
                log_error("failed to parse lc.def at position %d", best.s)
                init = best.s + 1
            else
                local symbol = nil
                local cast_type = nil
                local simple = content:match("^%s*&(.+)$")
                if simple then
                    symbol = trim(simple)
                else
                    local cast, sym = content:match("static_cast<(.-)>%s*%(%s*&([^%)]+)%)")
                    if sym then
                        cast_type = trim(cast)
                        symbol = trim(sym)
                    end
                end

                if not symbol then
                    log_error("unsupported lc.def expression: %s", content)
                else
                    local call = llib_clean:sub(gt + 1)
                    local lua_name = call:match('^%s*%(%s*"([^"]+)"%s*%)')
                    if lua_name and cur_class then
                        cur_class.methods[#cur_class.methods + 1] = {
                            cpp_symbol = symbol,
                            lua_name = lua_name,
                            cast_type = cast_type,
                        }
                    else
                        log_error("failed to parse lc.def lua name near %s", content)
                    end
                end
                init = gt and (gt + 1) or (best.s + 1)
            end
        end
    end

    return modules, classes, llib_clean
end

----------------------- 8. 变量（枚举常量）解析 -----------------------

local function find_enum_value_in_range(code, name, range_start, range_end)
    local pat = "%f[%w_]" .. name .. "%f[^%w_]"
    local a, b = code:find(pat, range_start)
    if not a or a > range_end then
        return nil
    end
    local rest = code:sub(b + 1, range_end)
    local val = rest:match("^%s*=%s*([^,};]+)")
    if val then
        return trim(val), a
    end
    return "?", a
end

local function resolve_variable(expr)
    local scope, name = expr:match("^(.*)::([^:]+)$")
    if scope then
        local info = resolve_class_info(bare_name(scope))
        if info then
            local d = info.direct
            local code = get_code(d.header)
            local val, pos = find_enum_value_in_range(code, name, d.body_start, d.body_end)
            if val then
                return {
                    val = val,
                    file = d.header,
                    line = line_at(d.header, pos),
                }
            end
        end
        return nil, false
    end

    name = expr

    -- 全局 enum / constexpr
    for _, header in ipairs(header_paths) do
        local code = get_code(header)
        local init = 1
        while true do
            local a = code:find("%f[%w_]enum%s*[%w_]*%s*{", init)
            if not a then
                break
            end
            local brace = code:find("{", a, true)
            local close = find_matching_brace(code, brace)
            if not close then
                break
            end
            local val, pos = find_enum_value_in_range(code, name, brace + 1, close - 1)
            if val then
                return {
                    val = val,
                    file = header,
                    line = line_at(header, pos),
                }
            end
            init = close + 1
        end
    end

    local macro = expr:match("^[A-Z_][A-Z0-9_]*$") ~= nil
    return nil, macro
end

----------------------- 9. 符号解析 -----------------------

local function print_location(name, sym)
    local loc = display_path(sym.def_file) .. ":" .. tostring(sym.def_line)
    print("    " .. name .. ": " .. loc)
end

local function resolve_symbols(modules, classes)
    for _, mod in ipairs(modules) do
        print("module " .. mod.lua_name)
        for _, func in ipairs(mod.funcs) do
            if not func.sym then
                local owner = mod.lua_name .. "." .. func.lua_name
                local symbol = func.cpp_symbol

                local qualifier, name = split_qualified(symbol)
                local class_name = qualifier ~= "" and bare_name(qualifier) or ""
                local is_class = false
                if class_name ~= "" and resolve_class_info(class_name) then
                    is_class = true
                end

                local sym = nil
                if is_class then
                    local found_info, cand_or_err = resolve_method_in_class(
                        class_name, name, nil, owner)
                    if found_info then
                        sym = build_method_symbol(found_info, cand_or_err, name, owner)
                    else
                        log_error("class method not found for %s -> %s (%s)",
                            owner, symbol, cand_or_err or "")
                    end
                else
                    local header, occ, range_start = resolve_free_function(symbol, owner)
                    if header then
                        occ.name = name
                        sym = build_symbol(header, occ, range_start, owner)
                    end
                end
                func.sym = sym
            end

            if func.sym then
                print_location(func.lua_name, func.sym)
            end
        end
    end

    for _, cls in ipairs(classes) do
        print("class " .. cls.lua_name)
        for _, var in ipairs(cls.vars) do
            local sym, macro = resolve_variable(var.expr)
            var.sym = sym
            if not sym and macro then
                log_warning("external macro not in engine headers: %s (%s.%s)",
                    var.expr, cls.lua_name, var.lua_name)
            elseif not sym then
                log_error("variable not found for %s.%s -> %s",
                    cls.lua_name, var.lua_name, var.expr)
            end
        end

        for _, func in ipairs(cls.methods) do
            local owner = cls.lua_name .. ":" .. func.lua_name
            local symbol = func.cpp_symbol
            local scope, method_name = split_qualified(symbol)
            if scope == "" then
                scope = cls.cpp_name
            end
            local class_name = bare_name(scope)

            local found_info, cand_or_err = resolve_method_in_class(
                class_name, method_name, func.cast_type, owner)
            if found_info then
                local sym = build_method_symbol(found_info, cand_or_err, method_name, owner)
                func.sym = sym
                print_location(func.lua_name, sym)
            else
                log_error("method not found for %s -> %s (%s)",
                    owner, symbol, cand_or_err or "")
            end
        end
    end
end

----------------------- 10. 格式化并写入导出文件 -----------------------

-- 获取 C++ 类型的 Lua 映射
local function map_type(ctype)
    ctype = string.gsub(ctype, "const%s+", "")
    ctype = string.gsub(ctype, "%s*&%s*", "")
    ctype = string.gsub(ctype, "%s*%*%s*", "")
    ctype = string.match(ctype, "^%s*(.-)%s*$") or ctype

    if ctype == "int" or ctype == "int32_t" or ctype == "uint32_t"
        or ctype == "int64_t" or ctype == "uint64_t" or ctype == "float"
        or ctype == "double" or ctype == "size_t" or ctype == "short"
        or ctype == "long" then
        return "number"
    elseif ctype == "bool" then
        return "boolean"
    elseif ctype == "char" or ctype == "std::string" then
        return "string"
    elseif ctype == "lua_State" then
        return "any"
    elseif ctype == "void" then
        return "nil"
    else
        return "any"
    end
end

local function is_lua_state_args(args_text)
    local s = trim(args_text or ""):gsub("%s+", "")
    return s == "lua_State*" or s:match("^lua_State%*[%a_][%w_]*$") ~= nil
end

local function split_top_level_commas(text)
    local parts = {}
    local depth = 0
    local start_i = 1
    local s = text or ""
    for i = 1, #s do
        local c = s:sub(i, i)
        if c == "(" or c == "<" or c == "[" or c == "{" then
            depth = depth + 1
        elseif c == ")" or c == ">" or c == "]" or c == "}" then
            depth = depth - 1
        elseif c == "," and depth == 0 then
            parts[#parts + 1] = trim(s:sub(start_i, i - 1))
            start_i = i + 1
        end
    end
    local tail = trim(s:sub(start_i))
    if tail ~= "" then
        parts[#parts + 1] = tail
    end
    return parts
end

-- 从 C++ 参数列表推导参数名与类型（无注释时使用）
local function parse_cpp_params(args_text)
    local params = {}
    local s = trim(args_text or "")
    if s == "" or s == "void" then
        return params
    end
    for _, raw_arg in ipairs(split_top_level_commas(s)) do
        local arg = trim(raw_arg:gsub("%s*=.*$", ""))
        if arg == "..." then
            params[#params + 1] = { name = "...", type = "any" }
        else
            local aname = arg:match("([%w_]+)%s*$")
            local atype = "any"
            if aname then
                local raw_type = trim(arg:match("^(.-)%s*" .. aname .. "%s*$") or "")
                if raw_type ~= "" and raw_type ~= "const" and raw_type ~= "struct" then
                    atype = raw_type
                end
                params[#params + 1] = { name = aname, type = atype }
            end
        end
    end
    return params
end

local function generate_function_lua(sym, mod_name, is_method, func_lua_name, write_func)
    local owner = mod_name .. (is_method and ":" or ".") .. func_lua_name
    local doc_params = {}

    if sym.comment then
        for line in string.gmatch(sym.comment, "[^\r\n]+") do
            line = string.gsub(line, "^%s*%*?\\?%s*", "")
            if line ~= "" then
                local pname = string.match(line, "^@param%s+(%S+)")
                if pname then
                    if pname ~= "..." and not string.match(pname, "^[%a_][%w_]*$") then
                        local new_name = "arg" .. tostring(#doc_params + 1)
                        line = string.gsub(line, "^(@param%s+)" .. pname, "%1" .. new_name, 1)
                        pname = new_name
                    end
                    table.insert(doc_params, pname)
                end

                if string.match(line, "^@") then
                    write_func("---" .. line)
                else
                    write_func("--- " .. line)
                end
            end
        end
    end

    local args_list = {}
    if is_lua_state_args(sym.args) then
        -- lua_State *L 的函数无法从 C++ 签名推导参数，以注释为准；没有注释则打印日志
        if not sym.comment then
            log_warning("missing comment for %s", owner)
        end
        for _, pname in ipairs(doc_params) do
            table.insert(args_list, pname)
        end
    else
        local cpp_params = parse_cpp_params(sym.args)
        local doc_set = {}
        for _, pname in ipairs(doc_params) do
            doc_set[pname] = true
        end
        -- C++ 函数的参数列表为准，缺少注释的参数按类型推导并打印日志
        for _, p in ipairs(cpp_params) do
            table.insert(args_list, p.name)
            if not doc_set[p.name] then
                log_warning("Parameter %s missing comment in %s", p.name, owner)
                write_func("---@param " .. p.name .. " " .. map_type(p.type))
            end
        end
    end

    -- Lua 变长参数 ... 必须放在最后
    local has_vararg = false
    local ordered_args = {}
    for _, pname in ipairs(args_list) do
        if pname == "..." then
            has_vararg = true
        else
            ordered_args[#ordered_args + 1] = pname
        end
    end
    if has_vararg then
        ordered_args[#ordered_args + 1] = "..."
    end
    local args_str = table.concat(ordered_args, ", ")

    if is_method then
        write_func(string.format("function %s:%s(%s)", mod_name, func_lua_name, args_str))
    else
        write_func(string.format("function %s.%s(%s)", mod_name, func_lua_name, args_str))
    end
    write_func("end\n")
end

local function write_exports(modules, classes)
    for _, mod in ipairs(modules) do
        local out = {}
        local function write(str)
            table.insert(out, str)
        end
        write("---@diagnostic disable: missing-return\n")
        write(string.format("-- 导出模块: %s", mod.lua_name))
        write(string.format("%s = {}", mod.lua_name))
        write("\n")

        for _, func in ipairs(mod.funcs) do
            if func.sym then
                generate_function_lua(func.sym, mod.lua_name, false, func.lua_name, write)
            else
                write(string.format("function %s.%s(...)", mod.lua_name, func.lua_name))
                write("end\n")
            end
        end

        local out_str = table.concat(out, "\n")
        local file_name = string.lower(mod.lua_name) .. ".lua"
        local out_file = export_dir .. "__" .. file_name
        local f = io.open(out_file, "wb")
        if f then
            f:write(out_str)
            f:close()
        else
            log_error("failed to write export file: %s", out_file)
        end
    end

    for _, cls in ipairs(classes) do
        local out = {}
        local function write(str)
            table.insert(out, str)
        end
        write("---@diagnostic disable: missing-return\n")
        write(string.format("-- 导出类: %s", cls.lua_name))
        write(string.format("%s = {}", cls.lua_name))

        if #cls.vars > 0 then
            for _, v in ipairs(cls.vars) do
                local val = v.sym and v.sym.val or "0"
                write(string.format("%s.%s = %s", cls.lua_name, v.lua_name, val))
            end
            write("")
        end

        for _, func in ipairs(cls.methods) do
            if func.sym then
                generate_function_lua(func.sym, cls.lua_name, true, func.lua_name, write)
            else
                write(string.format("function %s:%s(...)", cls.lua_name, func.lua_name))
                write("end\n")
            end
        end

        local out_str = table.concat(out, "\n")
        local file_name = string.lower(cls.lua_name) .. ".lua"
        local out_file = export_dir .. "__" .. file_name
        local f = io.open(out_file, "wb")
        if f then
            f:write(out_str)
            f:close()
        else
            log_error("failed to write export file: %s", out_file)
        end
    end
end

local function main()
    local beg = os.clock()

    -- 1. 解析入口 INCLUDE，忽略预处理条件，加载所有头文件
    if not load_includes() then
        return
    end

    -- 2. 解析 llib.cpp 中的模块、类和注册表
    local modules, classes, llib_clean = parse_llib()

    -- 3. 解析 LUA_LIB_OPEN 的 luaL_Reg 模块
    parse_lua_lib_open(llib_clean, modules)

    -- 4. 以头文件声明为准定位符号并输出日志
    resolve_symbols(modules, classes)

    -- 5. 写入导出文件
    write_exports(modules, classes)

    print(string.format("export done, errors %d, time %.3fs", error_count, os.clock() - beg))
end

main()
