require "garnet-scene-data/editor/mode_attachment"

module Garnet::Editor::Agent
  # A terrain heightmap alone can exceed a whole prompt. Keep identifiers,
  # revision and smaller properties. Only operate on a private JSON copy.
  module SceneSummary
    private record Field, values : Hash(String, JSON::Any), key : String, note : String, savings : Int32

    def self.fit(snapshot : ModeAttachment, limit : Int32) : ModeAttachment
      return snapshot unless snapshot.text.bytesize > limit && snapshot.target.try(&.starts_with?("garnet://scenes/"))
      scene = JSON.parse(snapshot.text).as_h
      fields = candidates(scene["entities"].as_a)
      excess = snapshot.text.bytesize - limit + %("omitted_fields":[],).bytesize
      omitted = [] of JSON::Any
      fields.sort_by!(&.savings).reverse_each do |field|
        field.values.delete(field.key)
        omitted << JSON.parse(field.note)
        excess -= field.savings
        break if excess <= 0
      end
      return snapshot if omitted.empty?
      scene["omitted_fields"] = JSON::Any.new(omitted)
      snapshot.copy_with(name: "Summary · #{snapshot.name.lchop("Entity · ")}", text: scene.to_json)
    rescue JSON::ParseException | TypeCastError | KeyError
      snapshot
    end

    private def self.candidates(entities)
      fields = [] of Field
      entities.each do |entity|
        node = entity.as_h
        id = node["id"].as_s
        node["components"].as_h.each do |type, properties|
          values = properties.as_h? || next
          values.each do |key, value|
            bytes = value.to_json.bytesize
            next if bytes <= id.bytesize + type.bytesize + key.bytesize
            note = {entity: id, component: type, field: key, json_bytes: bytes}.to_json
            savings = bytes - note.bytesize
            fields << Field.new(values, key, note, savings) if savings > 0
          end
        end
      end
      fields
    end
  end
end
