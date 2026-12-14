require "./adapter"

module Garnet::Editor::Agent
  # nil follows the default advertised by this adapter, including after a
  # permission change creates a fresh ACP session.
  record Preferences, model : String? = nil, reasoning : String? = nil

  # The transport supplies both the values and their labels. ACP option IDs
  # are adapter-specific, even for standard model and thought_level categories.
  class Options
    alias P = ACP::Protocol
    getter models : Array(ACP::ModelInfo)
    getter levels : Array(ACP::ConfigChoice)
    getter model : String?
    getter reasoning : String?
    getter model_key : String?
    getter reasoning_key : String?
    getter default_model : String?
    getter default_reasoning : String?

    def initialize(source : P::SessionNewResult, previous : Options? = nil)
      config = source.config_options || [] of P::SessionConfigOption
      entry = config.find { |item| item.category == "model" } || config.find(&.id.in?("model", "models"))
      @model_key = entry.try(&.id)
      @reasoning_key = source.thought_level_config_id
      validate_keys(config)
      @models, @levels = extract_choices(source)
      @model = entry.try(&.current_value) || source.models.try(&.current_model_id)
      @reasoning = config.find { |item| item.id == @reasoning_key }.try(&.current_value)
      if previous && !@model_key && !previous.model_key && !source.models
        @models, @model = previous.models, previous.model
      end
      @default_model = @models.find(&.id.==(previous.try(&.default_model))).try(&.id) || @model
      # A model change can replace the reasoning menu and its default.
      if previous && previous.model == @model
        @default_reasoning = @levels.find(&.value.==(previous.default_reasoning)).try(&.value)
      end
      @default_reasoning ||= @reasoning
    end

    private def extract_choices(source)
      {source.extract_models.uniq(&.id), source.extract_thought_levels.uniq(&.value)}
    rescue
      raise ArgumentError.new("The adapter sent invalid settings.")
    end

    private def validate_keys(config) : Nil
      keys = [@model_key, @reasoning_key].compact
      permission = Adapter.mode_option(config).try(&.id)
      if keys.uniq.size != keys.size || keys.any? { |key| key.empty? || key == "mode" || key == permission || config.count(&.id.==(key)) != 1 }
        raise ArgumentError.new("Ambiguous model, reasoning or permission setting.")
      end
    end

    def updated(config : Array(P::SessionConfigOption), mode : String?) : Options
      actual = Adapter.mode_option(config).try(&.current_value)
      raise ArgumentError.new("The adapter changed permission mode. Start a new conversation.") if actual && actual != mode
      Options.new(P::SessionNewResult.new("", config_options: config), self)
    end

    def apply(client : ACP::ClientSession, id : String, mode : String?, requested : Preferences, previous = Preferences.new) : Tuple(Options, Preferences)
      chosen = models.find(&.id.==(requested.model)).try(&.id)
      # Restore a default only when clearing an explicit override. A change
      # to reasoning alone must respect a model the agent has switched to.
      target = chosen || (default_model if previous.model)
      options = select_model(client, id, mode, target)
      # Read back all config options before validating the next value.
      level = options.levels.find(&.value.==(requested.reasoning)).try(&.value)
      target = level || (options.default_reasoning if previous.reasoning)
      if (key = options.reasoning_key) && target && target != options.reasoning
        options = options.change(client, id, mode, key, target)
        raise ArgumentError.new("The adapter did not confirm the reasoning level.") unless options.reasoning == target
      end
      {options, Preferences.new(chosen, level)}
    end

    private def select_model(client, id, mode, target) : Options
      return self unless (key = model_key) && target && target != model
      options = change(client, id, mode, key, target)
      raise ArgumentError.new("The adapter did not confirm the selected model.") unless options.model == target
      options
    end

    protected def change(client, id, mode, key, target) : Options
      result = client.set_config_option(id, key, target)
      config = result.config_options || raise ArgumentError.new("The adapter did not return updated settings.")
      updated(config, mode)
    end
  end
end
