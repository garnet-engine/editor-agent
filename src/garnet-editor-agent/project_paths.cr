module Garnet::Editor::Agent::ProjectPaths
  # Compare whole components using the platform's drive and separator rules.
  # Callers supply expanded paths and check symlinks separately.
  def self.relative?(path : Path, root : Path) : Path?
    relative = path.relative_to?(root) || return
    relative unless relative.each_part.next == ".."
  end

  # Only user-owned configuration outside the project may identify saved
  # provider sessions or approvals. Resolve even the nearest existing parent.
  def self.config_directory(project : String, *parts : String) : String?
    [ENV["XDG_CONFIG_HOME"]?, ENV["APPDATA"]?, File.join(Path.home.to_s, ".config")].compact.each do |base|
      next unless Path[base].absolute?
      path = File.expand_path(File.join(base, "garnet", "agent", *parts))
      parent = path
      until Dir.exists?(parent)
        break if File.dirname(parent) == parent
        parent = File.dirname(parent)
      end
      next if relative?(Path[File.realpath(parent)], Path[project])
      return path
    rescue File::Error
      next
    end
    nil
  end
end
