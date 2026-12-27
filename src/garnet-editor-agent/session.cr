require "./options"
require "./replay"
require "./scene_summary"
require "./tools"

module Garnet::Editor::Agent
  alias Attachment = Editor::ModeAttachment
  alias Attachments = Hash(Int32, Attachment)

  # One conversation owns one process, permission set and MCP capability.
  # All Workshop state (including visible output) lives on the editor thread.
  class Session
    alias P = ACP::Protocol
    MAX_REPLY      =  65536
    private SNAPSHOT_LIMIT = 65_536
    private TRUNCATED      = "\n[Response truncated]"

    # ACP v1's prompt call blocks until the turn ends. Observe the completed
    # write so an interrupt during startup can never overtake the prompt.
    private class PromptTransport < JSON::RPC::Transports::Line
      def initialize(input : IO, output : IO, &@written : -> Nil)
        super(input, output, close_io: true)
      end

      def write_message(payload : String) : Nil
        super
        @written.call if payload.includes?("session/prompt") && JSON.parse(payload)["method"]? == "session/prompt"
      end
    end

    getter permissions : Permissions
    getter mode : Mode
    getter status = "Ready"
    getter error : String?
    @text = IO::Memory.new
    @reply : String?
    @events = {} of String => Tuple(String, String)
    getter? busy = false
    getter? configuring = false
    getter options : Options?
    getter preferences : Preferences
    getter? can_continue = false
    getter? closed = false
    getter? workshop = false
    getter revision = 0_u64
    @mailbox = Mailbox.new
    @services : Services
    @tools : Tools
    @client : ACP::ClientSession?
    @process : Process?
    @session_id : String?
    @loadable = false
    @replay : Replay?
    @history : Deque(Message)?
    @provider_mode : String?
    @embedded = false
    @truncated = false
    @prompt_written = false
    @interrupt_at : Time::Instant?
    @sending_cancel = false
    @completion : String?

    def reply : String
      @reply ||= @text.to_s
    end

    def events : Array(String)
      @events.values.map { |name, status| "#{name} · #{status.gsub('_', ' ')}" }
    end

    def initialize(@workspace : Workspace, @adapter : Adapter, @mode : Mode, @timeout : Time::Span = 20.seconds,
                   *, @interrupt_timeout : Time::Span = 5.seconds, @preferences = Preferences.new, @restore_id : String? = nil)
      root = workspace.mode_context.project_root || raise ArgumentError.new("Open a project to start an agent")
      files = Files.new(root, workspace.code_pane)
      @permissions = @adapter.permissions(files.root, @mode)
      @services = Services.new(files, @permissions, @mailbox)
      @tools = Tools.new(@services, workspace)
      @replay = Replay.new if @restore_id
    end

    def saved_id : String?
      @session_id if @loadable && @prompt_written
    end

    def take_history : Deque(Message)?
      history, @history = @history, nil
      history
    end

    # Check at capture for immediate feedback and again at send in case a
    # link was replaced or its recording closed while composing the prompt.
    def self.checked_attachment(snapshot : Attachment, files : Files, profile : String?) : Attachment
      snapshot = SceneSummary.fit(snapshot, SNAPSHOT_LIMIT)
      raise ArgumentError.new("Select up to 64 KiB of text.") if snapshot.text.bytesize > SNAPSHOT_LIMIT
      snapshot.source_path.try { |path| files.path(path) }
      paths = snapshot.files.map { |path| files.attachment_path(path, profile) }
      snapshot.copy_with(files: paths)
    end

    def submit(prompt : String, attachment : Attachment? = nil) : Nil
      submit(prompt, attachment ? {1 => attachment} : Attachments.new)
    end

    def submit(prompt : String, attachments : Attachments) : Nil
      raise ArgumentError.new("Enter a message") if prompt.blank?
      raise ArgumentError.new("Message too long") if prompt.bytesize > 65536
      checked = attachments.transform_values { |item| Session.checked_attachment(item, @services.files, @workspace.profile_session_path) }
      Session.check_limit(checked)
      start(prompt, checked)
    end

    def self.check_limit(attachments : Attachments) : Nil
      raise ArgumentError.new("Up to #{AttachmentLink::LIMIT} attachments per message.") if attachments.size > AttachmentLink::LIMIT
      raise ArgumentError.new("Select up to 64 KiB of text in total.") if attachments.values.sum(&.text.bytesize) > SNAPSHOT_LIMIT
    end

    # Connect without sending any prompt or project text.
    def connect : Nil
      start(nil, Attachments.new) unless @session_id
    end

    # ACP configuration requests share the active conversation, never the
    # UI thread. Keep the last reply on screen until another prompt begins.
    def configure(requested : Preferences) : Nil
      raise ArgumentError.new("The agent is busy.") if @busy
      client, id, current = @client, @session_id, @options
      raise ArgumentError.new("Connect an agent first.") if @closed || !client || !id || !current
      return if requested == @preferences
      @busy = @configuring = true
      @can_continue = false
      @status = "Applying settings…"
      @revision += 1
      spawn change_options(client, id, current, requested)
    end

    private def change_options(client, id, current, requested) : Nil
      client.connection.default_timeout = @timeout
      options, preferences = current.apply(client, id, @provider_mode, requested, @preferences)
      client.connection.default_timeout = nil
      @mailbox.post do
        @options, @preferences = options, preferences
        finish("end_turn")
      end
    rescue Channel::ClosedError
    rescue ex
      @mailbox.post { failed(ex) } rescue nil
    end

    private def start(prompt : String?, attachments : Attachments) : Nil
      raise ArgumentError.new("Start a new conversation") if @closed
      raise ArgumentError.new("Already running") if @busy
      @text.clear
      @reply = nil
      @truncated = false
      @events.clear
      @prompt_written = false
      @can_continue = false
      @configuring = prompt.nil?
      @busy = true
      @revision += 1
      @status = @restore_id && !@session_id ? "Opening chat…" : (@configuring ? "Loading models…" : (@session_id ? "Working…" : "Connecting…"))
      begin
        client = @client ||= launch
        id = @session_id
        spawn run(client, id, prompt, attachments)
      rescue ex
        failed(ex)
      end
    end

    private def launch : ACP::ClientSession
      process = Process.new(@adapter.command, @adapter.args, chdir: @services.files.root, input: :pipe, output: :pipe, error: :close)
      @process = process
      transport = PromptTransport.new(process.output, process.input) do
        @mailbox.post do
          @prompt_written = true
          send_interrupt if interrupting?
        end
      end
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
      loadable = !!caps.try(&.load_session?)
      session = open_session(client, server, loadable)
      provider_mode, session = @adapter.configure(client, session, @mode)
      options = Options.new(session)
      # A legacy model override requires session/new. Never replace a
      # loaded conversation with a blank session behind its transcript.
      requested = @preferences
      if @restore_id && !options.model_key && options.model != requested.model
        requested = Preferences.new(nil, requested.reasoning)
      elsif (target = requested.model) && !options.model_key && options.model != target && options.models.any?(&.id.==(target))
        next_session = client.new_session(cwd: @services.files.root, mcp_servers: [server], model: target)
        provider_mode, session = @adapter.configure(client, next_session, @mode)
        options = Options.new(session)
        raise ArgumentError.new("The adapter did not confirm the selected model.") unless options.model == target
      end
      options, preferences = options.apply(client, session.session_id, provider_mode, requested)
      client.connection.default_timeout = nil
      @mailbox.call do
        @loadable = loadable
        @history = @replay.try(&.finish)
        @replay = nil
        @session_id = session.session_id
        @provider_mode = provider_mode
        @options, @preferences = options, preferences
        @embedded = embedded
        @workshop = true
        session.session_id
      end
    end

    private def open_session(client, server, loadable) : P::SessionNewResult
      if id = @restore_id
        raise ArgumentError.new("This adapter no longer supports reopening chats.") unless loadable
        saved = client.load_session(id, cwd: @services.files.root, mcp_servers: [server])
        P::SessionNewResult.new(id, saved.models, saved.config_options, saved.modes)
      else
        client.new_session(cwd: @services.files.root, mcp_servers: [server])
      end
    end

    private def run(client : ACP::ClientSession, id : String?, prompt : String?, attachments : Attachments) : Nil
      session_id = id || initialize_session(client)
      reason = prompt ? run_prompt(client, session_id, prompt, attachments) : "end_turn"
      @mailbox.post { finish(reason) }
    rescue Channel::ClosedError
      # A close releases any workers waiting on the UI.
    rescue ex
      begin
        @mailbox.post { failed(ex) }
      rescue Channel::ClosedError
      end
    end

    private def run_prompt(client : ACP::ClientSession, session_id : String, prompt : String, attachments : Attachments) : String?
      blocks = @mailbox.call do
        next if interrupting?
        @services.begin_turn(session_id)
        @status = "Working…"
        @revision += 1
        content(prompt, attachments)
      end
      return "cancelled" unless blocks
      client.prompt(session_id, blocks).stop_reason
    end

    private def content(prompt : String, attachments : Attachments) : Array(P::PromptContent)
      policy = Message.policy(@mode.plan?, @workshop, @workspace.mode)
      policy += Message::PROFILER if @workshop && @workspace.mode == "profiler"
      blocks = [P::PromptContent.text(policy)]
      attachments.each do |number, attachment|
        attachment.files.each do |path|
          uri = Garnet::CodeEditor::LSP.uri_for(path)
          blocks << P::PromptContent.resource_link(uri, File.basename(path))
        end
        ref = AttachmentLink.new(number, attachment.name, attachment.target)
        uri = ref.uri(attachment.text.bytesize)
        if @embedded
          blocks << P::PromptContent.resource(uri, attachment.text, "text/plain")
        else
          # Even a single unlinked snapshot needs an unambiguous boundary
          # when the adapter flattens text blocks for session/load.
          blocks << P::PromptContent.text("#{uri}\n<context ref=\"#{uri}\">\n#{attachment.text}\n</context>")
        end
      end
      blocks << P::PromptContent.text(prompt)
    end

    private def update(params : P::SessionUpdateParams) : Nil
      return if @closed
      if (replay = @replay) && params.session_id == @restore_id
        replay.receive(params.update)
        return
      end
      return if !@session_id || params.session_id != @session_id
      data = params.update
      provider_mode = data.current_mode_id || Adapter.mode_option(data.config_options).try(&.current_value)
      if provider_mode && provider_mode != @provider_mode
        failed(ArgumentError.new("The adapter changed permission mode. Start a new conversation."))
        return
      end
      data.config_options.try { |config| refresh_options(config) }
      return unless @services.session_id
      @services.observe(params)
      display(data)
    rescue ex : ArgumentError
      failed(ex)
    end

    private def refresh_options(config) : Nil
      options = @options || return
      @options = active = options.updated(config, @provider_mode)
      unless @configuring
        @preferences = Preferences.new(@preferences.model == active.model ? active.model : nil,
          @preferences.reasoning == active.reasoning ? active.reasoning : nil)
      end
      @revision += 1
    end

    private def append(chunk : String) : Nil
      return if @truncated
      @reply = nil
      remaining = MAX_REPLY - TRUNCATED.bytesize - @text.size
      if chunk.bytesize > remaining
        @text << chunk.byte_slice(0, remaining).scrub("") << TRUNCATED
        @truncated = true
      else
        @text << chunk
      end
    end

    private def event(key : String, title : String?, status : String?) : Nil
      previous = @events[key]?
      name = title || previous.try(&.first) || return
      @events.shift if @events.size >= 24 && !previous
      @events[key] = {name[0, 240], status || previous.try(&.last) || "running"}
    end

    private def display(data : P::SessionUpdateData) : Nil
      case data.session_update
      when "agent_message_chunk"
        data.content.try(&.text).try { |chunk| append(chunk) }
      when "tool_call", "tool_call_update"
        id = data.tool_call_id || return
        event("tool/#{id}", data.title || data.name || data.kind, data.status)
      when "plan"
        @events.reject! { |key, _| key.starts_with?("plan/") }
        data.entries.try &.each_with_index do |entry, index|
          event("plan/#{index}", entry.content, entry.status)
        end
      else
        return
      end
      @revision += 1
    end

    private def finish(reason : String?) : Nil
      # The old prompt can complete at the same moment as Send now. Wait
      # for both operations before allowing a new turn on this session.
      if @sending_cancel
        @completion = reason || "end_turn"
        return
      end
      @can_continue = reason == "end_turn" || (interrupting? && reason == "cancelled")
      @interrupt_at = nil
      @tools.stop_scans
      @services.finish_turn
      @busy = false
      @configuring = false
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
      if (started = @interrupt_at) && Time.instant - started >= @interrupt_timeout
        failed(ArgumentError.new("The adapter did not stop in time. Your messages are still queued."))
      end
      if !@busy && !@closed && @client.try(&.connection.closed?)
        failed(ArgumentError.new("Adapter disconnected. Start a new conversation."))
      end
    end

    def interrupting? : Bool
      !@interrupt_at.nil?
    end

    # Stop only the current turn. The adapter, conversation and session
    # permissions survive so the next prompt can redirect the same agent.
    def interrupt : Nil
      return if !@busy || interrupting? || configuring?
      @interrupt_at = Time.instant
      @status = "Steering…"
      @revision += 1
      @tools.stop_scans
      @services.finish_turn
      send_interrupt if @prompt_written
    end

    private def send_interrupt : Nil
      client = @client || return
      id = @session_id || return
      @sending_cancel = true
      spawn notify_interrupt(client, id)
    end

    private def notify_interrupt(client : ACP::ClientSession, id : String) : Nil
      client.cancel(id)
      @mailbox.post do
        @sending_cancel = false
        if reason = @completion
          @completion = nil
          finish(reason)
        end
      end
    rescue Channel::ClosedError
    rescue ex
      @mailbox.post { failed(ex) } rescue nil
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
      id = @session_id if @busy && !interrupting? && !configuring?
      @interrupt_at = nil
      @can_continue = false
      @busy = false
      @configuring = false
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
