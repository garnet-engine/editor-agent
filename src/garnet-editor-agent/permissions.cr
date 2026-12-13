require "digest/sha256"
require "json"
require "./project_paths"

module Garnet::Editor::Agent
  enum Mode
    Plan
    Build
    Yolo

    def label : String
      yolo? ? "YOLO" : to_s
    end
  end

  enum Decision
    Once
    Session
    Always
    Deny
    Cancelled

    def allowed? : Bool
      once? || session? || always?
    end
  end

  # The scope is derived from validated inputs, never from a display title.
  # A nil scope permits a single decision only.
  record Action, name : String, detail : String, scope : String?,
    summary : String? = nil do
    def key : String?
      scope.try { |value| Digest::SHA256.hexdigest({name, value}.to_json) }
    end
  end

  # Owned by the editor thread. A new connection gets a fresh queue and
  # session grants. Each durable approval has its own empty marker so grants
  # from two editor windows cannot overwrite one another.
  class Permissions
    private record Request, id : UInt64, action : Action, reply : Proc(Decision, Nil)
    @requests = Deque(Request).new
    @serial = 0_u64
    @session = Set(String).new
    getter mode : Mode
    getter warning : String?

    def self.directory(root : String, adapter : String) : String?
      project = File.realpath(root)
      id = Digest::SHA256.hexdigest({project, adapter}.to_json)
      [ENV["XDG_CONFIG_HOME"]?, ENV["APPDATA"]?, File.join(Path.home.to_s, ".config")].compact.each do |base|
        next unless Path[base].absolute?
        path = File.expand_path(File.join(base, "garnet", "agent", "grants", id))
        # Validate the existing ancestor too, in case a config path is
        # linked into a project or the platform aliases the temp directory.
        parent = path
        until Dir.exists?(parent)
          break if File.dirname(parent) == parent
          parent = File.dirname(parent)
        end
        real = File.realpath(parent)
        next if ProjectPaths.relative?(Path[real], Path[project])
        return path
      rescue File::Error
        next
      end
      nil
    end

    def initialize(@mode : Mode, @directory : String?)
    end

    def pending : Action?
      @requests.first?.try(&.action)
    end

    def request_id : UInt64
      @requests.first?.try(&.id) || 0_u64
    end

    # Only mutations, commands and adapter permission requests reach this
    # gate. Plan's own read-only tools are served independently.
    def request(action : Action, &reply : Decision -> Nil) : Nil
      if @mode.plan?
        reply.call(Decision::Deny)
      elsif @mode.yolo?
        reply.call(Decision::Once)
      elsif choice = remembered(action)
        reply.call(choice)
      elsif @requests.size >= 16
        reply.call(Decision::Deny)
      else
        @serial += 1
        @requests << Request.new(@serial, action, reply)
      end
    end

    def resolve(choice : Decision, token : UInt64 = request_id) : Nil
      return unless token == request_id
      req = @requests.shift? || return
      if choice.session? || choice.always?
        if key = req.action.key
          remember(key, choice)
        else
          choice = Decision::Once
        end
      end
      req.reply.call(choice)
      # Approvals may cover other calls submitted while the card was open.
      while (queued = @requests.first?) && (answer = remembered(queued.action))
        @requests.shift.reply.call(answer)
      end
    end

    def cancel : Nil
      waiting, @requests = @requests, Deque(Request).new
      waiting.each(&.reply.call(Decision::Cancelled))
    end

    def forget : Nil
      @session.clear
      @warning = nil
      directory = @directory || return
      return unless Dir.exists?(directory)
      Dir.each_child(directory) do |file|
        File.delete?(File.join(directory, file)) if file.matches?(/\A[0-9a-f]{64}\z/)
      end
    rescue ex : File::Error
      @warning = "Could not revoke saved permissions. #{ex.message}"
    end

    private def remembered(action : Action) : Decision?
      key = action.key || return
      return Decision::Session if @session.includes?(key)
      directory = @directory || return
      marker = File.info?(File.join(directory, key), false)
      Decision::Always if marker && marker.file? && marker.size == 0
    end

    private def remember(key : String, choice : Decision) : Nil
      if choice.always?
        unless directory = @directory
          @warning = "Allowed once. No user configuration directory outside this project."
          return
        end
        Dir.mkdir_p(directory, 0o700)
        File.open(File.join(directory, key), "a", 0o600) { }
      else
        @session << key
      end
    rescue ex : File::Error
      @warning = "Allowed once. Failed to save permission. #{ex.message}"
    end
  end
end
