---@diagnostic disable: missing-return

-- 导出类: Socket
Socket = {}
Socket.PT_HTTP = 1
Socket.PT_STREAM = 2
Socket.PT_WEBSOCKET = 3
Socket.PT_UDPSTREAM = 4
Socket.PT_KCPSTREAM = 5
Socket.IOT_TCP = 1
Socket.IOT_SSL = 2
Socket.IOT_UDP = 3
Socket.IOT_KCP = 4
Socket.AF_INET = 0
Socket.AF_INET6 = 0
Socket.SOCK_STREAM = 0
Socket.SOCK_DGRAM = 0

function Socket:fd()
end

--- 启动socket事件监听
---@param addr 当前worker地址
---@param fd 文件描述符
---@param ... 其他数据，比如需要监听的事件 EV_READ等
---@return bool 是否成功
function Socket:start(addr, fd, ...)
end

--- 停止socket事件监听(等待另一个线程处理完)并自动close
---@param flush 发送缓冲区中的数据再停止
---@return 是否成功（如果当前socket未曾调用start，则会停止失败）
function Socket:stop(flush)
end

---@brief 开始监听链接
---@param host 监听的ip
---@param port 监听的端口
---@return 文件描述符，错误返回-1
function Socket:listen(host, port)
end

---@brief 发起连接
---@param host 连接的ip
---@param port 连接的端口
---@return 文件描述符，错误返回-1
function Socket:connect(host, port)
end

--- 尝试接受一个fd
---@return 成功返回fd，失败返回-1，后面带错误码
function Socket:accept()
end

--- 获取当前socket的事件
function Socket:get_event()
end

---@brief 设置当前socket的事件
---@param ev 事件，例如EV_READ
function Socket:set_event(ev)
end

---@brief 设置io读写的类型，并创建对应的读写对象
---@param io_type io读写方式，io或者ssl_io
function Socket:set_io(io_type)
end

function Socket:get_io()
end

---@brief 设置消息打包的类型
---@param packet_type PT_HTTP等类型
function Socket:set_packet(packet_type)
end

--- 远端是否已关闭链接
function Socket:is_remote_close()
end

--- 验证connect是否成功
---@return 成功0 失败返回非0错误码
function Socket:is_connect_success()
end

---@brief 设置缓冲区的参数
---@param send_max 发送缓冲区大小（字节）
---@param recv_max 接收缓冲区大小（字节）
---@param mask 缓冲区溢出时处理方式
function Socket:set_buffer_params(send_max, recv_max, mask)
end

--- 初始化io
function Socket:io_init_accept()
end

--- 初始化io
function Socket:io_init_connect()
end

--- 打包并发送数据（经过当前socket的Packet）
function Socket:send_pkt()
end

---@brief 裸发：原样写入发送缓冲区，不经过Packet
--- 用于http响应、websocket握手这类已经自行组好完整报文的场景
---@param arg1 数据，string或者lightuserdata
---@param arg2 数据长度，lightuserdata时必填
function Socket:send(arg1, arg2)
end

---@brief 把unpack返回的24字节地址解析成ip和port（link-local的ip带%scope）
---@return ip地址, 端口
function Socket:get_udp_addr()
end

---@brief 设置io的参数
---@param key 参数key
---@param val 参数val
function Socket:set_io_option(key, val)
end

--- 发送控制帧（websocket专用）
function Socket:send_ctrl()
end

---@brief 获取ip地址及端口
---@return ip地址, 端口
function Socket:address()
end

--- 获取http头数据，仅当前socket的packet为http有效
function Socket:get_http_header()
end

--- 在socket关闭时解析剩下的数据，仅http适用
function Socket:unpack_on_closed()
end

--- 获取当前的错误码
function Socket:get_errno()
end

--- 解析收到的数据，根据不同的packet类型返回不同数据
---@return 类型编码，数据1，数据2，数据3，...
function Socket:unpack()
end

--- 收到另一个线程关闭事件时，关闭socket，
--- 不要在业务逻辑中直接调用此函数，应该调用stop
---@return 错误码
function Socket:close()
end

---@brief 启用TCP的keep alive
---@param time 多少秒无通信后开始发送keep alive包
---@param interval 间隔多少秒发一次
---@param probes 总共发多少次
function Socket:set_keep_alive(time, interval, probes)
end

---@brief 启用TCP的 user timeout，windows无效
---@param timeout 单位milliseconds
function Socket:set_user_timeout(timeout)
end

--- 启用或者关闭TCP_NODELAY选项
---@param opt 1启用nodelay 0关闭
function Socket:set_nodelay(opt)
end

---@brief 设置socket读写的事件
---@param events 事件，例如EV_READ
function Socket:set_watcher_event(events)
end

---@brief 设置当前socket的版本
---@param af_type 高16位表示AF_INET/AF_INET6，8位表示TCP/UDP，8位表示其他参数：0x01=ipv6only
function Socket:set_af_type(af_type)
end
