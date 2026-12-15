require "garnet-scene-data/editor/mode_attachment"

module Garnet::Editor::Agent
  # Older Workshop resources carry a snapshot and a label but no destination.
  # Recover the editor's stable identifiers, never search by entity title,
  # asset basename or span name alone.
  module LegacyAttachment
    def self.restore(ref : AttachmentLink, text : String) : AttachmentLink
      return ref if text.empty? || text.bytesize > 65_536
      if ref.name.starts_with?("Selection · ")
        file = ref.name.lchop("Selection · ")
        return ref if file == "Untitled" || text.blank?
        return ref.copy_with(target: ModeAttachment.link("code", file.split('/')), excerpt: text)
      end
      if text.starts_with?('{')
        if target = destination(JSON.parse(text).as_h)
          return ref.copy_with(target: target)
        end
      end
      return ref unless ref.name.ends_with?(".cr")
      ref.copy_with(target: ModeAttachment.link("code", ref.name.split('/')))
    rescue JSON::ParseException | TypeCastError | KeyError | IndexError
      ref
    end

    private def self.destination(data)
      if ids = data["selection"]?
        selection = ids.as_a.map(&.as_s)
        return if selection.empty?
        ModeAttachment.link("scenes", [data["scene"].as_s] + selection)
      elsif assets = data["assets"]?
        guids = assets.as_a.map(&.as_h.["guid"].as_s)
        ModeAttachment.link("assets", guids) unless guids.empty?
      elsif nodes = data["nodes"]?
        states = nodes.as_a.map do |node|
          item = node.as_h
          name = item["state"].as_h?.try(&.["name"].as_s)
          name ? name.sub(/^@/, "@@") : "@#{item["id"].as_s}"
        end
        return if states.empty?
        ModeAttachment.link("animation", [data["controller"].as_s, data["layer"].as_s] + states)
      elsif span = data["span"]?
        span_target(data, span.as_h)
      end
    end

    private def self.span_target(data, span)
      scope = if range = data["range"]?.try(&.as_a?)
                return unless range.size == 2
                range.join('-', &.as_i64.to_s)
              else
                data["frame"].as_i64.to_s
              end
      lane = span["lane_id"].as_s
      parts = [data["profile"].as_s, scope, lane, span["name"].as_s]
      if lane == "gpu"
        parts << span["pass_index"].as_i64.to_s
      else
        parts << span["start_ms"].as_f.to_s
        parts << (span["group"].as_bool ? "group" : "span")
      end
      ModeAttachment.link("profiler", parts)
    end
  end
end
