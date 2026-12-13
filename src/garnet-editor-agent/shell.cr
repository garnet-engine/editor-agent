require "acp"
require "random/secure"
require "./permissions"

module Garnet::Editor::Agent
  # Immutable execution request. Include argv, cwd and supplied environment
  # in both the review and grant key. No shell parsing for ACP argv requests.
  record Command, cwd : String, executable : String, args : Array(String),
    env = {} of String => String, limit : Int32 = 65536 do
    def self.bash(cwd : String, script : String, limit : Int32 = 65536) : self
      raise ArgumentError.new("Provide a Bash command") if script.blank?
      new(cwd, bash_path, ["--noprofile", "--norc", "-c", script], limit: limit)
    end

    def self.bash_path : String
      {% if flag?(:win32) %}
        git_bash = File.join(ENV["ProgramFiles"]? || "C:\\Program Files", "Git", "bin", "bash.exe")
        return git_bash if File.file?(git_bash)
      {% else %}
        return "/bin/bash" if File.file?("/bin/bash")
      {% end %}
      Process.find_executable("bash") || raise ArgumentError.new("Bash is not installed")
    end

    def action : Action
      detail = "Directory  #{cwd}\nRun  #{([executable] + args).to_json}"
      detail += "\nEnvironment  #{env.to_json}" unless env.empty?
      Action.new("Run on this computer", detail, {cwd, executable, args, env}.to_json, "Exact command, directory and environment")
    end

    def environment : Hash(String, String)
      allowed = %w[PATH HOME LANG LC_ALL USER LOGNAME TMPDIR TEMP TMP SystemRoot PROGRAMFILES USERPROFILE APPDATA LOCALAPPDATA ComSpec PATHEXT]
      clean = {} of String => String
      allowed.each { |key| ENV[key]?.try { |value| clean[key] = value } }
      clean.merge(env)
    end
  end

  # Replaceable host execution boundary for both the Bash tool and
  # terminal/create. A working directory is not an OS sandbox.
  class Shell
    @running = {} of String => Terminal
    @closed = false

    def initialize(@timeout : Time::Span = 2.minutes)
    end

    def start(command : Command) : Terminal
      raise ArgumentError.new("Shell closed") if @closed
      raise ArgumentError.new("Too many active terminals") if @running.size >= 8
      terminal = Terminal.new(command, @timeout)
      @running[terminal.id] = terminal
      terminal
    end

    def [](id : String) : Terminal
      @running[id]? || raise ArgumentError.new("Unknown terminal")
    end

    def release(id : String) : Nil
      @running.delete(id).try &.kill
    end

    def close : Nil
      @closed = true
      @running.each_value(&.kill)
      @running.clear
    end
  end

  class Terminal
    alias P = ACP::Protocol
    getter id = Random::Secure.hex(12)
    @process : Process
    @reader : IO
    @limit : Int32
    @bytes = Bytes.empty
    @truncated = false
    @timed_out = Atomic(Bool).new(false)
    @mutex = Mutex.new
    @exit : P::TerminalExitStatus?
    @done = Channel(Nil).new

    # Bash monitor mode starts the child in its own process group. Keep
    # the supervisor alive to reap it and stop its pipeline on cancellation.
    private SUPERVISOR = <<-SH
      set -m
      child=
      stop() {
        if [ -n "$child" ]; then
          kill -KILL -- "-$child" 2>/dev/null || :
          wait "$child" 2>/dev/null || :
        fi
        exit 130
      }
      trap stop TERM INT HUP
      "$@" &
      child=$!
      set +m
      wait "$child"
      status=$?
      kill -KILL -- "-$child" 2>/dev/null || :
      exit "$status"
      SH

    def initialize(cmd : Command, timeout : Time::Span)
      @limit = cmd.limit.clamp(0, 256 * 1024)
      reader, writer = IO.pipe
      @reader = reader
      @process = begin
        program, args = {% if flag?(:unix) %}
                          {Command.bash_path, ["--noprofile", "--norc", "-c", SUPERVISOR, "garnet", cmd.executable] + cmd.args}
                        {% else %}
                          {cmd.executable, cmd.args}
                        {% end %}
        Process.new(program, args, chdir: cmd.cwd, env: cmd.environment, clear_env: true, output: writer, error: writer)
      rescue ex
        reader.close
        raise ex
      ensure
        writer.close
      end
      spawn { run }
      spawn { enforce_deadline(timeout) }
    end

    def output : P::TerminalOutputResult
      @mutex.synchronize do
        P::TerminalOutputResult.new(String.new(@bytes).scrub(""), @truncated, @exit)
      end
    end

    def wait : P::TerminalExitStatus
      @done.receive?
      @mutex.synchronize { @exit || raise IO::Error.new("Terminal stopped unexpectedly") }
    end

    def timed_out? : Bool
      @timed_out.get
    end

    def kill : Nil
      return if @done.closed?
      {% if flag?(:win32) %}
        if system = ENV["SystemRoot"]?
          taskkill = File.join(system, "System32", "taskkill.exe")
          Process.run(taskkill, ["/pid", @process.pid.to_s, "/t", "/f"]) if File.file?(taskkill)
        end
      {% end %}
      @process.terminate rescue nil
    end

    private def enforce_deadline(duration : Time::Span) : Nil
      select
      when @done.receive?
      when timeout(duration)
        @timed_out.set(true)
        kill
      end
    end

    private def run : Nil
      drained = Channel(Nil).new
      spawn do
        capture
      ensure
        drained.close
      end
      begin
        status = @process.wait
        select
        when drained.receive?
        when timeout(250.milliseconds)
          @reader.close
        end
        result = status.normal_exit? ? P::TerminalExitStatus.new(exit_code: status.exit_code) : P::TerminalExitStatus.new(signal: status.exit_signal?.try(&.to_s))
        @mutex.synchronize { @exit = result }
      ensure
        @reader.close rescue nil
        @done.close
      end
    end

    private def capture : Nil
      chunk = Bytes.new(16_384)
      while (size = @reader.read(chunk)) > 0
        @mutex.synchronize do
          @truncated = true if @bytes.size + size > @limit
          take = {size, @limit}.min
          keep = {@bytes.size, @limit - take}.min
          tail = Bytes.new(keep + take)
          tail[0, keep].copy_from(@bytes[@bytes.size - keep, keep])
          tail[keep, take].copy_from(chunk[size - take, take])
          @bytes = tail
        end
      end
    rescue IO::Error
      # The terminal was released or a background process kept the pipe open.
    end
  end
end
