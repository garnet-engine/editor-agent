module Garnet::Editor::Agent::ProjectPaths
  # Compare whole components using the platform's drive and separator rules.
  # Callers supply expanded paths and check symlinks separately.
  def self.relative?(path : Path, root : Path) : Path?
    relative = path.relative_to?(root) || return
    relative unless relative.each_part.next == ".."
  end
end
