require "./garnet-editor-agent/sidebar"

@[Garnet::Editor::Plugin(id: "garnet.agent")]
class Garnet::Editor::Agent::Plugin < Garnet::Editor::WorkbenchPlugin
  # The dock button has a 14 × 14 drawing area. Reverse the inner contours
  # to cut out the face when closed and the eyes when open.
  private def self.toggle_icon(*, open : Bool) : Garnet::UI::Icon
    robot = Garnet::Vector::Path.build do |path|
      path.circle(7, 1.5, 1.5)
      path.rect(6, 2, 2, 3)
      path.round_rect(0, 4, 14, 10, 2.5)
      path.rect(2, 12, 10, -6) unless open
      {4, 8}.each do |x|
        open ? path.rect(x, 11, 2, -4) : path.rect(x, 8, 2, 2)
      end
    end
    Garnet::UI::Icon.new(robot, open ? :primary : :muted)
  end

  private TOGGLE_ICONS = {open: toggle_icon(open: true), closed: toggle_icon(open: false)}

  def contribute(context : Garnet::Editor::Context) : Nil
    return if ENV["GARNET_EDITOR_AGENT"]? == "0" || !context.project_root
    workspace = context.workspace
    sidebar = Garnet::Editor::Agent::Sidebar.new(workspace, context)
    workspace.install_sidebar(sidebar.entity, poll: -> { sidebar.poll }, close: -> { sidebar.close }, toggle_icons: TOGGLE_ICONS)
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
