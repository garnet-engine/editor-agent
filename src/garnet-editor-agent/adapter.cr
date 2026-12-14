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
        exe = paths.each.compact_map { |directory| installed(File.join(directory, name), project) }.first?
        exe ||= cached_adapter(name, project) unless name == "agy"
        next if !exe || adapters.any? { |a| a.command == exe }
        args = name == "agy" ? %w[acp --stdio --disable-telemetry --sandbox --include-default-customizations=false] : [] of String
        adapters << new(label, exe, args)
      end
      adapters
    end

    private def self.installed(path : String, project : String) : String?
      exe = Process.find_executable(path) || return
      exe unless ProjectPaths.relative?(Path[File.realpath(exe)], Path[project])
    rescue File::Error
      nil
    end

    # Reuse an existing single-package npx install without invoking npm or
    # searching the project. Ignore other packages that provide the same bin.
    private def self.cached_adapter(name : String, project : String) : String?
      cache = File.realpath(File.join(Path.home.to_s, ".npm", "_npx"))
      Dir.children(cache).sort.each do |key|
        next unless key.matches?(/\A[0-9a-f]{16}\z/)
        if exe = cached_binary(File.join(cache, key), name, project)
          return exe
        end
      end
      nil
    rescue File::Error
      nil
    end

    private def self.cached_binary(directory, name, project) : String?
      package = "@agentclientprotocol/#{name}"
      modules = File.join(directory, "node_modules")
      exe = installed(File.join(modules, ".bin", name), project) || return
      return unless File.realpath(exe) == File.join(modules, package, "dist", "index.js")
      manifest = File.join(directory, "package.json")
      return unless File.info?(manifest, false).try(&.file?) && File.size(manifest) <= 65536
      metadata = JSON.parse(File.read(manifest)).as_h?.try(&.["_npx"]?).try(&.as_h?)
      packages = metadata.try(&.["packages"]?).try(&.as_a?)
      exe if packages && packages.size == 1 && packages.first.as_s? == package
    rescue File::Error | JSON::ParseException
      nil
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

    # Only look up an already-discovered local adapter. Never load a command,
    # arguments or permission grants from a project preference.
    def key : String
      Digest::SHA256.hexdigest({command, args, auth}.to_json)
    end

    # Keep the provider in a mode that asks. YOLO automates the same local
    # checks, so a provider's persistent "always allow" is never selected.
    def configure(client : ACP::ClientSession, session : P::SessionNewResult, mode : Mode)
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
        return {nil, session} if ids.empty? && !option && !session.modes
        raise ArgumentError.new("#{label} does not offer a mode that asks for approval")
      end
      if config_only
        session = set_config(client, session, config_only, chosen)
      elsif session.modes.try(&.current_mode_id) != chosen
        client.set_mode(session.session_id, chosen)
      end
      {chosen, session}
    end

    private def set_config(client : ACP::ClientSession, session : P::SessionNewResult, option : P::SessionConfigOption, chosen : String)
      return session if option.current_value == chosen
      result = client.set_config_option(session.session_id, option.id, chosen)
      confirmed = self.class.mode_option(result.config_options).try(&.current_value)
      raise ArgumentError.new("#{label} did not confirm the requested mode") unless confirmed == chosen
      P::SessionNewResult.new(session.session_id, session.models, result.config_options, session.modes)
    end

    private def config_ids(option : P::SessionConfigOption) : Array(String)
      option.options.try(&.compact_map { |item| item["value"]?.try(&.as_s?) }) || [] of String
    end

    def self.mode_option(options : Array(P::SessionConfigOption)?) : P::SessionConfigOption?
      options.try &.find { |option| option.category == "mode" || option.id == "mode" }
    end
  end
end
