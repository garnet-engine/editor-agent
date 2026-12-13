require "./adapter"
require "./tools"

module Garnet::Editor::Agent
  record Attachment, name : String, text : String

  # One conversation owns one process, permission set and MCP capability.
  # All Workshop state (including visible output) lives on the editor thread.
  class Session
    alias P = ACP::Protocol
    MAX_REPLY = 65536

    getter permissions : Permissions
    getter mode : Mode
    getter status = "Ready"
    getter error : String?
    getter reply = ""
    getter events = [] of String
    getter? busy = false
    getter? closed = false
    getter? workshop = false
    getter revision = 0_u64
    @mailbox = Mailbox.new
    @services : Services
    @tools : Tools
    @client : ACP::ClientSession?
    @process : Process?
    @session_id : String?
    @provider_mode : String?
    @embedded = false
    @truncated = false

    def initialize(workspace : Workspace, @adapter : Adapter, @mode : Mode, @timeout : Time::Span = 20.seconds)
      root = workspace.mode_context.project_root || raise ArgumentError.new("Open a project to start an agent")
      files = Files.new(root, workspace.code_pane)
      @permissions = @adapter.permissions(files.root, @mode)
      @services = Services.new(files, @permissions, @mailbox)
      @tools = Tools.new(@services, workspace)
    end

    def submit(prompt : String, attachment : Attachment? = nil) : Nil
      raise ArgumentError.new("Enter a message") if prompt.blank?
      raise ArgumentError.new("Message too long") if prompt.bytesize > 65536 || (attachment.try(&.text.bytesize) || 0) > 65536
      start(prompt, attachment)
    end

    # Connect without sending any prompt or project text.
    def connect : Nil
      start(nil, nil) unless @session_id
    end

    private def start(prompt : String?, attachment : Attachment?) : Nil
      raise ArgumentError.new("Start a new conversation") if @closed
      raise ArgumentError.new("Already running") if @busy
      @reply = ""
      @truncated = false
      @events.clear
      @busy = true
      @revision += 1
      @status = @session_id ? "Working…" : "Connecting…"
      begin
        client = @client ||= launch
        id = @session_id
        spawn run(client, id, prompt, attachment)
      rescue ex
        failed(ex)
      end
    end

    private def launch : ACP::ClientSession
      process = Process.new(@adapter.command, @adapter.args, chdir: @services.files.root, input: :pipe, output: :pipe, error: :close)
      @process = process
      transport = JSON::RPC::Transports::Line.new(process.output, process.input, close_io: true)
      client = ACP::ClientSession.new(transport, client_info: ACP::ClientInfo.new("Garnet Workshop", "0.1.0"),
        fs_handler: @services, terminal_manager: @mode.plan? ? nil : @services,
        permission_handler: ->(params : P::PermissionRequestParams) { @services.permission(params) })
      client.on_update do |params|
        @mailbox.post { update(params) }
      end
      client
    end

    private def initialize_session(client : ACP::ClientSession) : String
      client.connection.default_timeout = @timeout
      init = client.initialize_agent
      raise ArgumentError.new("This adapter does not support ACP v1") unless init.protocol_version == 1
      if auth = @adapter.auth
        client.authenticate(auth)
      end
      caps = init.agent_capabilities
      embedded = !!caps.try(&.prompt_capabilities).try(&.embedded_context?)
      http = !!caps.try(&.mcp_capabilities).try(&.http?)
      server = @mailbox.call { @tools.start(http: http) }
      session = client.new_session(cwd: @services.files.root, mcp_servers: [server])
      provider_mode = @adapter.configure(client, session, @mode)
      client.connection.default_timeout = nil
      @mailbox.call do
        @session_id = session.session_id
        @provider_mode = provider_mode
        @embedded = embedded
        @workshop = true
        session.session_id
      end
    end

    private def run(client : ACP::ClientSession, id : String?, prompt : String?, attachment : Attachment?) : Nil
      session_id = id || initialize_session(client)
      result = run_prompt(client, session_id, prompt, attachment) if prompt
      @mailbox.post { finish(result.try(&.stop_reason)) }
    rescue Channel::ClosedError
      # A close releases any workers waiting on the UI.
    rescue ex
      begin
        @mailbox.post { failed(ex) }
      rescue Channel::ClosedError
      end
    end

    private def run_prompt(client : ACP::ClientSession, session_id : String, prompt : String, attachment : Attachment?) : P::SessionPromptResult
      blocks = @mailbox.call do
        @services.begin_turn(session_id)
        @status = "Working…"
        @revision += 1
        content(prompt, attachment)
      end
      client.prompt(session_id, blocks)
    end

    private def content(prompt : String, attachment : Attachment?) : Array(P::PromptContent)
      policy = @mode.plan? ? "Plan is read-only. Inspect and propose changes only. Do not execute commands or make changes." : "Use the provided client tools for changes and commands. Read targets first. Never bypass client permissions."
      policy += " Prefer Garnet tools for live project files, scene and diagnostics. Open buffers are unsaved drafts. Bash sees saved files." if @workshop
      blocks = [P::PromptContent.text(policy)]
      if attachment
        if @embedded
          uri = "garnet://workshop/#{URI.encode_path_segment(attachment.name)}"
          blocks << P::PromptContent.resource(uri, attachment.text, "text/plain")
        else
          blocks << P::PromptContent.text("Attached #{attachment.name}\n#{attachment.text}")
        end
      end
      blocks << P::PromptContent.text(prompt)
    end

    private def update(params : P::SessionUpdateParams) : Nil
      return if @closed || !@session_id || params.session_id != @session_id
      data = params.update
      provider_mode = data.current_mode_id || Adapter.mode_option(data.config_options).try(&.current_value)
      if provider_mode && provider_mode != @provider_mode
        failed(ArgumentError.new("The adapter changed permission mode. Start a new conversation."))
        return
      end
      return unless @services.session_id
      @services.observe(params)
      display(data)
    end

    private def append(chunk : String) : Nil
      return if @truncated
      remaining = MAX_REPLY - @reply.bytesize
      if chunk.bytesize > remaining
        @reply += chunk.byte_slice(0, remaining).scrub("") + "\n[Response truncated]"
        @truncated = true
      else
        @reply += chunk
      end
    end

    private def display(data : P::SessionUpdateData) : Nil
      case data.session_update
      when "agent_message_chunk"
        data.content.try(&.text).try { |chunk| append(chunk) }
      when "tool_call", "tool_call_update"
        if name = data.title || data.name || data.kind
          @events.shift if @events.size >= 24
          @events << "#{name[0, 120]} · #{data.status || "running"}"
        end
      when "plan"
        data.entries.try &.each do |entry|
          @events.shift if @events.size >= 24
          @events << "#{entry.status} · #{entry.content[0, 240]}"
        end
      else
        return
      end
      @revision += 1
    end

    private def finish(reason : String?) : Nil
      @tools.stop_scans
      @services.finish_turn
      @busy = false
      @status = reason && reason != "end_turn" ? reason.gsub('_', ' ') : (@workshop ? "Ready" : "Ready · No Workshop tools")
      @revision += 1
    end

    private def failed(ex : Exception) : Nil
      @error = (ex.message || "Connection failed").gsub(/Bearer [^\s"]+/i, "Bearer [hidden]")[0, 600]
      @status = "Disconnected"
      close
    end

    def poll : Nil
      return if @closed
      @mailbox.poll
      @tools.poll
      if !@busy && !@closed && @client.try(&.connection.closed?)
        failed(ArgumentError.new("Adapter disconnected. Start a new conversation."))
      end
    end

    def cancel : Nil
      return unless @busy
      @status = "Stopped"
      close
    end

    # Stop accepting tools immediately. Allow the permission response and
    # session/cancel to flush before reaping even an unresponsive adapter.
    def close : Nil
      return if @closed
      @closed = true
      id = @session_id if @busy
      @busy = false
      @revision += 1
      @services.finish_turn
      @mailbox.close
      @tools.close
      if process = @process
        spawn teardown(process, @client, id)
      end
    end

    private def teardown(process : Process, client : ACP::ClientSession?, id : String?) : Nil
      if id && client
        spawn do
          client.cancel(id) rescue nil
        end
        sleep 300.milliseconds
      end
      client.try(&.close) rescue nil
      process.terminate rescue nil
      done = Channel(Nil).new
      spawn do
        process.wait rescue nil
        done.close
      end
      select
      when done.receive?
      when timeout(1.second)
        process.terminate(graceful: false) rescue nil
      end
    end
  end
end
