module Garnet::Editor::Agent
  class Sidebar
    # Keep decisions out of the scrolling content. Commands and diffs
    # remain inspectable in full even on a short display.
    private def render_review(session : Session, request : Action) : Nil
      token = session.permissions.request_id
      @entity << paragraph("Build · #{request.name}", :primary, size: 15_f32)
      view = stream
      detail = request.detail.gsub(/[\x00-\x09\x0b-\x1f\x7f\x{202a}-\x{202e}\x{2066}-\x{2069}]/) { |char| char.inspect[1...-1] }
      page_size = 2048
      pages = {1, (detail.size + page_size - 1) // page_size}.max
      @part = @part.clamp(0, pages - 1)
      card = section(card: true)
      card << paragraph(detail[@part * page_size, page_size], id: "detail")
      view << card
      @entity << view
      if pages > 1
        controls = row
        controls << button("previous", "Previous") { @part -= 1 }
        controls << label("#{@part + 1} / #{pages}", :muted, 12_f32, grow: true)
        controls << button("next", "Next") { @part += 1 }
        @entity << controls
      end
      if request.scope
        @entity << paragraph("Remember for · #{request.summary || request.name}", :muted, size: 12_f32)
        @entity << button("allow-session", "Allow this session") { session.permissions.resolve(:session, token) }
        @entity << button("allow-always", "Always allow") { session.permissions.resolve(:always, token) }
      else
        @entity << paragraph("The adapter provided too little information to remember this request.", :muted)
      end
      controls = row
      controls << button("deny", "Deny", variant: :danger, grow: true) { session.permissions.resolve(:deny, token) }
      controls << button("allow-once", "Allow once", variant: :primary, grow: true) { session.permissions.resolve(:once, token) }
      @entity << controls
    end
  end
end
