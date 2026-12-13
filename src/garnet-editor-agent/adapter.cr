require "acp"
require "./permissions"

module Garnet::Editor::Agent
  # Only launch explicitly configured or already installed adapters.
  # No project commands, package downloads or shell interpolation.
  record Adapter, label : String, command : String, args : Array(String), auth : String? = nil do
    alias P = ACP::Protocol

    def self.discover(root : String) : Array(self)
      adapters = [] of self
      configured.try { |adapter| adapters << adapter }
      project = File.realpath(root)
      paths = (ENV["PATH"]? || "").split(Process::PATH_DELIMITER).select { |path| Path[path].absolute? }
      {"agy" => "Antigravity", "codex-acp" => "Codex", "claude-agent-acp" => "Claude Code"}.each do |name, label|
        paths.each do |directory|
          exe = Process.find_executable(File.join(directory, name)) || next
          real = File.realpath(exe)
          next if ProjectPaths.relative?(Path[real], Path[project])
          args = name == "agy" ? %w[acp --stdio --disable-telemetry --sandbox --include-default-customizations=false] : [] of String
          adapters << new(label, exe, args) unless adapters.any? { |a| a.command == exe }
          break
        rescue File::Error
          next
        end
      end
      adapters
    end

    private def self.configured : self?
      if executable = ENV["GARNET_ACP_COMMAND"]?.presence
        raise ArgumentError.new("Set GARNET_ACP_COMMAND to an absolute executable path") unless Path[executable].absolute? && File.file?(executable)
        args = Array(String).from_json(ENV["GARNET_ACP_ARGS"]? || "[]")
        raise ArgumentError.new("Remove permission bypass options from GARNET_ACP_ARGS") if args.any? { |arg| arg.matches?(/skip-permissions|bypass-permissions|--yolo|--dangerously-|--full-auto/) }
        new(File.basename(executable), executable, args, ENV["GARNET_ACP_AUTH"]?.presence)
      end
    rescue JSON::ParseException | JSON::SerializableError
      raise ArgumentError.new("GARNET_ACP_ARGS must be a JSON array of strings")
    end

    def permissions(root : String, mode : Mode) : Permissions
      Permissions.new(mode, Permissions.directory(root, {command, args, auth}.to_json))
    end

    # Keep the provider in a mode that asks. YOLO automates the same local
    # checks, so a provider's persistent "always allow" is never selected.
    def configure(client : ACP::ClientSession, session : P::SessionNewResult, mode : Mode) : String?
      option = self.class.mode_option(session.config_options)
      ids = session.extract_modes.map(&.id)
      config_only = option if ids.empty?
      if config_only
        ids = config_ids(config_only)
      end
      allowed = mode.plan? ? %w[plan read-only readonly] : %w[default ask build agent on-request]
      chosen = allowed.find { |id| ids.includes?(id) }
      unless chosen
        raise ArgumentError.new("#{label} does not offer a read-only Plan mode") if mode.plan?
        return if ids.empty? && !option && !session.modes
        raise ArgumentError.new("#{label} does not offer a mode that asks for approval")
      end
      if config_only
        set_config(client, session.session_id, config_only, chosen)
      elsif session.modes.try(&.current_mode_id) != chosen
        client.set_mode(session.session_id, chosen)
      end
      chosen
    end

    private def set_config(client : ACP::ClientSession, id : String, option : P::SessionConfigOption, chosen : String) : Nil
      return if option.current_value == chosen
      result = client.set_config_option(id, option.id, chosen)
      confirmed = self.class.mode_option(result.config_options).try(&.current_value)
      raise ArgumentError.new("#{label} did not confirm the requested mode") unless confirmed == chosen
    end

    private def config_ids(option : P::SessionConfigOption) : Array(String)
      option.options.try(&.compact_map { |item| item["value"]?.try(&.as_s?) }) || [] of String
    end

    def self.mode_option(options : Array(P::SessionConfigOption)?) : P::SessionConfigOption?
      options.try &.find { |option| option.category == "mode" || option.id == "mode" }
    end
  end
end
