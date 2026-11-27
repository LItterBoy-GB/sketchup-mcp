require 'sketchup'
require 'json'
require 'socket'
require 'thread'
require 'fileutils'
require 'tmpdir'
require 'securerandom'

puts "MCP Extension loading..."
SKETCHUP_CONSOLE.show rescue nil

module SU_MCP
  class Server
    DEFAULT_PORT = 9876
    CLIENT_READ_TIMEOUT_SEC = 0.5
    CLIENT_WRITE_TIMEOUT_SEC = 5.0
    IO_WORKER_COUNT = 8
    MAX_QUEUED_LOGS = 256
    MAX_LOGS_PER_TICK = 32
    SETTINGS_NAMESPACE = "SU_MCP"
    SETTINGS_PORT_KEY = "port"
    INSTANCE_REGISTRY_SCHEMA_VERSION = 1
    INSTANCE_PROTOCOL_VERSION = 1
    EVAL_RUBY_UI_GUARD_METHODS = [:messagebox, :openpanel, :savepanel, :inputbox].freeze
    EVAL_RUBY_UI_FALLBACK_CONSTANTS = {
      MB_OK: 0,
      MB_OKCANCEL: 1,
      MB_ABORTRETRYIGNORE: 2,
      MB_YESNOCANCEL: 3,
      MB_YESNO: 4,
      MB_RETRYCANCEL: 5,
      IDOK: 1,
      IDCANCEL: 2,
      IDABORT: 3,
      IDRETRY: 4,
      IDIGNORE: 5,
      IDYES: 6,
      IDNO: 7
    }.freeze

    attr_reader :port

    def initialize
      @main_thread = Thread.current
      @transport = nil
      @tick_active = false
      @starting = false
      @stopping = false
      @stop_requested = false
      @port = self.class.load_port
      @server = nil
      @running = false
      @timer_id = nil
      @port_command = nil
      @instance_id = SecureRandom.uuid
      @started_at_ms = (Time.now.to_f * 1000).to_i
      
      # Try multiple ways to show console
      begin
        SKETCHUP_CONSOLE.show
      rescue
        begin
          Sketchup.send_action("showRubyPanel:")
        rescue
          UI.start_timer(0) { SKETCHUP_CONSOLE.show }
        end
      end
    end

    def self.load_port
      stored_port = Sketchup.read_default(SETTINGS_NAMESPACE, SETTINGS_PORT_KEY, DEFAULT_PORT)
      port = stored_port.to_i
      valid_port?(port) ? port : DEFAULT_PORT
    end

    def self.valid_port?(port)
      port.is_a?(Integer) && port >= 1 && port <= 65_535
    end

    def log(msg)
      # 后台线程只排队日志，不能调用 SketchUp 控制台或其他 UI API。
      if @main_thread && Thread.current != @main_thread
        transport = Thread.current[:su_mcp_transport]
        begin
          transport[:logs].push(msg, true) if transport
        rescue ThreadError
          # 日志队列有上限；慢 UI 不应阻塞网络线程或无限占用内存。
        end
        return
      end

      write_console_log(msg)
    end

    def write_console_log(msg)
      begin
        SKETCHUP_CONSOLE.write("MCP: #{msg}\n")
      rescue
        puts "MCP: #{msg}"
      end
      STDOUT.flush
    end

    def port_menu_text
      "Current Port: #{@port}"
    end

    def attach_port_command(command)
      @port_command = command
      update_port_menu_text
    end

    def show_current_port
      UI.messagebox("Current MCP port: #{@port}")
    end

    def configure_port
      input = UI.inputbox(["MCP Port"], [@port.to_s], "Sketchup MCP Port")
      return unless input

      new_port = parse_port(input.first)
      unless new_port
        UI.messagebox("Port must be an integer from 1 to 65535.")
        return
      end

      if new_port == @port
        update_port_menu_text
        show_current_port
        return
      end

      was_running = @running
      if set_port(new_port)
        UI.messagebox("MCP server port changed to #{@port}.") if was_running
      else
        UI.messagebox("MCP server port was saved, but the server could not start on #{@port}.")
      end
    end

    def set_port(port)
      ensure_main_thread!
      return false if @starting || @stopping

      new_port = parse_port(port)
      raise ArgumentError, "Port must be an integer from 1 to 65535." unless new_port

      return true if new_port == @port

      was_running = @running
      stop if was_running

      @port = new_port
      Sketchup.write_default(SETTINGS_NAMESPACE, SETTINGS_PORT_KEY, @port)
      update_port_menu_text
      log "Configured server port #{@port}"

      was_running ? start : true
    end

    def start(server_socket = nil)
      ensure_main_thread!
      return false if @starting || @stopping
      return true if @running

      @starting = true
      begin
        log "Starting server on localhost:#{@port}..."
        initialize_eval_ruby_log

        @server = server_socket || TCPServer.new('127.0.0.1', @port)
        log "Server created on port #{@port}"
        write_instance_registry

        # 每轮启动独立持有 socket、队列和连接，旧线程不会消费重启后的请求。
        transport = {
          server: @server, running: true, requests: Queue.new,
          logs: SizedQueue.new(MAX_QUEUED_LOGS), connections: {}, mutex: Mutex.new,
          workers: []
        }
        @transport = transport
        @running = true
        IO_WORKER_COUNT.times do
          transport[:workers] << Thread.new { io_worker_loop(transport) }
        end
        @timer_id = UI.start_timer(0.1, true) { main_tick(transport) }

        log "Server started and listening"
        !@stop_requested
      rescue StandardError => e
        log "Error: #{e.message}"
        log e.backtrace.join("\n")
        stop
        false
      ensure
        @starting = false
        if @stop_requested
          @stop_requested = false
          stop
        end
      end
    end

    def start_on_available_port(start_port = DEFAULT_PORT)
      ensure_main_thread!
      return false if @starting || @stopping
      return true if @running

      first_port = parse_port(start_port)
      unless first_port
        log "Automatic start port must be an integer from 1 to 65535."
        return false
      end

      original_port = @port
      server_socket, selected_port = bind_available_server(first_port)
      unless server_socket
        log "No available MCP port found from #{first_port} through 65535."
        return false
      end

      @port = selected_port
      update_port_menu_text
      unless start(server_socket)
        @port = original_port
        update_port_menu_text
        return false
      end

      begin
        Sketchup.write_default(SETTINGS_NAMESPACE, SETTINGS_PORT_KEY, @port)
      rescue StandardError => e
        log "Failed to save automatically selected port #{@port}: #{e.message}"
      end
      log "Automatically started MCP server on port #{@port}"
      true
    end

    def stop
      ensure_main_thread!
      if @starting
        # 启动中的控制台输出也会泵送消息；等启动栈退出再统一释放资源。
        @stop_requested = true
        return
      end
      return if @stopping

      @stopping = true
      begin
        # 先分离旧资源；清理期间拒绝新的 start/stop/set_port 重入。
        @running = false
        transport = @transport
        server = @server
        timer_id = @timer_id
        @transport = @server = @timer_id = nil
        if transport
          transport[:running] = false
          connections = transport[:mutex].synchronize { transport[:connections].to_a }
          connections.each do |client, reply|
            reply << nil
            client.close unless client.closed?
          rescue IOError, SystemCallError
          end
        end
        begin
          server.close if server && !server.closed?
        rescue IOError, SystemCallError => e
          log "Failed to close listener: #{e.message}"
        end

        log "Stopping server..."
        begin
          UI.stop_timer(timer_id) if timer_id
        rescue StandardError => e
          log "Failed to stop timer: #{e.message}"
        end
        remove_instance_registry
        log "Server stopped"
        # 不在主线程 join/kill：关闭连接并唤醒回复队列，让 I/O 线程自行退出。
      ensure
        @stopping = false
      end
    end

    private

    def ensure_main_thread!
      return if Thread.current == @main_thread

      raise ThreadError, "MCP server lifecycle and dispatch must run on its SketchUp thread"
    end

    def io_worker_loop(transport)
      Thread.current[:su_mcp_transport] = transport
      while transport[:running]
        begin
          next unless IO.select([transport[:server]], nil, nil, 0.1)
          client = transport[:server].accept_nonblock
        rescue IO::WaitReadable
          next
        end
        serve_client(client, transport)
      end
    rescue IOError, SystemCallError => e
      log "I/O worker stopped: #{e.message}" if transport[:running]
    rescue StandardError => e
      log "I/O worker error: #{e.class}: #{e.message}"
    ensure
      Thread.current[:su_mcp_transport] = nil
    end

    def serve_client(client, transport)
      reply = Queue.new
      registered = transport[:mutex].synchronize do
        if transport[:running]
          transport[:connections][client] = reply
          true
        end
      end
      return unless registered

      request = nil
      data = read_client_payload(client)
      return unless data && transport[:running]

      begin
        request = JSON.parse(data)
        raise ArgumentError, "Request must be a JSON object" unless request.is_a?(Hash)

        transport[:requests] << [request, reply]
        response = reply.pop
      rescue JSON::ParserError => e
        log "JSON parse error: #{e.message}"
        response = { jsonrpc: "2.0", id: nil,
                     error: { code: -32700, message: "Parse error" } }
      rescue StandardError => e
        log "Request error: #{e.message}"
        response = { jsonrpc: "2.0", id: request.is_a?(Hash) ? request["id"] : nil,
                     error: { code: -32603, message: e.message } }
      end
      write_json_response(client, response) if response && transport[:running]
    rescue StandardError => e
      log "Client connection ended: #{e.class}: #{e.message}" if transport[:running]
    ensure
      transport[:mutex].synchronize { transport[:connections].delete(client) }
      begin
        client.close unless client.closed?
      rescue IOError, SystemCallError
      end
    end

    def main_tick(transport = @transport)
      ensure_main_thread!
      return if @tick_active || @starting || @stopping || !current_transport?(transport)

      # 必须在日志输出前设置防重入状态；控制台、弹窗等可能在同一主线程重入定时器。
      @tick_active = true
      begin
        flush_transport_logs(transport)
        return unless current_transport?(transport)

        begin
          request, reply = transport[:requests].pop(true)
        rescue ThreadError
          return
        end
        response = dispatch_queued_request(request)
        reply << response if transport[:running]
      rescue StandardError, ScriptError => e
        log "Timer error: #{e.class}: #{e.message}"
        if reply && transport[:running]
          reply << { jsonrpc: "2.0", id: request.is_a?(Hash) ? request["id"] : nil,
                     error: { code: -32603, message: e.message } }
        end
      ensure
        # 内层被拒绝的回调不会进入此 ensure，不能提前释放外层的执行状态。
        @tick_active = false
      end
    end

    def current_transport?(transport)
      @running && transport && transport.equal?(@transport) && transport[:running]
    end

    def flush_transport_logs(transport)
      # 每次回调限制日志量和请求数，避免一次清空队列长时间霸占 UI。
      [transport[:logs].size, MAX_LOGS_PER_TICK].min.times do
        break unless current_transport?(transport)
        write_console_log(transport[:logs].pop(true))
      rescue ThreadError
        break
      end
    end

    def dispatch_queued_request(request)
      if request_expired?(request)
        log "Dropped expired request: #{request.inspect}"
        { jsonrpc: "2.0", id: request["id"],
          error: { code: -32001, message: "Request expired before execution",
                   data: { execution_state: "not_started", type: "RequestExpired" } } }
      else
        handle_jsonrpc_request(request)
      end
    end

    def parse_port(value)
      text = value.to_s.strip
      return nil unless text =~ /\A\d+\z/

      port = text.to_i
      self.class.valid_port?(port) ? port : nil
    end

    def bind_available_server(start_port)
      (start_port..65_535).each do |candidate_port|
        begin
          return [TCPServer.new('127.0.0.1', candidate_port), candidate_port]
        rescue Errno::EADDRINUSE, Errno::EACCES => e
          log "MCP port #{candidate_port} is unavailable: #{e.message}"
        end
      end

      [nil, nil]
    end

    def instance_registry_dir
      File.join(Dir.tmpdir, 'sketchup-mcp', 'instances')
    end

    def instance_registry_path
      File.join(instance_registry_dir, "#{Process.pid}.json")
    end

    def write_instance_registry
      FileUtils.mkdir_p(instance_registry_dir)
      payload = {
        schema_version: INSTANCE_REGISTRY_SCHEMA_VERSION,
        instance_id: @instance_id,
        pid: Process.pid,
        port: @port,
        protocol_version: INSTANCE_PROTOCOL_VERSION,
        started_at_ms: @started_at_ms
      }
      path = instance_registry_path
      temp_path = "#{path}.tmp"
      File.open(temp_path, 'w:UTF-8') { |file| file.write(JSON.generate(payload)) }
      File.delete(path) if File.exist?(path)
      File.rename(temp_path, path)
      log "Registered listener at #{path}"
    rescue StandardError => e
      log "Failed to register listener: #{e.message}"
      File.delete(temp_path) if defined?(temp_path) && File.exist?(temp_path)
    end

    def remove_instance_registry
      path = instance_registry_path
      return unless File.exist?(path)

      payload = JSON.parse(File.read(path, encoding: 'UTF-8'))
      return unless payload['instance_id'] == @instance_id

      File.delete(path)
      log "Removed listener registry #{path}"
    rescue StandardError => e
      log "Failed to remove listener registry: #{e.message}"
    end

    def update_port_menu_text
      return unless @port_command && @port_command.respond_to?(:menu_text=)

      @port_command.menu_text = port_menu_text
    rescue StandardError => e
      log "Failed to update port menu text: #{e.message}"
    end

    def eval_ruby_log_dir
      File.expand_path("../eval_ruby_logs", __dir__)
    end

    def initialize_eval_ruby_log
      FileUtils.mkdir_p(eval_ruby_log_dir)
      timestamp = Time.now.strftime("%Y%m%d_%H%M%S_%L")
      @eval_ruby_log_path = File.join(eval_ruby_log_dir, "eval_ruby_#{timestamp}_#{$$}.rb")

      File.open(@eval_ruby_log_path, "w:UTF-8") do |file|
        file.puts "# SU_MCP eval_ruby session log"
        file.puts "# started_at: #{Time.now.strftime("%Y-%m-%d %H:%M:%S %z")}"
        file.puts "# pid: #{$$}"
        file.puts
      end

      log "eval_ruby session log: #{@eval_ruby_log_path}"
    rescue StandardError => e
      @eval_ruby_log_path = nil
      log "Failed to initialize eval_ruby session log: #{e.message}"
    end

    def append_eval_ruby_log_entry(code:, started_at:, finished_at:, status:, result: nil, error: nil, ui_events: [])
      return unless @eval_ruby_log_path

      duration_ms = ((finished_at - started_at) * 1000.0).round(2)
      File.open(@eval_ruby_log_path, "a:UTF-8") do |file|
        file.puts "# --- eval_ruby start ---"
        file.puts "# time: #{started_at.strftime("%Y-%m-%d %H:%M:%S %z")}"
        file.puts "# status: #{status}"
        file.puts "# duration_ms: #{duration_ms}"
        file.puts "# request_length: #{code.length}"
        file.puts "# result_class: #{result.class}" if status == "success"
        Array(ui_events).each do |event|
          file.puts "# ui_event_api: #{event[:api]}"
          file.puts "# ui_event_args: #{Array(event[:args]).join(', ')}"
          file.puts "# ui_event_result: #{event[:result]}"
        end
        if error
          file.puts "# error_class: #{error.class}"
          file.puts format_eval_ruby_log_comment("error", error.message)
          file.puts "# backtrace:"
          Array(error.backtrace).each { |line| file.puts "#   #{line}" }
        end
        file.puts code
        file.puts "# --- eval_ruby end ---"
        file.puts
      end
    rescue StandardError => e
      log "Failed to append eval_ruby session log: #{e.message}"
    end

    def format_eval_ruby_log_comment(label, value)
      lines = value.to_s.lines.map(&:chomp)
      lines = [""] if lines.empty?
      lines.each_with_index.map do |line, index|
        prefix = index.zero? ? "# #{label}: " : "# #{' ' * label.length}  "
        "#{prefix}#{line}"
      end.join("\n")
    end

    def eval_ruby_ui_guard_enabled?(params)
      value = params["prevent_modal_hang"] || params[:prevent_modal_hang]
      value == true || value.to_s.downcase == "true"
    end

    def with_eval_ruby_ui_guard(ui_events)
      ui_singleton = class << UI; self; end
      originals = {}

      EVAL_RUBY_UI_GUARD_METHODS.each do |method_name|
        if UI.respond_to?(method_name)
          originals[method_name] = { defined: true, method: UI.method(method_name) }
        else
          originals[method_name] = { defined: false }
        end
      end

      server = self
      ui_singleton.define_method(:messagebox) do |*args|
        result = server.send(:eval_ruby_messagebox_result, args)
        server.send(:append_eval_ruby_ui_event, ui_events, "UI.messagebox", args, result)
        result
      end
      ui_singleton.define_method(:openpanel) do |*args|
        result = nil
        server.send(:append_eval_ruby_ui_event, ui_events, "UI.openpanel", args, result)
        result
      end
      ui_singleton.define_method(:savepanel) do |*args|
        result = nil
        server.send(:append_eval_ruby_ui_event, ui_events, "UI.savepanel", args, result)
        result
      end
      ui_singleton.define_method(:inputbox) do |*args|
        result = nil
        server.send(:append_eval_ruby_ui_event, ui_events, "UI.inputbox", args, result)
        result
      end

      yield
    ensure
      if ui_singleton && originals
        originals.each do |method_name, original|
          if original[:defined]
            original_method = original[:method]
            ui_singleton.define_method(method_name, original_method)
          elsif UI.respond_to?(method_name)
            ui_singleton.remove_method(method_name)
          end
        end
      end
    end

    def eval_ruby_messagebox_result(args)
      button_type = args[1]
      mb_ok = eval_ruby_ui_constant(:MB_OK)
      button_type = mb_ok if button_type.nil?
      button_group = button_type.to_i & 0x0F

      cancel_types = [
        eval_ruby_ui_constant(:MB_OKCANCEL),
        eval_ruby_ui_constant(:MB_RETRYCANCEL),
        eval_ruby_ui_constant(:MB_YESNOCANCEL)
      ].compact
      return eval_ruby_ui_constant(:IDCANCEL) if cancel_types.include?(button_group)

      yes_no_types = [eval_ruby_ui_constant(:MB_YESNO)].compact
      return eval_ruby_ui_constant(:IDNO) if yes_no_types.include?(button_group)

      abort_types = [eval_ruby_ui_constant(:MB_ABORTRETRYIGNORE)].compact
      return eval_ruby_ui_constant(:IDABORT) if abort_types.include?(button_group)

      return eval_ruby_ui_constant(:IDOK) if !mb_ok || button_group == mb_ok

      eval_ruby_ui_constant(:IDCANCEL) || eval_ruby_ui_constant(:IDNO) || eval_ruby_ui_constant(:IDOK)
    end

    def eval_ruby_ui_constant(name)
      if Object.const_defined?(name, false)
        Object.const_get(name)
      elsif UI.const_defined?(name, false)
        UI.const_get(name)
      else
        EVAL_RUBY_UI_FALLBACK_CONSTANTS[name]
      end
    end

    def append_eval_ruby_ui_event(ui_events, api, args, result)
      ui_events << {
        api: api,
        args: args.map { |arg| summarize_eval_ruby_ui_arg(arg) },
        result: eval_ruby_ui_result_label(result)
      }
    end

    def summarize_eval_ruby_ui_arg(arg)
      summary = arg.inspect
      summary.length > 200 ? "#{summary[0, 197]}..." : summary
    rescue StandardError
      arg.class.to_s
    end

    def eval_ruby_ui_result_label(result)
      return "nil" if result.nil?

      {
        eval_ruby_ui_constant(:IDOK) => "IDOK",
        eval_ruby_ui_constant(:IDCANCEL) => "IDCANCEL",
        eval_ruby_ui_constant(:IDNO) => "IDNO",
        eval_ruby_ui_constant(:IDABORT) => "IDABORT"
      }.each do |value, label|
        return label if !value.nil? && result == value
      end

      result.inspect
    end

    def read_client_payload(client)
      first_line = read_line_with_timeout(client, CLIENT_READ_TIMEOUT_SEC)
      unless first_line
        log "Client closed or timed out before sending a request"
        return nil
      end

      match = first_line.match(/\AContent-Length:\s*(\d+)\s*\z/i)
      return first_line unless match

      length = match[1].to_i
      while (line = read_line_with_timeout(client, CLIENT_READ_TIMEOUT_SEC))
        break if line == "\r\n" || line == "\n"
      end

      return nil if length <= 0

      body = read_bytes_with_timeout(client, length, CLIENT_READ_TIMEOUT_SEC)
      return nil unless body

      body.force_encoding("UTF-8") if body.respond_to?(:force_encoding)
      body
    rescue EOFError, Errno::ECONNRESET => e
      log "Client closed before sending a request: #{e.message}"
      nil
    end

    def read_line_with_timeout(client, timeout_sec)
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout_sec
      line = +""

      loop do
        remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
        return nil if remaining <= 0
        return nil unless IO.select([client], nil, nil, remaining)

        begin
          char = client.read_nonblock(1)
          line << char
          return line if char == "\n"
        rescue IO::WaitReadable
          next
        rescue EOFError
          return line.empty? ? nil : line
        end
      end
    rescue Errno::ECONNRESET => e
      log "Client closed while reading a request line: #{e.message}"
      nil
    end

    def read_bytes_with_timeout(client, length, timeout_sec)
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout_sec
      data = +""

      while data.bytesize < length
        remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
        if remaining <= 0
          log "Client request body timed out after #{data.bytesize}/#{length} bytes"
          return nil
        end
        return nil unless IO.select([client], nil, nil, remaining)

        begin
          data << client.read_nonblock(length - data.bytesize)
        rescue IO::WaitReadable
          next
        rescue EOFError
          log "Client closed before request body was complete"
          return nil
        end
      end

      data
    rescue Errno::ECONNRESET => e
      log "Client closed while reading request body: #{e.message}"
      nil
    end

    def write_json_response(client, response)
      body = response.to_json
      payload = "Content-Length: #{body.bytesize}\r\n\r\n".b + body.b
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + CLIENT_WRITE_TIMEOUT_SEC
      offset = 0
      while offset < payload.bytesize
        remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
        raise IOError, "Client response write timed out" if remaining <= 0
        raise IOError, "Client response write timed out" unless IO.select(nil, [client], nil, remaining)

        begin
          offset += client.write_nonblock(payload.byteslice(offset, payload.bytesize - offset))
        rescue IO::WaitWritable
          next
        end
      end
    end

    def request_expired?(request)
      meta = request["_mcp"]
      return false unless meta.is_a?(Hash)

      sent_at_ms = meta["sent_at_ms"].to_f
      timeout_ms = meta["timeout_ms"].to_f
      return false if sent_at_ms <= 0 || timeout_ms <= 0

      age_ms = (Time.now.to_f * 1000.0) - sent_at_ms
      age_ms > timeout_ms
    end

    def handle_jsonrpc_request(request)
      log "Handling JSONRPC request: #{request.inspect}"
      
      # Handle direct command format (for backward compatibility)
      if request["command"]
        tool_request = {
          "method" => "tools/call",
          "params" => {
            "name" => request["command"],
            "arguments" => request["parameters"]
          },
          "jsonrpc" => request["jsonrpc"] || "2.0",
          "id" => request["id"]
        }
        log "Converting to tool request: #{tool_request.inspect}"
        return handle_tool_call(tool_request)
      end

      # Handle jsonrpc format
      case request["method"]
      when "tools/call"
        handle_tool_call(request)
      when "resources/list"
        {
          jsonrpc: request["jsonrpc"] || "2.0",
          result: { 
            resources: list_resources,
            success: true
          },
          id: request["id"]
        }
      when "prompts/list"
        {
          jsonrpc: request["jsonrpc"] || "2.0",
          result: { 
            prompts: [],
            success: true
          },
          id: request["id"]
        }
      else
        {
          jsonrpc: request["jsonrpc"] || "2.0",
          error: { 
            code: -32601, 
            message: "Method not found",
            data: { success: false }
          },
          id: request["id"]
        }
      end
    end

    def list_resources
      model = Sketchup.active_model
      return [] unless model
      
      model.entities.map do |entity|
        {
          id: entity.entityID,
          type: entity.typename.downcase
        }
      end
    end

    def get_instance_info
      model = Sketchup.active_model
      selected_page = model && model.pages ? model.pages.selected_page : nil
      info = {
        instance_id: @instance_id,
        pid: Process.pid,
        host: '127.0.0.1',
        port: @port,
        protocol_version: INSTANCE_PROTOCOL_VERSION,
        sketchup_version: Sketchup.version.to_s,
        model_guid: model && model.respond_to?(:guid) ? model.guid.to_s : '',
        model_title: model && model.respond_to?(:title) ? model.title.to_s : '',
        model_path: model && model.respond_to?(:path) ? model.path.to_s : '',
        selected_page: selected_page ? selected_page.name.to_s : ''
      }
      { success: true, result: JSON.generate(info), value: info }
    end

    def handle_tool_call(request)
      log "Handling tool call: #{request.inspect}"
      tool_name = request["params"]["name"]
      args = request["params"]["arguments"]

      begin
        result = case tool_name
        when "ping"
          { success: true, result: "pong" }
        when "get_instance_info"
          get_instance_info
        when "open_model"
          open_model(args)
        when "close_model"
          close_model
        when "create_component"
          create_component(args)
        when "delete_component"
          delete_component(args)
        when "transform_component"
          transform_component(args)
        when "get_selection"
          get_selection
        when "export", "export_scene"
          export_scene(args)
        when "capture_review_views"
          capture_review_views(args)
        when "set_material"
          set_material(args)
        when "boolean_operation"
          boolean_operation(args)
        when "chamfer_edges"
          chamfer_edges(args)
        when "fillet_edges"
          fillet_edges(args)
        when "create_mortise_tenon"
          create_mortise_tenon(args)
        when "create_dovetail"
          create_dovetail(args)
        when "create_finger_joint"
          create_finger_joint(args)
        when "eval_ruby"
          eval_ruby(args)
        else
          raise "Unknown tool: #{tool_name}"
        end

        log "Tool call result: #{result.inspect}"
        if result[:success]
          response_result = {
            content: [{ type: "text", text: result[:result] || "Success" }],
            isError: false,
            success: true,
            resourceId: result[:id]
          }
          response_result[:ui_events] = result[:ui_events] if result[:ui_events]
          if result.key?(:value)
            response_result[:value] = result[:value]
          elsif result.key?(:result)
            response_result[:value] = result[:result]
          else
            response_result[:value] = result.reject { |key, _value| key == :success }
          end
          response = {
            jsonrpc: request["jsonrpc"] || "2.0",
            result: response_result,
            id: request["id"]
          }
          log "Sending success response: #{response.inspect}"
          response
        else
          response = {
            jsonrpc: request["jsonrpc"] || "2.0",
            error: { 
              code: -32603, 
              message: "Operation failed",
              data: { success: false }
            },
            id: request["id"]
          }
          log "Sending error response: #{response.inspect}"
          response
        end
      rescue StandardError, ScriptError => e
        log "Tool call error: #{e.message}"
        response = {
          jsonrpc: request["jsonrpc"] || "2.0",
          error: { 
            code: -32603, 
            message: e.message,
            data: { success: false, type: e.class.name, backtrace: e.backtrace,
                    execution_state: "failed" }
          },
          id: request["id"]
        }
        log "Sending error response: #{response.inspect}"
        response
      end
    end

    def open_model(params)
      path = params && params['path']
      unless path.is_a?(String) && !path.strip.empty? && File.extname(path).casecmp?('.skp')
        raise ArgumentError, 'path must name a .skp file on the SketchUp host'
      end

      path = File.expand_path(path)
      raise ArgumentError, "Model file is missing or unreadable: #{path}" unless File.file?(path) && File.readable?(path)

      change_model do
        raise IOError, "SketchUp could not open model: #{path}" unless Sketchup.open_file(path)
      end
    end

    def close_model
      change_model do |model|
        raise ArgumentError, 'No active model to close' unless model

        closing_path = model.path
        model.close(true)
        # SketchUp can reuse the Ruby Model wrapper when Windows creates a new document.
        raise IOError, 'SketchUp did not close the active model' if Sketchup.active_model&.path == closing_path
      end
    end

    def change_model
      model = Sketchup.active_model
      if model
        original_path = model.path
        filename = original_path.empty? ? 'Untitled.skp' : File.basename(original_path)
        path = File.join(Dir.mktmpdir('sketchup-mcp-model-'), filename)
        raise IOError, "Could not save the active model to #{path}" unless model.save(path)

        backup_path = path
        raise IOError, 'The active model still has unsaved changes after saving' if model.modified?
      end

      yield model
      value = { model_path: Sketchup.active_model&.path, backup_path: backup_path }
      { success: true, result: JSON.generate(value), value: value }
    rescue StandardError => e
      raise unless backup_path

      raise e, "#{e.message} (recovery model: #{backup_path})", e.backtrace
    end

    def create_component(params)
      log "Creating component with params: #{params.inspect}"
      model = Sketchup.active_model
      log "Got active model: #{model.inspect}"
      entities = model.active_entities
      log "Got active entities: #{entities.inspect}"
      
      pos = params["position"] || [0,0,0]
      dims = params["dimensions"] || [1,1,1]
      
      case params["type"]
      when "cube"
        log "Creating cube at position #{pos.inspect} with dimensions #{dims.inspect}"
        
        begin
          group = entities.add_group
          log "Created group: #{group.inspect}"
          
          face = group.entities.add_face(
            [pos[0], pos[1], pos[2]],
            [pos[0] + dims[0], pos[1], pos[2]],
            [pos[0] + dims[0], pos[1] + dims[1], pos[2]],
            [pos[0], pos[1] + dims[1], pos[2]]
          )
          log "Created face: #{face.inspect}"
          
          face.pushpull(dims[2])
          log "Pushed/pulled face by #{dims[2]}"
          
          result = { 
            id: group.entityID,
            success: true
          }
          log "Returning result: #{result.inspect}"
          result
        rescue StandardError => e
          log "Error in create_component: #{e.message}"
          log e.backtrace.join("\n")
          raise
        end
      when "cylinder"
        log "Creating cylinder at position #{pos.inspect} with dimensions #{dims.inspect}"
        
        begin
          # Create a group to contain the cylinder
          group = entities.add_group
          
          # Extract dimensions
          radius = dims[0] / 2.0
          height = dims[2]
          
          # Create a circle at the base
          center = [pos[0] + radius, pos[1] + radius, pos[2]]
          
          # Create points for a circle
          num_segments = 24  # Number of segments for the circle
          circle_points = []
          
          num_segments.times do |i|
            angle = Math::PI * 2 * i / num_segments
            x = center[0] + radius * Math.cos(angle)
            y = center[1] + radius * Math.sin(angle)
            z = center[2]
            circle_points << [x, y, z]
          end
          
          # Create the circular face
          face = group.entities.add_face(circle_points)
          
          # Extrude the face to create the cylinder
          face.pushpull(height)
          
          result = { 
            id: group.entityID,
            success: true
          }
          log "Created cylinder, returning result: #{result.inspect}"
          result
        rescue StandardError => e
          log "Error creating cylinder: #{e.message}"
          log e.backtrace.join("\n")
          raise
        end
      when "sphere"
        log "Creating sphere at position #{pos.inspect} with dimensions #{dims.inspect}"
        
        begin
          # Create a group to contain the sphere
          group = entities.add_group
          
          # Extract dimensions
          radius = dims[0] / 2.0
          center = [pos[0] + radius, pos[1] + radius, pos[2] + radius]
          
          # Use SketchUp's built-in sphere method if available
          if Sketchup::Tools.respond_to?(:create_sphere)
            Sketchup::Tools.create_sphere(center, radius, 24, group.entities)
          else
            # Fallback implementation using polygons
            # Create a UV sphere with latitude and longitude segments
            segments = 16
            
            # Create points for the sphere
            points = []
            for lat_i in 0..segments
              lat = Math::PI * lat_i / segments
              for lon_i in 0..segments
                lon = 2 * Math::PI * lon_i / segments
                x = center[0] + radius * Math.sin(lat) * Math.cos(lon)
                y = center[1] + radius * Math.sin(lat) * Math.sin(lon)
                z = center[2] + radius * Math.cos(lat)
                points << [x, y, z]
              end
            end
            
            # Create faces for the sphere (simplified approach)
            for lat_i in 0...segments
              for lon_i in 0...segments
                i1 = lat_i * (segments + 1) + lon_i
                i2 = i1 + 1
                i3 = i1 + segments + 1
                i4 = i3 + 1
                
                # Create a quad face
                begin
                  group.entities.add_face(points[i1], points[i2], points[i4], points[i3])
                rescue StandardError => e
                  # Skip faces that can't be created (may happen at poles)
                  log "Skipping face: #{e.message}"
                end
              end
            end
          end
          
          result = { 
            id: group.entityID,
            success: true
          }
          log "Created sphere, returning result: #{result.inspect}"
          result
        rescue StandardError => e
          log "Error creating sphere: #{e.message}"
          log e.backtrace.join("\n")
          raise
        end
      when "cone"
        log "Creating cone at position #{pos.inspect} with dimensions #{dims.inspect}"
        
        begin
          # Create a group to contain the cone
          group = entities.add_group
          
          # Extract dimensions
          radius = dims[0] / 2.0
          height = dims[2]
          
          # Create a circle at the base
          center = [pos[0] + radius, pos[1] + radius, pos[2]]
          apex = [center[0], center[1], center[2] + height]
          
          # Create points for a circle
          num_segments = 24  # Number of segments for the circle
          circle_points = []
          
          num_segments.times do |i|
            angle = Math::PI * 2 * i / num_segments
            x = center[0] + radius * Math.cos(angle)
            y = center[1] + radius * Math.sin(angle)
            z = center[2]
            circle_points << [x, y, z]
          end
          
          # Create the circular face for the base
          base = group.entities.add_face(circle_points)
          
          # Create the cone sides
          (0...num_segments).each do |i|
            j = (i + 1) % num_segments
            # Create a triangular face from two adjacent points on the circle to the apex
            group.entities.add_face(circle_points[i], circle_points[j], apex)
          end
          
          result = { 
            id: group.entityID,
            success: true
          }
          log "Created cone, returning result: #{result.inspect}"
          result
        rescue StandardError => e
          log "Error creating cone: #{e.message}"
          log e.backtrace.join("\n")
          raise
        end
      else
        raise "Unknown component type: #{params["type"]}"
      end
    end

    def delete_component(params)
      model = Sketchup.active_model
      
      # Handle ID format - strip quotes if present
      id_str = params["id"].to_s.gsub('"', '')
      log "Looking for entity with ID: #{id_str}"
      
      entity = model.find_entity_by_id(id_str.to_i)
      
      if entity
        log "Found entity: #{entity.inspect}"
        entity.erase!
        { success: true }
      else
        raise "Entity not found"
      end
    end

    def transform_component(params)
      model = Sketchup.active_model
      
      # Handle ID format - strip quotes if present
      id_str = params["id"].to_s.gsub('"', '')
      log "Looking for entity with ID: #{id_str}"
      
      entity = model.find_entity_by_id(id_str.to_i)
      
      if entity
        log "Found entity: #{entity.inspect}"
        
        # Handle position
        if params["position"]
          pos = params["position"]
          log "Transforming position to #{pos.inspect}"
          
          # Create a transformation to move the entity
          translation = Geom::Transformation.translation(Geom::Point3d.new(pos[0], pos[1], pos[2]))
          entity.transform!(translation)
        end
        
        # Handle rotation (in degrees)
        if params["rotation"]
          rot = params["rotation"]
          log "Rotating by #{rot.inspect} degrees"
          
          # Convert to radians
          x_rot = rot[0] * Math::PI / 180
          y_rot = rot[1] * Math::PI / 180
          z_rot = rot[2] * Math::PI / 180
          
          # Apply rotations
          if rot[0] != 0
            rotation = Geom::Transformation.rotation(entity.bounds.center, Geom::Vector3d.new(1, 0, 0), x_rot)
            entity.transform!(rotation)
          end
          
          if rot[1] != 0
            rotation = Geom::Transformation.rotation(entity.bounds.center, Geom::Vector3d.new(0, 1, 0), y_rot)
            entity.transform!(rotation)
          end
          
          if rot[2] != 0
            rotation = Geom::Transformation.rotation(entity.bounds.center, Geom::Vector3d.new(0, 0, 1), z_rot)
            entity.transform!(rotation)
          end
        end
        
        # Handle scale
        if params["scale"]
          scale = params["scale"]
          log "Scaling by #{scale.inspect}"
          
          # Create a transformation to scale the entity
          center = entity.bounds.center
          scaling = Geom::Transformation.scaling(center, scale[0], scale[1], scale[2])
          entity.transform!(scaling)
        end
        
        { success: true, id: entity.entityID }
      else
        raise "Entity not found"
      end
    end

    def get_selection
      model = Sketchup.active_model
      selection = model.selection
      
      log "Getting selection, count: #{selection.length}"
      
      selected_entities = selection.map do |entity|
        {
          id: entity.entityID,
          type: entity.typename.downcase
        }
      end
      
      { success: true, entities: selected_entities }
    end
    
    def export_scene(params)
      log "Exporting scene with params: #{params.inspect}"
      model = Sketchup.active_model
      
      format = params["format"] || "skp"
      
      begin
        # Create a temporary directory for exports
        temp_dir = File.join(ENV['TEMP'] || ENV['TMP'] || Dir.tmpdir, "sketchup_exports")
        FileUtils.mkdir_p(temp_dir) unless Dir.exist?(temp_dir)
        
        # Generate a unique filename
        timestamp = Time.now.strftime("%Y%m%d_%H%M%S")
        filename = "sketchup_export_#{timestamp}"
        
        case format.downcase
        when "skp"
          # Export as SketchUp file
          export_path = File.join(temp_dir, "#{filename}.skp")
          log "Exporting to SketchUp file: #{export_path}"
          model.save(export_path)
          
        when "obj"
          # Export as OBJ file
          export_path = File.join(temp_dir, "#{filename}.obj")
          log "Exporting to OBJ file: #{export_path}"
          
          # Check if OBJ exporter is available
          if Sketchup.require("sketchup.rb")
            options = {
              :triangulated_faces => true,
              :double_sided_faces => true,
              :edges => false,
              :texture_maps => true
            }
            model.export(export_path, options)
          else
            raise "OBJ exporter not available"
          end
          
        when "dae"
          # Export as COLLADA file
          export_path = File.join(temp_dir, "#{filename}.dae")
          log "Exporting to COLLADA file: #{export_path}"
          
          # Check if COLLADA exporter is available
          if Sketchup.require("sketchup.rb")
            options = { :triangulated_faces => true }
            model.export(export_path, options)
          else
            raise "COLLADA exporter not available"
          end
          
        when "stl"
          # Export as STL file
          export_path = File.join(temp_dir, "#{filename}.stl")
          log "Exporting to STL file: #{export_path}"
          
          # Check if STL exporter is available
          if Sketchup.require("sketchup.rb")
            options = { :units => "model" }
            model.export(export_path, options)
          else
            raise "STL exporter not available"
          end
          
        when "png", "jpg", "jpeg"
          # Export as image
          ext = format.downcase == "jpg" ? "jpeg" : format.downcase
          export_path = File.join(temp_dir, "#{filename}.#{ext}")
          log "Exporting to image file: #{export_path}"
          
          # Get the current view
          view = model.active_view
          
          # Set up options for the export
          options = {
            :filename => export_path,
            :width => params["width"] || 1920,
            :height => params["height"] || 1080,
            :antialias => true,
            :transparent => (ext == "png")
          }
          
          # Export the image
          view.write_image(options)
          
        else
          raise "Unsupported export format: #{format}"
        end
        
        log "Export completed successfully to: #{export_path}"
        
        { 
          success: true, 
          path: export_path,
          format: format
        }
      rescue StandardError => e
        log "Error in export_scene: #{e.message}"
        log e.backtrace.join("\n")
        raise
      end
    end

    def capture_review_views(params)
      log "Capturing review views with params: #{params.inspect}"
      model = Sketchup.active_model
      raise "No active model" unless model

      persistent_id = params["persistent_id"].to_i
      raise "persistent_id is required" if persistent_id <= 0

      target = model.find_entity_by_persistent_id(persistent_id)
      raise "Entity not found for persistent_id=#{persistent_id}" unless target

      unless target.respond_to?(:bounds)
        raise "Target entity does not support bounds"
      end
      unless model.entities.include?(target)
        raise "capture_review_views only supports top-level model entities"
      end

      output_dir = params["output_dir"].to_s.strip
      if output_dir.empty?
        output_dir = File.join(ENV["TEMP"] || ENV["TMP"] || Dir.tmpdir, "sketchup_review_views")
      end
      FileUtils.mkdir_p(output_dir)

      width = (params["width"] || 1600).to_i
      height = (params["height"] || 1200).to_i
      hide_others = params.key?("hide_others") ? !!params["hide_others"] : true

      view = model.active_view
      original_camera = view.camera
      original_eye = original_camera.eye
      original_target = original_camera.target
      original_up = original_camera.up
      original_perspective = original_camera.perspective?

      hidden_states = {}
      timestamp = Time.now.strftime("%Y%m%d_%H%M%S")
      base_name = "review_#{persistent_id}_#{timestamp}"

      begin
        if hide_others
          model.entities.each do |entity|
            next unless entity.respond_to?(:hidden?) && entity.respond_to?(:hidden=)
            hidden_states[entity.persistent_id] = entity.hidden?
            entity.hidden = entity != target
          end
        end

        bounds = target.bounds
        center = bounds.center
        width_span = [bounds.width, 1.mm].max
        depth_span = [bounds.depth, 1.mm].max
        height_span = [bounds.height, 1.mm].max
        padding = [width_span, depth_span, height_span].max * 1.8

        captures = {}
        [
          ["front", Geom::Point3d.new(center.x, center.y - padding, center.z), Geom::Vector3d.new(0, 0, 1)],
          ["right", Geom::Point3d.new(center.x + padding, center.y, center.z), Geom::Vector3d.new(0, 0, 1)],
          ["top", Geom::Point3d.new(center.x, center.y, center.z + padding), Geom::Vector3d.new(0, 1, 0)]
        ].each do |name, eye, up|
          camera = Sketchup::Camera.new(eye, center, up, false)
          view.camera = camera
          view.zoom(target)
          view.invalidate

          path = File.join(output_dir, "#{base_name}_#{name}.png")
          unless view.write_image(
            filename: path,
            width: width,
            height: height,
            antialias: true,
            transparent: false
          )
            raise "Failed to write review image: #{path}"
          end
          captures[name] = path
        end

        result = {
          persistent_id: persistent_id,
          name: target.respond_to?(:name) ? target.name : "",
          bounds: {
            min: [bounds.min.x, bounds.min.y, bounds.min.z],
            max: [bounds.max.x, bounds.max.y, bounds.max.z]
          },
          images: captures
        }

        {
          success: true,
          result: JSON.generate(result),
          value: result
        }
      ensure
        if hide_others
          model.entities.each do |entity|
            next unless entity.respond_to?(:hidden?) && entity.respond_to?(:hidden=)
            next unless hidden_states.key?(entity.persistent_id)
            entity.hidden = hidden_states[entity.persistent_id]
          end
        end

        restored_camera = Sketchup::Camera.new(original_eye, original_target, original_up, original_perspective)
        view.camera = restored_camera
        view.invalidate
      end
    end
    
    def set_material(params)
      log "Setting material with params: #{params.inspect}"
      model = Sketchup.active_model
      
      # Handle ID format - strip quotes if present
      id_str = params["id"].to_s.gsub('"', '')
      log "Looking for entity with ID: #{id_str}"
      
      entity = model.find_entity_by_id(id_str.to_i)
      
      if entity
        log "Found entity: #{entity.inspect}"
        
        material_name = params["material"]
        log "Setting material to: #{material_name}"
        
        # Get or create the material
        material = model.materials[material_name]
        if !material
          # Create a new material if it doesn't exist
          material = model.materials.add(material_name)
          
          # Handle color specification
          case material_name.downcase
          when "red"
            material.color = Sketchup::Color.new(255, 0, 0)
          when "green"
            material.color = Sketchup::Color.new(0, 255, 0)
          when "blue"
            material.color = Sketchup::Color.new(0, 0, 255)
          when "yellow"
            material.color = Sketchup::Color.new(255, 255, 0)
          when "cyan", "turquoise"
            material.color = Sketchup::Color.new(0, 255, 255)
          when "magenta", "purple"
            material.color = Sketchup::Color.new(255, 0, 255)
          when "white"
            material.color = Sketchup::Color.new(255, 255, 255)
          when "black"
            material.color = Sketchup::Color.new(0, 0, 0)
          when "brown"
            material.color = Sketchup::Color.new(139, 69, 19)
          when "orange"
            material.color = Sketchup::Color.new(255, 165, 0)
          when "gray", "grey"
            material.color = Sketchup::Color.new(128, 128, 128)
          else
            # If it's a hex color code like "#FF0000"
            if material_name.start_with?("#") && material_name.length == 7
              begin
                r = material_name[1..2].to_i(16)
                g = material_name[3..4].to_i(16)
                b = material_name[5..6].to_i(16)
                material.color = Sketchup::Color.new(r, g, b)
              rescue
                # Default to a wood color if parsing fails
                material.color = Sketchup::Color.new(184, 134, 72)
              end
            else
              # Default to a wood color
              material.color = Sketchup::Color.new(184, 134, 72)
            end
          end
        end
        
        # Apply the material to the entity
        if entity.respond_to?(:material=)
          entity.material = material
        elsif entity.is_a?(Sketchup::Group) || entity.is_a?(Sketchup::ComponentInstance)
          # For groups and components, we need to apply to all faces
          entities = entity.is_a?(Sketchup::Group) ? entity.entities : entity.definition.entities
          entities.grep(Sketchup::Face).each { |face| face.material = material }
        end
        
        { success: true, id: entity.entityID }
      else
        raise "Entity not found"
      end
    end
    
    def boolean_operation(params)
      log "Performing boolean operation with params: #{params.inspect}"
      model = Sketchup.active_model
      
      # Get operation type
      operation_type = params["operation"]
      unless ["union", "difference", "intersection"].include?(operation_type)
        raise "Invalid boolean operation: #{operation_type}. Must be 'union', 'difference', or 'intersection'."
      end
      
      # Get target and tool entities
      target_id = params["target_id"].to_s.gsub('"', '')
      tool_id = params["tool_id"].to_s.gsub('"', '')
      
      log "Looking for target entity with ID: #{target_id}"
      target_entity = model.find_entity_by_id(target_id.to_i)
      
      log "Looking for tool entity with ID: #{tool_id}"
      tool_entity = model.find_entity_by_id(tool_id.to_i)
      
      unless target_entity && tool_entity
        missing = []
        missing << "target" unless target_entity
        missing << "tool" unless tool_entity
        raise "Entity not found: #{missing.join(', ')}"
      end
      
      # Ensure both entities are groups or component instances
      unless (target_entity.is_a?(Sketchup::Group) || target_entity.is_a?(Sketchup::ComponentInstance)) &&
             (tool_entity.is_a?(Sketchup::Group) || tool_entity.is_a?(Sketchup::ComponentInstance))
        raise "Boolean operations require groups or component instances"
      end
      
      # Create a new group to hold the result
      result_group = model.active_entities.add_group
      
      # Perform the boolean operation
      case operation_type
      when "union"
        log "Performing union operation"
        perform_union(target_entity, tool_entity, result_group)
      when "difference"
        log "Performing difference operation"
        perform_difference(target_entity, tool_entity, result_group)
      when "intersection"
        log "Performing intersection operation"
        perform_intersection(target_entity, tool_entity, result_group)
      end
      
      # Clean up original entities if requested
      if params["delete_originals"]
        target_entity.erase! if target_entity.valid?
        tool_entity.erase! if tool_entity.valid?
      end
      
      # Return the result
      { 
        success: true, 
        id: result_group.entityID
      }
    end
    
    def perform_union(target, tool, result_group)
      model = Sketchup.active_model
      
      # Create temporary copies of the target and tool
      target_copy = target.copy
      tool_copy = tool.copy
      
      # Get the transformation of each entity
      target_transform = target.transformation
      tool_transform = tool.transformation
      
      # Apply the transformations to the copies
      target_copy.transform!(target_transform)
      tool_copy.transform!(tool_transform)
      
      # Get the entities from the copies
      target_entities = target_copy.is_a?(Sketchup::Group) ? target_copy.entities : target_copy.definition.entities
      tool_entities = tool_copy.is_a?(Sketchup::Group) ? tool_copy.entities : tool_copy.definition.entities
      
      # Copy all entities from target to result
      target_entities.each do |entity|
        entity.copy(result_group.entities)
      end
      
      # Copy all entities from tool to result
      tool_entities.each do |entity|
        entity.copy(result_group.entities)
      end
      
      # Clean up temporary copies
      target_copy.erase!
      tool_copy.erase!
      
      # Outer shell - this will merge overlapping geometry
      result_group.entities.outer_shell
    end
    
    def perform_difference(target, tool, result_group)
      model = Sketchup.active_model
      
      # Create temporary copies of the target and tool
      target_copy = target.copy
      tool_copy = tool.copy
      
      # Get the transformation of each entity
      target_transform = target.transformation
      tool_transform = tool.transformation
      
      # Apply the transformations to the copies
      target_copy.transform!(target_transform)
      tool_copy.transform!(tool_transform)
      
      # Get the entities from the copies
      target_entities = target_copy.is_a?(Sketchup::Group) ? target_copy.entities : target_copy.definition.entities
      tool_entities = tool_copy.is_a?(Sketchup::Group) ? tool_copy.entities : tool_copy.definition.entities
      
      # Copy all entities from target to result
      target_entities.each do |entity|
        entity.copy(result_group.entities)
      end
      
      # Create a temporary group for the tool
      temp_tool_group = model.active_entities.add_group
      
      # Copy all entities from tool to temp group
      tool_entities.each do |entity|
        entity.copy(temp_tool_group.entities)
      end
      
      # Subtract the tool from the result
      result_group.entities.subtract(temp_tool_group.entities)
      
      # Clean up temporary copies and groups
      target_copy.erase!
      tool_copy.erase!
      temp_tool_group.erase!
    end
    
    def perform_intersection(target, tool, result_group)
      model = Sketchup.active_model
      
      # Create temporary copies of the target and tool
      target_copy = target.copy
      tool_copy = tool.copy
      
      # Get the transformation of each entity
      target_transform = target.transformation
      tool_transform = tool.transformation
      
      # Apply the transformations to the copies
      target_copy.transform!(target_transform)
      tool_copy.transform!(tool_transform)
      
      # Get the entities from the copies
      target_entities = target_copy.is_a?(Sketchup::Group) ? target_copy.entities : target_copy.definition.entities
      tool_entities = tool_copy.is_a?(Sketchup::Group) ? tool_copy.entities : tool_copy.definition.entities
      
      # Create temporary groups for target and tool
      temp_target_group = model.active_entities.add_group
      temp_tool_group = model.active_entities.add_group
      
      # Copy all entities from target and tool to temp groups
      target_entities.each do |entity|
        entity.copy(temp_target_group.entities)
      end
      
      tool_entities.each do |entity|
        entity.copy(temp_tool_group.entities)
      end
      
      # Perform the intersection
      result_group.entities.intersect_with(temp_target_group.entities, temp_tool_group.entities)
      
      # Clean up temporary copies and groups
      target_copy.erase!
      tool_copy.erase!
      temp_target_group.erase!
      temp_tool_group.erase!
    end
    
    def chamfer_edges(params)
      log "Chamfering edges with params: #{params.inspect}"
      model = Sketchup.active_model
      
      # Get entity ID
      entity_id = params["entity_id"].to_s.gsub('"', '')
      log "Looking for entity with ID: #{entity_id}"
      
      entity = model.find_entity_by_id(entity_id.to_i)
      unless entity
        raise "Entity not found: #{entity_id}"
      end
      
      # Ensure entity is a group or component instance
      unless entity.is_a?(Sketchup::Group) || entity.is_a?(Sketchup::ComponentInstance)
        raise "Chamfer operation requires a group or component instance"
      end
      
      # Get the distance parameter
      distance = params["distance"] || 0.5
      
      # Get the entities collection
      entities = entity.is_a?(Sketchup::Group) ? entity.entities : entity.definition.entities
      
      # Find all edges in the entity
      edges = entities.grep(Sketchup::Edge)
      
      # If specific edges are provided, filter the edges
      if params["edge_indices"] && params["edge_indices"].is_a?(Array)
        edge_indices = params["edge_indices"]
        edges = edges.select.with_index { |_, i| edge_indices.include?(i) }
      end
      
      # Create a new group to hold the result
      result_group = model.active_entities.add_group
      
      # Copy all entities from the original to the result
      entities.each do |e|
        e.copy(result_group.entities)
      end
      
      # Get the edges in the result group
      result_edges = result_group.entities.grep(Sketchup::Edge)
      
      # If specific edges were provided, filter the result edges
      if params["edge_indices"] && params["edge_indices"].is_a?(Array)
        edge_indices = params["edge_indices"]
        result_edges = result_edges.select.with_index { |_, i| edge_indices.include?(i) }
      end
      
      # Perform the chamfer operation
      begin
        # Create a transformation for the chamfer
        chamfer_transform = Geom::Transformation.scaling(1.0 - distance)
        
        # For each edge, create a chamfer
        result_edges.each do |edge|
          # Get the faces connected to this edge
          faces = edge.faces
          next if faces.length < 2
          
          # Get the start and end points of the edge
          start_point = edge.start.position
          end_point = edge.end.position
          
          # Calculate the midpoint of the edge
          midpoint = Geom::Point3d.new(
            (start_point.x + end_point.x) / 2.0,
            (start_point.y + end_point.y) / 2.0,
            (start_point.z + end_point.z) / 2.0
          )
          
          # Create a chamfer by creating a new face
          # This is a simplified approach - in a real implementation,
          # you would need to handle various edge cases
          new_points = []
          
          # For each vertex of the edge
          [edge.start, edge.end].each do |vertex|
            # Get all edges connected to this vertex
            connected_edges = vertex.edges - [edge]
            
            # For each connected edge
            connected_edges.each do |connected_edge|
              # Get the other vertex of the connected edge
              other_vertex = (connected_edge.vertices - [vertex])[0]
              
              # Calculate a point along the connected edge
              direction = other_vertex.position - vertex.position
              new_point = vertex.position.offset(direction, distance)
              
              new_points << new_point
            end
          end
          
          # Create a new face using the new points
          if new_points.length >= 3
            result_group.entities.add_face(new_points)
          end
        end
        
        # Clean up the original entity if requested
        if params["delete_original"]
          entity.erase! if entity.valid?
        end
        
        # Return the result
        { 
          success: true, 
          id: result_group.entityID
        }
      rescue StandardError => e
        log "Error in chamfer_edges: #{e.message}"
        log e.backtrace.join("\n")
        
        # Clean up the result group if there was an error
        result_group.erase! if result_group.valid?
        
        raise
      end
    end
    
    def fillet_edges(params)
      log "Filleting edges with params: #{params.inspect}"
      model = Sketchup.active_model
      
      # Get entity ID
      entity_id = params["entity_id"].to_s.gsub('"', '')
      log "Looking for entity with ID: #{entity_id}"
      
      entity = model.find_entity_by_id(entity_id.to_i)
      unless entity
        raise "Entity not found: #{entity_id}"
      end
      
      # Ensure entity is a group or component instance
      unless entity.is_a?(Sketchup::Group) || entity.is_a?(Sketchup::ComponentInstance)
        raise "Fillet operation requires a group or component instance"
      end
      
      # Get the radius parameter
      radius = params["radius"] || 0.5
      
      # Get the number of segments for the fillet
      segments = params["segments"] || 8
      
      # Get the entities collection
      entities = entity.is_a?(Sketchup::Group) ? entity.entities : entity.definition.entities
      
      # Find all edges in the entity
      edges = entities.grep(Sketchup::Edge)
      
      # If specific edges are provided, filter the edges
      if params["edge_indices"] && params["edge_indices"].is_a?(Array)
        edge_indices = params["edge_indices"]
        edges = edges.select.with_index { |_, i| edge_indices.include?(i) }
      end
      
      # Create a new group to hold the result
      result_group = model.active_entities.add_group
      
      # Copy all entities from the original to the result
      entities.each do |e|
        e.copy(result_group.entities)
      end
      
      # Get the edges in the result group
      result_edges = result_group.entities.grep(Sketchup::Edge)
      
      # If specific edges were provided, filter the result edges
      if params["edge_indices"] && params["edge_indices"].is_a?(Array)
        edge_indices = params["edge_indices"]
        result_edges = result_edges.select.with_index { |_, i| edge_indices.include?(i) }
      end
      
      # Perform the fillet operation
      begin
        # For each edge, create a fillet
        result_edges.each do |edge|
          # Get the faces connected to this edge
          faces = edge.faces
          next if faces.length < 2
          
          # Get the start and end points of the edge
          start_point = edge.start.position
          end_point = edge.end.position
          
          # Calculate the midpoint of the edge
          midpoint = Geom::Point3d.new(
            (start_point.x + end_point.x) / 2.0,
            (start_point.y + end_point.y) / 2.0,
            (start_point.z + end_point.z) / 2.0
          )
          
          # Calculate the edge vector
          edge_vector = end_point - start_point
          edge_length = edge_vector.length
          
          # Create points for the fillet curve
          fillet_points = []
          
          # Create a series of points along a circular arc
          (0..segments).each do |i|
            angle = Math::PI * i / segments
            
            # Calculate the point on the arc
            x = midpoint.x + radius * Math.cos(angle)
            y = midpoint.y + radius * Math.sin(angle)
            z = midpoint.z
            
            fillet_points << Geom::Point3d.new(x, y, z)
          end
          
          # Create edges connecting the fillet points
          (0...fillet_points.length - 1).each do |i|
            result_group.entities.add_line(fillet_points[i], fillet_points[i+1])
          end
          
          # Create a face from the fillet points
          if fillet_points.length >= 3
            result_group.entities.add_face(fillet_points)
          end
        end
        
        # Clean up the original entity if requested
        if params["delete_original"]
          entity.erase! if entity.valid?
        end
        
        # Return the result
        { 
          success: true, 
          id: result_group.entityID
        }
      rescue StandardError => e
        log "Error in fillet_edges: #{e.message}"
        log e.backtrace.join("\n")
        
        # Clean up the result group if there was an error
        result_group.erase! if result_group.valid?
        
        raise
      end
    end
    
    def create_mortise_tenon(params)
      log "Creating mortise and tenon joint with params: #{params.inspect}"
      model = Sketchup.active_model
      
      # Get the mortise and tenon board IDs
      mortise_id = params["mortise_id"].to_s.gsub('"', '')
      tenon_id = params["tenon_id"].to_s.gsub('"', '')
      
      log "Looking for mortise board with ID: #{mortise_id}"
      mortise_board = model.find_entity_by_id(mortise_id.to_i)
      
      log "Looking for tenon board with ID: #{tenon_id}"
      tenon_board = model.find_entity_by_id(tenon_id.to_i)
      
      unless mortise_board && tenon_board
        missing = []
        missing << "mortise board" unless mortise_board
        missing << "tenon board" unless tenon_board
        raise "Entity not found: #{missing.join(', ')}"
      end
      
      # Ensure both entities are groups or component instances
      unless (mortise_board.is_a?(Sketchup::Group) || mortise_board.is_a?(Sketchup::ComponentInstance)) &&
             (tenon_board.is_a?(Sketchup::Group) || tenon_board.is_a?(Sketchup::ComponentInstance))
        raise "Mortise and tenon operation requires groups or component instances"
      end
      
      # Get joint parameters
      width = params["width"] || 1.0
      height = params["height"] || 1.0
      depth = params["depth"] || 1.0
      offset_x = params["offset_x"] || 0.0
      offset_y = params["offset_y"] || 0.0
      offset_z = params["offset_z"] || 0.0
      
      # Get the bounds of both boards
      mortise_bounds = mortise_board.bounds
      tenon_bounds = tenon_board.bounds
      
      # Determine the face to place the joint on based on the relative positions of the boards
      mortise_center = mortise_bounds.center
      tenon_center = tenon_bounds.center
      
      # Calculate the direction vector from mortise to tenon
      direction_vector = tenon_center - mortise_center
      
      # Determine which face of the mortise board is closest to the tenon board
      mortise_face_direction = determine_closest_face(direction_vector)
      
      # Create the mortise (hole) in the mortise board
      mortise_result = create_mortise(
        mortise_board, 
        width, 
        height, 
        depth, 
        mortise_face_direction,
        mortise_bounds,
        offset_x, 
        offset_y, 
        offset_z
      )
      
      # Determine which face of the tenon board is closest to the mortise board
      tenon_face_direction = determine_closest_face(direction_vector.reverse)
      
      # Create the tenon (projection) on the tenon board
      tenon_result = create_tenon(
        tenon_board, 
        width, 
        height, 
        depth, 
        tenon_face_direction,
        tenon_bounds,
        offset_x, 
        offset_y, 
        offset_z
      )
      
      # Return the result
      { 
        success: true, 
        mortise_id: mortise_result[:id],
        tenon_id: tenon_result[:id]
      }
    end
    
    def determine_closest_face(direction_vector)
      # Normalize the direction vector
      direction_vector.normalize!
      
      # Determine which axis has the largest component
      x_abs = direction_vector.x.abs
      y_abs = direction_vector.y.abs
      z_abs = direction_vector.z.abs
      
      if x_abs >= y_abs && x_abs >= z_abs
        # X-axis is dominant
        return direction_vector.x > 0 ? :east : :west
      elsif y_abs >= x_abs && y_abs >= z_abs
        # Y-axis is dominant
        return direction_vector.y > 0 ? :north : :south
      else
        # Z-axis is dominant
        return direction_vector.z > 0 ? :top : :bottom
      end
    end
    
    def create_mortise(board, width, height, depth, face_direction, bounds, offset_x, offset_y, offset_z)
      model = Sketchup.active_model
      
      # Get the board's entities
      entities = board.is_a?(Sketchup::Group) ? board.entities : board.definition.entities
      
      # Calculate the position of the mortise based on the face direction
      mortise_position = calculate_position_on_face(face_direction, bounds, width, height, depth, offset_x, offset_y, offset_z)
      
      log "Creating mortise at position: #{mortise_position.inspect} with dimensions: #{[width, height, depth].inspect}"
      
      # Create a box for the mortise
      mortise_group = entities.add_group
      
      # Create the mortise box with the correct orientation
      case face_direction
      when :east, :west
        # Mortise on east or west face (YZ plane)
        mortise_face = mortise_group.entities.add_face(
          [mortise_position[0], mortise_position[1], mortise_position[2]],
          [mortise_position[0], mortise_position[1] + width, mortise_position[2]],
          [mortise_position[0], mortise_position[1] + width, mortise_position[2] + height],
          [mortise_position[0], mortise_position[1], mortise_position[2] + height]
        )
        mortise_face.pushpull(face_direction == :east ? -depth : depth)
      when :north, :south
        # Mortise on north or south face (XZ plane)
        mortise_face = mortise_group.entities.add_face(
          [mortise_position[0], mortise_position[1], mortise_position[2]],
          [mortise_position[0] + width, mortise_position[1], mortise_position[2]],
          [mortise_position[0] + width, mortise_position[1], mortise_position[2] + height],
          [mortise_position[0], mortise_position[1], mortise_position[2] + height]
        )
        mortise_face.pushpull(face_direction == :north ? -depth : depth)
      when :top, :bottom
        # Mortise on top or bottom face (XY plane)
        mortise_face = mortise_group.entities.add_face(
          [mortise_position[0], mortise_position[1], mortise_position[2]],
          [mortise_position[0] + width, mortise_position[1], mortise_position[2]],
          [mortise_position[0] + width, mortise_position[1] + height, mortise_position[2]],
          [mortise_position[0], mortise_position[1] + height, mortise_position[2]]
        )
        mortise_face.pushpull(face_direction == :top ? -depth : depth)
      end
      
      # Subtract the mortise from the board
      entities.subtract(mortise_group.entities)
      
      # Clean up the temporary group
      mortise_group.erase!
      
      # Return the result
      { 
        success: true, 
        id: board.entityID
      }
    end
    
    def create_tenon(board, width, height, depth, face_direction, bounds, offset_x, offset_y, offset_z)
      model = Sketchup.active_model
      
      # Get the board's entities
      entities = board.is_a?(Sketchup::Group) ? board.entities : board.definition.entities
      
      # Calculate the position of the tenon based on the face direction
      tenon_position = calculate_position_on_face(face_direction, bounds, width, height, depth, offset_x, offset_y, offset_z)
      
      log "Creating tenon at position: #{tenon_position.inspect} with dimensions: #{[width, height, depth].inspect}"
      
      # Create a box for the tenon
      tenon_group = model.active_entities.add_group
      
      # Create the tenon box with the correct orientation
      case face_direction
      when :east, :west
        # Tenon on east or west face (YZ plane)
        tenon_face = tenon_group.entities.add_face(
          [tenon_position[0], tenon_position[1], tenon_position[2]],
          [tenon_position[0], tenon_position[1] + width, tenon_position[2]],
          [tenon_position[0], tenon_position[1] + width, tenon_position[2] + height],
          [tenon_position[0], tenon_position[1], tenon_position[2] + height]
        )
        tenon_face.pushpull(face_direction == :east ? depth : -depth)
      when :north, :south
        # Tenon on north or south face (XZ plane)
        tenon_face = tenon_group.entities.add_face(
          [tenon_position[0], tenon_position[1], tenon_position[2]],
          [tenon_position[0] + width, tenon_position[1], tenon_position[2]],
          [tenon_position[0] + width, tenon_position[1], tenon_position[2] + height],
          [tenon_position[0], tenon_position[1], tenon_position[2] + height]
        )
        tenon_face.pushpull(face_direction == :north ? depth : -depth)
      when :top, :bottom
        # Tenon on top or bottom face (XY plane)
        tenon_face = tenon_group.entities.add_face(
          [tenon_position[0], tenon_position[1], tenon_position[2]],
          [tenon_position[0] + width, tenon_position[1], tenon_position[2]],
          [tenon_position[0] + width, tenon_position[1] + height, tenon_position[2]],
          [tenon_position[0], tenon_position[1] + height, tenon_position[2]]
        )
        tenon_face.pushpull(face_direction == :top ? depth : -depth)
      end
      
      # Get the transformation of the board
      board_transform = board.transformation
      
      # Apply the inverse transformation to the tenon group
      tenon_group.transform!(board_transform.inverse)
      
      # Union the tenon with the board
      board_entities = board.is_a?(Sketchup::Group) ? board.entities : board.definition.entities
      board_entities.add_instance(tenon_group.entities.parent, Geom::Transformation.new)
      
      # Clean up the temporary group
      tenon_group.erase!
      
      # Return the result
      { 
        success: true, 
        id: board.entityID
      }
    end
    
    def calculate_position_on_face(face_direction, bounds, width, height, depth, offset_x, offset_y, offset_z)
      # Calculate the position on the specified face with offsets
      case face_direction
      when :east
        # Position on the east face (max X)
        [
          bounds.max.x,
          bounds.center.y - width/2 + offset_y,
          bounds.center.z - height/2 + offset_z
        ]
      when :west
        # Position on the west face (min X)
        [
          bounds.min.x,
          bounds.center.y - width/2 + offset_y,
          bounds.center.z - height/2 + offset_z
        ]
      when :north
        # Position on the north face (max Y)
        [
          bounds.center.x - width/2 + offset_x,
          bounds.max.y,
          bounds.center.z - height/2 + offset_z
        ]
      when :south
        # Position on the south face (min Y)
        [
          bounds.center.x - width/2 + offset_x,
          bounds.min.y,
          bounds.center.z - height/2 + offset_z
        ]
      when :top
        # Position on the top face (max Z)
        [
          bounds.center.x - width/2 + offset_x,
          bounds.center.y - height/2 + offset_y,
          bounds.max.z
        ]
      when :bottom
        # Position on the bottom face (min Z)
        [
          bounds.center.x - width/2 + offset_x,
          bounds.center.y - height/2 + offset_y,
          bounds.min.z
        ]
      end
    end
    
    def create_dovetail(params)
      log "Creating dovetail joint with params: #{params.inspect}"
      model = Sketchup.active_model
      
      # Get the tail and pin board IDs
      tail_id = params["tail_id"].to_s.gsub('"', '')
      pin_id = params["pin_id"].to_s.gsub('"', '')
      
      log "Looking for tail board with ID: #{tail_id}"
      tail_board = model.find_entity_by_id(tail_id.to_i)
      
      log "Looking for pin board with ID: #{pin_id}"
      pin_board = model.find_entity_by_id(pin_id.to_i)
      
      unless tail_board && pin_board
        missing = []
        missing << "tail board" unless tail_board
        missing << "pin board" unless pin_board
        raise "Entity not found: #{missing.join(', ')}"
      end
      
      # Ensure both entities are groups or component instances
      unless (tail_board.is_a?(Sketchup::Group) || tail_board.is_a?(Sketchup::ComponentInstance)) &&
             (pin_board.is_a?(Sketchup::Group) || pin_board.is_a?(Sketchup::ComponentInstance))
        raise "Dovetail operation requires groups or component instances"
      end
      
      # Get joint parameters
      width = params["width"] || 1.0
      height = params["height"] || 2.0
      depth = params["depth"] || 1.0
      angle = params["angle"] || 15.0  # Dovetail angle in degrees
      num_tails = params["num_tails"] || 3
      offset_x = params["offset_x"] || 0.0
      offset_y = params["offset_y"] || 0.0
      offset_z = params["offset_z"] || 0.0
      
      # Create the tails on the tail board
      tail_result = create_tails(tail_board, width, height, depth, angle, num_tails, offset_x, offset_y, offset_z)
      
      # Create the pins on the pin board
      pin_result = create_pins(pin_board, width, height, depth, angle, num_tails, offset_x, offset_y, offset_z)
      
      # Return the result
      { 
        success: true, 
        tail_id: tail_result[:id],
        pin_id: pin_result[:id]
      }
    end
    
    def create_tails(board, width, height, depth, angle, num_tails, offset_x, offset_y, offset_z)
      model = Sketchup.active_model
      
      # Get the board's entities
      entities = board.is_a?(Sketchup::Group) ? board.entities : board.definition.entities
      
      # Get the board's bounds
      bounds = board.bounds
      
      # Calculate the position of the dovetail joint
      center_x = bounds.center.x + offset_x
      center_y = bounds.center.y + offset_y
      center_z = bounds.center.z + offset_z
      
      # Calculate the width of each tail and space
      total_width = width
      tail_width = total_width / (2 * num_tails - 1)
      
      # Create a group for the tails
      tails_group = entities.add_group
      
      # Create each tail
      num_tails.times do |i|
        # Calculate the position of this tail
        tail_center_x = center_x - width/2 + tail_width * (2 * i)
        
        # Calculate the dovetail shape
        angle_rad = angle * Math::PI / 180.0
        tail_top_width = tail_width
        tail_bottom_width = tail_width + 2 * depth * Math.tan(angle_rad)
        
        # Create the tail shape
        tail_points = [
          [tail_center_x - tail_top_width/2, center_y - height/2, center_z],
          [tail_center_x + tail_top_width/2, center_y - height/2, center_z],
          [tail_center_x + tail_bottom_width/2, center_y - height/2, center_z - depth],
          [tail_center_x - tail_bottom_width/2, center_y - height/2, center_z - depth]
        ]
        
        # Create the tail face
        tail_face = tails_group.entities.add_face(tail_points)
        
        # Extrude the tail
        tail_face.pushpull(height)
      end
      
      # Return the result
      { 
        success: true, 
        id: board.entityID
      }
    end
    
    def create_pins(board, width, height, depth, angle, num_tails, offset_x, offset_y, offset_z)
      model = Sketchup.active_model
      
      # Get the board's entities
      entities = board.is_a?(Sketchup::Group) ? board.entities : board.definition.entities
      
      # Get the board's bounds
      bounds = board.bounds
      
      # Calculate the position of the dovetail joint
      center_x = bounds.center.x + offset_x
      center_y = bounds.center.y + offset_y
      center_z = bounds.center.z + offset_z
      
      # Calculate the width of each tail and space
      total_width = width
      tail_width = total_width / (2 * num_tails - 1)
      
      # Create a group for the pins
      pins_group = entities.add_group
      
      # Create a box for the entire pin area
      pin_area_face = pins_group.entities.add_face(
        [center_x - width/2, center_y - height/2, center_z],
        [center_x + width/2, center_y - height/2, center_z],
        [center_x + width/2, center_y + height/2, center_z],
        [center_x - width/2, center_y + height/2, center_z]
      )
      
      # Extrude the pin area
      pin_area_face.pushpull(depth)
      
      # Create each tail cutout
      num_tails.times do |i|
        # Calculate the position of this tail
        tail_center_x = center_x - width/2 + tail_width * (2 * i)
        
        # Calculate the dovetail shape
        angle_rad = angle * Math::PI / 180.0
        tail_top_width = tail_width
        tail_bottom_width = tail_width + 2 * depth * Math.tan(angle_rad)
        
        # Create a group for the tail cutout
        tail_cutout_group = entities.add_group
        
        # Create the tail cutout shape
        tail_points = [
          [tail_center_x - tail_top_width/2, center_y - height/2, center_z],
          [tail_center_x + tail_top_width/2, center_y - height/2, center_z],
          [tail_center_x + tail_bottom_width/2, center_y - height/2, center_z - depth],
          [tail_center_x - tail_bottom_width/2, center_y - height/2, center_z - depth]
        ]
        
        # Create the tail cutout face
        tail_face = tail_cutout_group.entities.add_face(tail_points)
        
        # Extrude the tail cutout
        tail_face.pushpull(height)
        
        # Subtract the tail cutout from the pin area
        pins_group.entities.subtract(tail_cutout_group.entities)
        
        # Clean up the temporary group
        tail_cutout_group.erase!
      end
      
      # Return the result
      { 
        success: true, 
        id: board.entityID
      }
    end
    
    def create_finger_joint(params)
      log "Creating finger joint with params: #{params.inspect}"
      model = Sketchup.active_model
      
      # Get the two board IDs
      board1_id = params["board1_id"].to_s.gsub('"', '')
      board2_id = params["board2_id"].to_s.gsub('"', '')
      
      log "Looking for board 1 with ID: #{board1_id}"
      board1 = model.find_entity_by_id(board1_id.to_i)
      
      log "Looking for board 2 with ID: #{board2_id}"
      board2 = model.find_entity_by_id(board2_id.to_i)
      
      unless board1 && board2
        missing = []
        missing << "board 1" unless board1
        missing << "board 2" unless board2
        raise "Entity not found: #{missing.join(', ')}"
      end
      
      # Ensure both entities are groups or component instances
      unless (board1.is_a?(Sketchup::Group) || board1.is_a?(Sketchup::ComponentInstance)) &&
             (board2.is_a?(Sketchup::Group) || board2.is_a?(Sketchup::ComponentInstance))
        raise "Finger joint operation requires groups or component instances"
      end
      
      # Get joint parameters
      width = params["width"] || 1.0
      height = params["height"] || 2.0
      depth = params["depth"] || 1.0
      num_fingers = params["num_fingers"] || 5
      offset_x = params["offset_x"] || 0.0
      offset_y = params["offset_y"] || 0.0
      offset_z = params["offset_z"] || 0.0
      
      # Create the fingers on board 1
      board1_result = create_board1_fingers(board1, width, height, depth, num_fingers, offset_x, offset_y, offset_z)
      
      # Create the matching slots on board 2
      board2_result = create_board2_slots(board2, width, height, depth, num_fingers, offset_x, offset_y, offset_z)
      
      # Return the result
      { 
        success: true, 
        board1_id: board1_result[:id],
        board2_id: board2_result[:id]
      }
    end
    
    def create_board1_fingers(board, width, height, depth, num_fingers, offset_x, offset_y, offset_z)
      model = Sketchup.active_model
      
      # Get the board's entities
      entities = board.is_a?(Sketchup::Group) ? board.entities : board.definition.entities
      
      # Get the board's bounds
      bounds = board.bounds
      
      # Calculate the position of the joint
      center_x = bounds.center.x + offset_x
      center_y = bounds.center.y + offset_y
      center_z = bounds.center.z + offset_z
      
      # Calculate the width of each finger
      finger_width = width / num_fingers
      
      # Create a group for the fingers
      fingers_group = entities.add_group
      
      # Create a base rectangle for the joint area
      base_face = fingers_group.entities.add_face(
        [center_x - width/2, center_y - height/2, center_z],
        [center_x + width/2, center_y - height/2, center_z],
        [center_x + width/2, center_y + height/2, center_z],
        [center_x - width/2, center_y + height/2, center_z]
      )
      
      # Create cutouts for the spaces between fingers
      (num_fingers / 2).times do |i|
        # Calculate the position of this cutout
        cutout_center_x = center_x - width/2 + finger_width * (2 * i + 1)
        
        # Create a group for the cutout
        cutout_group = entities.add_group
        
        # Create the cutout shape
        cutout_face = cutout_group.entities.add_face(
          [cutout_center_x - finger_width/2, center_y - height/2, center_z],
          [cutout_center_x + finger_width/2, center_y - height/2, center_z],
          [cutout_center_x + finger_width/2, center_y + height/2, center_z],
          [cutout_center_x - finger_width/2, center_y + height/2, center_z]
        )
        
        # Extrude the cutout
        cutout_face.pushpull(depth)
        
        # Subtract the cutout from the fingers
        fingers_group.entities.subtract(cutout_group.entities)
        
        # Clean up the temporary group
        cutout_group.erase!
      end
      
      # Extrude the fingers
      base_face.pushpull(depth)
      
      # Return the result
      { 
        success: true, 
        id: board.entityID
      }
    end
    
    def create_board2_slots(board, width, height, depth, num_fingers, offset_x, offset_y, offset_z)
      model = Sketchup.active_model
      
      # Get the board's entities
      entities = board.is_a?(Sketchup::Group) ? board.entities : board.definition.entities
      
      # Get the board's bounds
      bounds = board.bounds
      
      # Calculate the position of the joint
      center_x = bounds.center.x + offset_x
      center_y = bounds.center.y + offset_y
      center_z = bounds.center.z + offset_z
      
      # Calculate the width of each finger
      finger_width = width / num_fingers
      
      # Create a group for the slots
      slots_group = entities.add_group
      
      # Create cutouts for the fingers from board 1
      (num_fingers / 2 + num_fingers % 2).times do |i|
        # Calculate the position of this cutout
        cutout_center_x = center_x - width/2 + finger_width * (2 * i)
        
        # Create a group for the cutout
        cutout_group = entities.add_group
        
        # Create the cutout shape
        cutout_face = cutout_group.entities.add_face(
          [cutout_center_x - finger_width/2, center_y - height/2, center_z],
          [cutout_center_x + finger_width/2, center_y - height/2, center_z],
          [cutout_center_x + finger_width/2, center_y + height/2, center_z],
          [cutout_center_x - finger_width/2, center_y + height/2, center_z]
        )
        
        # Extrude the cutout
        cutout_face.pushpull(depth)
        
        # Subtract the cutout from the board
        entities.subtract(cutout_group.entities)
        
        # Clean up the temporary group
        cutout_group.erase!
      end
      
      # Return the result
      { 
        success: true, 
        id: board.entityID
      }
    end
    
    def eval_ruby(params)
      code = params["code"]
      started_at = Time.now
      result = nil
      error = nil
      status = "success"
      ui_events = []
      log "Evaluating Ruby code with length: #{code.length}"

      begin
        # Create a safe binding for evaluation
        binding = TOPLEVEL_BINDING.dup

        # Evaluate the Ruby code
        log "Starting code evaluation..."
        if eval_ruby_ui_guard_enabled?(params)
          result = with_eval_ruby_ui_guard(ui_events) { eval(code, binding) }
        else
          result = eval(code, binding)
        end
        log "Code evaluation completed with result: #{result.inspect}"

        # 保留旧文本字段，同时向新客户端返回原生 JSON 值。
        response = {
          success: true,
          result: result.to_s,
          value: eval_ruby_json_value(result)
        }
        response[:ui_events] = ui_events unless ui_events.empty?
        response
      rescue StandardError, ScriptError => e
        error = e
        status = "error"
        log "Error in eval_ruby: #{e.message}"
        log e.backtrace.join("\n")
        # 语法错误也走工具错误通道，保留原始异常类型和调用栈。
        raise e
      ensure
        append_eval_ruby_log_entry(
          code: code,
          started_at: started_at,
          finished_at: Time.now,
          status: status,
          result: result,
          error: error,
          ui_events: ui_events
        )
      end
    end

    def eval_ruby_json_value(value)
      case value
      when Hash, Array, String, Numeric, TrueClass, FalseClass, NilClass
        JSON.parse(JSON.generate(value))
      else
        value.to_s
      end
    rescue JSON::JSONError, SystemStackError
      value.to_s
    end
  end

  def self.server
    @server ||= Server.new
  end

  def self.start_server(port = nil)
    @server = server
    @server.set_port(port) if port
    @server.start
  end

  unless file_loaded?(__FILE__)
    @server = server
    
    menu = UI.menu("Plugins").add_submenu("MCP Server")
    current_port_command = UI::Command.new(@server.port_menu_text) { @server.show_current_port }
    @server.attach_port_command(current_port_command)
    menu.add_item(current_port_command)
    menu.add_item("Set Port...") { @server.configure_port }
    menu.add_separator
    menu.add_item("Start Server") { @server.start }
    menu.add_item("Stop Server") { @server.stop }
    
    file_loaded(__FILE__)

    # 等待 SketchUp UI 循环就绪后自动启动，并保留成功绑定的 socket，避免端口探测竞争。
    UI.start_timer(0, false) do
      unless @server.start_on_available_port(Server::DEFAULT_PORT)
        @server.log "Automatic MCP server startup failed"
      end
    end
  end
end 
