require "garnet-text-harfbuzz"
require "harfbuzz/testing"
require "garnet-scene-data/editor/workspace"
require "uuid"

module WorkshopFixture
  private def self.project_session(root : String)
    Dir.mkdir_p(File.join(root, "assets"))
    File.write(File.join(root, "garnet.project.json"), {
      schema: 1, name: "Harbor", app_id: "org.example.harbor", entry: "pilot.cr",
      assets: {roots: ["assets"]}, scenes: {start: "main"}, targets: {desktop: {backend: "gl"}},
    }.to_json)
    screen = {schema: Garnet::UI::Declarative::SCHEMA, version: 1, root: {id: "screen", type: "column",
                                                                          children: [{id: "play", type: "button", text: "Play"}]}}
    sources = {
      "hud.ui.json"         => {"ui", "hud", screen.to_json},
      "water.matgraph.json" => {"material_graph", "water", Garnet::SceneData::MaterialGraphDocument.blank.tree.to_json},
      "foam.slang"          => {"shader", "foam", Garnet::SceneData::ShaderDocument.blank.source},
      "main.scene.json"     => {"scene", "main", %({"version":1,"root":{"id":"boat","name":"Boat"}})},
      "boat.anim.json"      => {"anim", "rock", Garnet::SceneData::AnimClipDocument.blank("rock").tree.to_json},
      "boat.animgraph.json" => {"animgraph", "controller", Garnet::SceneData::AnimGraphDocument.blank("rock").tree.to_json},
    }
    sources.each do |name, (kind, id, content)|
      path = File.join(root, "assets", name)
      File.write(path, content)
      File.write("#{path}.garnet.json", {guid: UUID.random.to_s, kind: kind, id: id, settings: {} of String => String}.to_json)
    end
    Garnet::Editor::ProjectSession.new(Garnet::Editor::Project.open(root),
      ->(_project : Garnet::Editor::Project) { Garnet::SceneData::Registry.new }, documents: Garnet::Editor::PluginSet.discover.document_registry)
  end

  def self.open(*, project = false, existing : String? = nil, &)
    path = existing || File.tempname("garnet-acp-workspace")
    Dir.mkdir_p(path)
    root = File.realpath(path)
    File.write(File.join(root, "pilot.cr"), "wave\n") unless existing
    face = Garnet::Text::HarfBuzzFont.new(Garnet::Content::FileSource.new(HarfBuzz::Testing::SANS))
    font = Garnet::Text::FontFamily.new([face.as(Garnet::Text::Font)])
    session = project_session(root) if project
    editor = Garnet::Editor::Workspace.new(%({"version":1,"root":{"id":"boat","name":"Boat"}}), font,
      session.try(&.active.path) || File.join(root, "scene.json"), workspace_root: root,
      project_session: session, watch_dynamic_components: false)
    yield editor, root
  ensure
    editor.try &.close
    FileUtils.rm_rf(path) if path && !existing
  end
end
