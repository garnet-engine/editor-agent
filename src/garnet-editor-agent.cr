require "./garnet-editor-agent/sidebar"

@[Garnet::Editor::Plugin(id: "garnet.agent")]
class Garnet::Editor::Agent::Plugin < Garnet::Editor::WorkbenchPlugin
  def contribute(context : Garnet::Editor::Context) : Nil
    return if ENV["GARNET_EDITOR_AGENT"]? == "0" || !context.project_root
    workspace = context.workspace
    sidebar = Garnet::Editor::Agent::Sidebar.new(workspace, context)
    workspace.install_sidebar(sidebar.entity, poll: -> { sidebar.poll }, close: -> { sidebar.close })
    context.commands.register("workspace.agent", "Toggle Agent", category: "View", keys: ["mod+shift+a"]) do
      sidebar.toggle
    end
    Garnet::Editor::AttachmentKind.each do |kind|
      title = case kind
              in .file?        then "Attach Current File"
              in .selection?   then "Attach Selection"
              in .diagnostics? then "Attach Code Diagnostics"
              end
      context.commands.register("workspace.agent_#{kind.to_s.downcase}", title, category: "Agent",
        enabled: -> { sidebar.can_attach?(kind) }) { sidebar.attach(kind) }
    end
    context.contributions.toolbar_item("workspace.agent", "Agent", sidebar: true)
    context.contributions.menu_item(:workspace, "workspace.agent")
  end
end
