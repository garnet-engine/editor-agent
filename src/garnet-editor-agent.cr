require "./garnet-editor-agent/sidebar"

@[Garnet::Editor::Plugin(id: "garnet.agent")]
class Garnet::Editor::Agent::Plugin < Garnet::Editor::WorkbenchPlugin
  def contribute(context : Garnet::Editor::Context) : Nil
    return if ENV["GARNET_EDITOR_AGENT"]? == "0" || !context.project_root
    workspace = context.workspace
    sidebar = Garnet::Editor::Agent::Sidebar.new(workspace, context)
    workspace.install_sidebar(sidebar.entity, poll: -> { sidebar.poll }, close: -> { sidebar.close })
    context.commands.register("workspace.agent", "Toggle Agent", category: "View", keys: ["mod+shift+a"]) do
      workspace.show_sidebar(!workspace.sidebar_open?)
    end
    context.commands.register("workspace.agent_selection", "Attach Code Selection", category: "Agent") { sidebar.attach_selection }
    context.commands.register("workspace.agent_file", "Attach Current File", category: "Agent") { sidebar.attach_file }
    context.commands.register("workspace.agent_diagnostics", "Attach Code Diagnostics", category: "Agent") { sidebar.attach_diagnostics }
    context.contributions.toolbar_item("workspace.agent", "Agent")
    context.contributions.menu_item(:workspace, "workspace.agent")
  end
end
