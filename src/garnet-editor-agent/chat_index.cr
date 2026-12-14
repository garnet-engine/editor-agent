require "digest/sha256"
require "json"
require "garnet-scene-data/editor/project"
require "./project_paths"

module Garnet::Editor::Agent
  record SavedChat, adapter : String, session : String, title : String do
    include JSON::Serializable

    def same_session?(other : SavedChat) : Bool
      adapter == other.adapter && session == other.session
    end
  end

  # The adapter owns transcripts. Remember only enough to find a recently
  # used Workshop conversation without launching a provider at startup.
  class ChatIndex
    private LIMIT = 50
    @path : String?

    def initialize(root : String?)
      return unless root
      project = File.realpath(root)
      if directory = ProjectPaths.config_directory(project, "conversations")
        @path = File.join(directory, "#{Digest::SHA256.hexdigest(project)}.json")
      end
    end

    def entries : Array(SavedChat)
      empty = [] of SavedChat
      path = @path || return empty
      info = File.info?(path, false)
      return empty unless info && info.file? && info.size <= 1_048_576
      Array(SavedChat).from_json(File.read(path)).first(LIMIT).select do |chat|
        chat.title.bytesize <= 1024 && chat.session.bytesize.in?(1..4096)
      end.uniq! { |chat| {chat.adapter, chat.session} }
    rescue IO::Error | JSON::ParseException | JSON::SerializableError
      [] of SavedChat
    end

    def remember(chat : SavedChat) : Nil
      path = @path || return
      return if chat.session.bytesize > 4096 || chat.title.bytesize > 1024
      saved = entries
      saved.reject!(&.same_session?(chat))
      saved.unshift(chat)
      Dir.mkdir_p(File.dirname(path), 0o700)
      Editor.write_atomic(path) { |file| saved.first(LIMIT).to_json(file) }
    end

    def forget(chat : SavedChat) : Nil
      path = @path || return
      saved = entries
      return unless saved.any?(&.same_session?(chat))
      saved.reject!(&.same_session?(chat))
      Editor.write_atomic(path) { |file| saved.to_json(file) }
    end
  end
end
