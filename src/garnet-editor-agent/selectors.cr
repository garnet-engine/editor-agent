module Garnet::Editor::Agent
  class Sidebar
    private def preferences_for(adapter : Adapter?) : Preferences
      return Preferences.new unless adapter
      saved = @settings["garnet.agent", adapter.key].try(&.as_h?)
      Preferences.new(saved.try(&.["model"]?).try(&.as_s?), saved.try(&.["reasoning"]?).try(&.as_s?))
    end

    private def sync_preferences(session : Session) : Nil
      adapter = @adapter || return
      return if !session.options || session.closed? || @preferences == session.preferences
      @preferences = session.preferences
      @settings["garnet.agent", adapter.key] = JSON.parse({model: @preferences.model, reasoning: @preferences.reasoning}.to_json)
    rescue IO::Error
      @notice = "Could not save the model and reasoning preferences."
    end

    private def select_adapter(adapter : Adapter) : Nil
      return if @working || !@queue.empty? || adapter == @adapter
      reset
      @last_plan = nil
      @adapter = adapter
      @preferences = preferences_for(adapter)
      @focus_prompt = true
      @settings["garnet.agent", "adapter"] = JSON::Any.new(adapter.key)
    end

    # Discover only after an explicit click or first prompt. Reuse the same
    # session and permission policy when the user is ready to send.
    private def load_options(id : String) : Nil
      return if @working || !@queue.empty?
      @pending_menu = {id, @input.buffer.revision}
      start_session.connect
    end

    private def show_pending_menu(session : Session) : Nil
      pending = @pending_menu || return
      @pending_menu = nil
      id, revision = pending
      return if session.closed? || !@workspace.sidebar_open? || !@page.chat? || revision != @input.buffer.revision
      @menus[id]?.try { |menu| menu << U::Shown.new(true) }
    end

    private def select_options(requested : Preferences) : Nil
      return if @working || !@queue.empty?
      session = @session || return
      options = session.options || return
      @focus_prompt = true
      if !options.model_key && requested.model != @preferences.model
        # Adapters with legacy model lists accept a model only at session creation.
        reset(@mode)
        adapter = @adapter || return
        @session = replacement = Session.new(@workspace, adapter, @mode, preferences: requested)
        replacement.connect
      else
        session.configure(requested)
      end
    end

    private def agent_selectors : Entity
      controls = row(4_f32)
      active = @adapter
      adapters = @adapters
      controls << selector("acp", "ACP agent", active.try(&.label) || "ACP", adapters.map(&.label),
        adapters.index(active), width: 202_f32) { |index| select_adapter(adapters[index]) }
      options = @shown_options unless @session.try(&.closed?)
      controls << model_selector(options)
      controls << reasoning_selector(options)
      controls
    end

    private def model_selector(options : Options?) : Entity
      models = options.try(&.models) || [] of ACP::ModelInfo
      model = models.index(&.id.==(@preferences.model))
      model_name = models.find(&.current?).try(&.name) || @preferences.model || "Model"
      selector("model", "Model", model_name, ["Agent Default"] + models.map(&.name),
        model ? model + 1 : 0, width: 276_f32, load: options.nil?) do |index|
        id = models[index - 1].id if index > 0
        select_options(Preferences.new(id)) if id != @preferences.model
      end
    end

    private def reasoning_selector(options : Options?) : Entity
      levels = options.try(&.levels) || [] of ACP::ConfigChoice
      level = levels.index(&.value.==(@preferences.reasoning))
      effort = levels.find(&.current?).try(&.name) || @preferences.reasoning || "Reasoning"
      selector("reasoning", "Reasoning", effort, ["Agent Default"] + levels.map(&.name),
        level ? level + 1 : 0, width: 192_f32, load: options.nil?) do |index|
        value = levels[index - 1].value if index > 0
        select_options(Preferences.new(@preferences.model, value))
      end
    end
  end
end
