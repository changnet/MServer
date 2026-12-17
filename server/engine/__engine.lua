---@diagnostic disable: missing-return

-- 导出模块: Engine
Engine = {}


---@brief 设置信号的行为
---@param sig 信号id
---@param mask 0按默认行为处理信号 1忽略该信号 其他值则统一回调到脚本处理
function Engine.signal_mask(sig, mask)
end

--- 获取信号掩码并重置原有信号掩码
function Engine.signal_mask_once()
end

--- 把线程添加到管理器，用于消息转发
---@param addr 线程地址
---@param ctx 线程指针
function Engine.add_thread_ctx(addr, ctx)
end

--- 把线程从管理器删除
---@param addr 线程地址
function Engine.del_thread_ctx(addr)
end

--- 获取一个线程指针
---@param addr 线程地址
function Engine.get_thread_ctx(addr)
end

--- 获取实时帧时间(进程启动到当前的时间(CLOCK_MONOTONIC))
---@return 进程运行时间（毫秒）
function Engine.steady_clock()
end

--- 获取实时utc时间
---@return utc时间（毫秒）
function Engine.system_clock()
end

--- 获取帧utc时间戳(单位秒)
function Engine.time()
end

--- 获取帧时间（毫秒）
function Engine.clock()
end

--- 获取帧utc时间戳(单位毫秒)
function Engine.time_ms()
end

--- 更新线程帧时间
function Engine.update()
end

---@brief 让当前线程睡眠指定时间
---@param ms 毫秒
function Engine.sleep(ms)
end

---@brief 设置当前线程的名字
---@param name 线程名字，最大16字符（包括\0结尾）
function Engine.set_thread_name(name)
end
