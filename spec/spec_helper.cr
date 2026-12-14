# Handle the subprocess role before spec parses its own CLI flags,
# irrespective of the order in which the spec files are loaded.
require "./fixtures/adapter"
require "../src/garnet-editor-agent/stdio"
require "spec"
require "file_utils"

module ChatIndexFixture
  # Read the literal directory. Windows separators and brackets in the
  # config path have special meanings in a glob pattern.
  def self.only_file(config : String) : String
    directory = File.join(config, "garnet", "agent", "conversations")
    names = Dir.children(directory)
    names.size.should eq(1)
    names.first.should end_with(".json")
    File.join(directory, names.first)
  end
end
