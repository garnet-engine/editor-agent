require "./spec_helper"
require "../src/garnet-editor-agent/adapter"

{% unless flag?(:win32) %}
  describe Garnet::Editor::Agent::Adapter do
    it "ignores an unrelated npm executable, a redirected bin and a package inside the project" do
      saved = %w[HOME PATH GARNET_ACP_COMMAND].to_h { |key| {key, ENV[key]?} }
      home = File.tempname("workshop-adapters")
      ENV["HOME"] = home
      ENV["PATH"] = "/usr/bin:/bin"
      ENV.delete("GARNET_ACP_COMMAND")
      root = File.join(home, "game")
      install = File.join(home, ".npm", "_npx", "1234567890abcdef")
      bin = File.join(install, "node_modules", ".bin")
      package = "@agentclientprotocol/codex-acp"
      source = File.join(install, "node_modules", package, "dist", "index.js")
      Dir.mkdir_p(root)
      Dir.mkdir_p(bin)
      Dir.mkdir_p(File.dirname(source))
      File.write(source, "#!/bin/sh\nexit 1\n")
      File.chmod(source, 0o755)
      entry = File.join(bin, "codex-acp")
      File.symlink(source, entry)
      manifest = File.join(install, "package.json")
      File.write(manifest, {_npx: {packages: ["other-package"]}}.to_json)
      Garnet::Editor::Agent::Adapter.discover(root).map(&.label).should_not contain("Codex")
      File.write(manifest, {_npx: {packages: [package]}}.to_json)
      Garnet::Editor::Agent::Adapter.discover(root).map(&.label).should contain("Codex")
      Garnet::Editor::Agent::Adapter.discover(home).map(&.label).should_not contain("Codex")
      File.delete(entry)
      File.symlink("/bin/sh", entry)
      Garnet::Editor::Agent::Adapter.discover(root).map(&.label).should_not contain("Codex")
    ensure
      saved.try &.each { |key, value| ENV[key] = value }
      FileUtils.rm_rf(home) if home
    end
  end
{% end %}
