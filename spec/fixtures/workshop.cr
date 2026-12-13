require "garnet-text-harfbuzz"
require "harfbuzz/testing"
require "garnet-scene-data/editor/workspace"

module WorkshopFixture
  def self.open(&)
    path = File.tempname("garnet-acp-workspace")
    Dir.mkdir_p(path)
    root = File.realpath(path)
    File.write(File.join(root, "pilot.cr"), "wave\n")
    face = Garnet::Text::HarfBuzzFont.new(Garnet::Content::FileSource.new(HarfBuzz::Testing::SANS))
    font = Garnet::Text::FontFamily.new([face.as(Garnet::Text::Font)])
    editor = Garnet::Editor::Workspace.new(%({"version":1,"root":{"id":"boat","name":"Boat"}}), font,
      File.join(root, "scene.json"), workspace_root: root, watch_dynamic_components: false)
    yield editor, root
  ensure
    editor.try &.close
    FileUtils.rm_rf(path) if path
  end
end
