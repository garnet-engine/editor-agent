require "./mailbox"
require "./files"
require "./shell"

module Garnet::Editor::Agent
  # ACP reverse requests are not guaranteed to have a corresponding
  # session/request_permission. Validate at the point of execution too.
  class Services
    include ACP::FSHandler
    include ACP::TerminalManager
    alias P = ACP::Protocol

    getter files : Files
    getter permissions : Permissions
    getter mailbox : Mailbox
    getter session_id : String?
    @shell = Shell.new
    @turn = Atomic(Int64).new(0_i64)
    @calls = {} of String => P::ToolCallUpdate

    def initialize(@files : Files, @permissions : Permissions, @mailbox : Mailbox)
    end

    def turn : Int64
      @turn.get
    end

    def begin_turn(id : String) : Nil
      raise ArgumentError.new("Already running") if @session_id
      @session_id = id
      @shell = Shell.new
      @turn.add(1_i64)
    end

    def finish_turn : Nil
      return unless @session_id
      @session_id = nil
      @turn.add(1_i64)
      @calls.clear
      @permissions.cancel
      @shell.close
    end

    def fs_capabilities : P::FSCapabilities
      P::FSCapabilities.new(read_text_file: true, write_text_file: !@permissions.mode.plan?)
    end

    # The consumer and this cache run in wire order on the editor thread.
    def observe(params : P::SessionUpdateParams) : Nil
      return unless @session_id && params.session_id == @session_id
      update = params.update
      return unless update.session_update.in?("tool_call", "tool_call_update")
      id = update.tool_call_id || return
      if update.status.in?("completed", "failed")
        @calls.delete(id)
        return
      end
      previous = @calls[id]? if update.session_update == "tool_call_update"
      @calls.shift if @calls.size >= 64 && !previous
      @calls[id] = merge(id, update, previous)
    end

    private def merge(id, update, previous)
      P::ToolCallUpdate.new(id, update.title || previous.try(&.title),
        update.name || previous.try(&.name), update.kind || previous.try(&.kind),
        update.status, update.tool_content || previous.try(&.content),
        update.locations || previous.try(&.locations), update.raw_input || previous.try(&.raw_input))
    end

    def permission(params : P::PermissionRequestParams) : P::PermissionResponseResult
      token = @turn.get
      session = params.session_id || return cancelled
      tool = params.tool_call || return params.reject
      option = params.options.find { |opt| opt.kind == "allow_once" }
      # Never give an adapter a persistent grant for an editor-local choice.
      return params.reject unless option && params.options.count { |opt| opt.option_id == option.option_id } == 1
      action = inside(session, token) { native_action(tool) }
      decision = approve(session, token, action)
      return cancelled if decision.cancelled?
      return params.reject unless decision.allowed?
      inside(session, token) do
        P::PermissionResponseResult.new(P::PermissionOutcome.selected(option.option_id))
      end
    rescue ArgumentError | Channel::ClosedError
      cancelled
    end

    private def cancelled : P::PermissionResponseResult
      P::PermissionResponseResult.new(P::PermissionOutcome.cancelled)
    end

    private def native_action(tool : P::ToolCallUpdate) : Action
      previous = @calls[tool.tool_call_id]?
      kind = tool.kind || previous.try(&.kind) || "other"
      title = tool.title || previous.try(&.title) || tool.tool_call_id
      name = tool.name || previous.try(&.name)
      input = tool.raw_input || previous.try(&.raw_input)
      locations = tool.locations || previous.try(&.locations)
      content = tool.content || previous.try(&.content)
      operation = {name: name, kind: kind, input: input, locations: locations, content: content}
      # Only an explicit input can distinguish differently targeted calls.
      reusable = input && !input.to_json.in?("null", "{}", "[]", "\"\"")
      key = {title, operation}.to_json if reusable
      Action.new("Adapter · #{kind}", "#{title}\n#{operation.to_pretty_json}", key, "Exact adapter request")
    end

    def read_text_file(params : P::FSReadTextFileParams) : P::FSReadTextFileResult
      text = inside(params.session_id, @turn.get) { @files.read(params.path, params.line, params.limit) }
      P::FSReadTextFileResult.new(text)
    end

    def write_text_file(params : P::FSWriteTextFileParams) : P::FSWriteTextFileResult
      write(params.session_id, params.path, params.content)
      P::FSWriteTextFileResult.new
    end

    def write(session : String, path : String, text : String, old : String? = nil, *, token = turn) : String
      change = inside(session, token) do
        old ? @files.edit(path, old, text) : @files.write(path, text)
      end
      raise ArgumentError.new("Write declined") unless approve(session, token, change.action).allowed?
      inside(session, token) { @files.apply(change) }
    end

    def bash(session : String, script : String, cwd = ".", *, token = turn) : String
      command = inside(session, token) { Command.bash(@files.directory(cwd), script) }
      terminal = start_terminal(session, token, command)
      begin
        status = terminal.wait
        out = terminal.output
        result = "Exit #{status.exit_code || status.signal}"
        result += " (timed out)" if terminal.timed_out?
        result += " (output truncated)" if out.truncated?
        "#{result}\n#{out.output}"
      ensure
        inside(session, token) { @shell.release(terminal.id) }
      end
    end

    def create(params : P::TerminalCreateParams) : P::TerminalCreateResult
      token = @turn.get
      session = params.session_id
      command = inside(session, token) do
        dir = @files.directory(params.cwd || ".")
        env = {} of String => String
        params.env.try &.each { |item| env[item.name] = item.value }
        limit = (params.output_byte_limit || 65536).clamp(0, 262144).to_i
        Command.new(dir, params.command, params.args || [] of String, env, limit)
      end
      P::TerminalCreateResult.new(start_terminal(session, token, command).id)
    end

    def output(params : P::TerminalOutputParams) : P::TerminalOutputResult
      inside(params.session_id, @turn.get) { @shell[params.terminal_id].output }
    end

    def wait_for_exit(params : P::TerminalWaitForExitParams) : P::TerminalWaitForExitResult
      terminal = inside(params.session_id, @turn.get) { @shell[params.terminal_id] }
      status = terminal.wait
      P::TerminalWaitForExitResult.new(status.exit_code, status.signal)
    end

    def kill(params : P::TerminalKillParams) : P::TerminalKillResult
      inside(params.session_id, @turn.get) { @shell[params.terminal_id].kill }
      P::TerminalKillResult.new
    end

    def release(params : P::TerminalReleaseParams) : P::TerminalReleaseResult
      inside(params.session_id, @turn.get) { @shell.release(params.terminal_id) }
      P::TerminalReleaseResult.new
    end

    def close_all : Nil
      @shell.close
    end

    private def start_terminal(session : String, token : Int64, command : Command) : Terminal
      raise ArgumentError.new("Command declined") unless approve(session, token, command.action).allowed?
      inside(session, token) do
        @files.directory(command.cwd)
        @shell.start(command)
      end
    end

    private def approve(id : String, token : Int64, action : Action) : Decision
      response = Channel(Decision).new(1)
      inside(id, token) do
        @permissions.request(action) { |answer| response.send(answer) }
      end
      @mailbox.wait(response)
    end

    # A queued call must still belong to the same active prompt after the
    # user responds, even if a later prompt reuses the agent's session ID.
    private def inside(id : String, token : Int64, &run : -> T) : T forall T
      @mailbox.call do
        raise ArgumentError.new("Inactive agent turn") unless @session_id == id && @turn.get == token
        run.call
      end
    end
  end
end
