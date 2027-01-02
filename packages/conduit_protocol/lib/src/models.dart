import 'package:freezed_annotation/freezed_annotation.dart';

part 'models.freezed.dart';
part 'models.g.dart';

/// The model memory controls a picker can open on a self-hosted, device
/// connection. A snapshot, not a grant. Read direct.ollamaModels again on
/// opening it. Actions use the current profile and provider model id.
@freezed
abstract class OllamaModelRef with _$OllamaModelRef {
  const factory OllamaModelRef({
    required String profileId,
    required String remoteModelId,
  }) = _OllamaModelRef;

  factory OllamaModelRef.fromJson(Map<String, dynamic> json) =>
      _$OllamaModelRefFromJson(json);
}

/// A model the active server offers.
@freezed
abstract class ModelSummary with _$ModelSummary {
  const factory ModelSummary({
    required String id,
    required String name,
    String? description,

    /// Whether the user has pinned it to the top of the picker.
    @Default(false) bool pinned,

    /// Capability hints the server reported -- vision, tools, reasoning.
    /// Names rather than a fixed struct, because the set is the server's and
    /// grows without this protocol changing.
    @Default(<String>[]) List<String> capabilities,

    /// The direct connection that offers it, by name; null for the
    /// server's own. Two connections can offer a model of the same name,
    /// and the server may too.
    String? connection,

    /// It runs from this device, over a Direct connection of its own or as
    /// Apple's model, and never through the account's server, whose rights
    /// say nothing about it (`Capabilities.temporaryChatsOff`). False for a
    /// Direct connection the server keeps, though that has a [connection].
    @Default(false) bool fromDevice,

    /// It is not the account's own, but of another service: a Direct connection,
    /// also one kept in the account, Apple's model, or Hermes's. Picked last in some
    /// chat, it is no choice for a new one in an account's folder.
    @Default(false) bool otherService,

    /// Absent for Ollama Cloud, server-relayed and non-Ollama models.
    OllamaModelRef? ollama,

    /// A direct model's maker (or provider): the id of a logo in the
    /// app's bundled models.dev catalog (`openai`, `ollama-cloud`). Null
    /// draws the model's initial.
    String? logo,

    /// A coding agent on one of the server's terminals (Open WebUI 0.13.1
    /// and later), listed under [ModelList.agents]; null for every other
    /// model. Its [name] is the picker's ("Codex · gpt-5.1").
    TerminalAgentDto? agent,

    /// Where a model one of the user's own devices offers through Tether
    /// comes from, as Open WebUI names it (`<device> · <connection>`); null
    /// for every other model.
    String? device,

    /// Compare Models offers it (the core's `comparisonOffers`): one of the
    /// account's own that the pickers show, which a comparison can hold.
    @Default(false) bool comparable,
  }) = _ModelSummary;

  factory ModelSummary.fromJson(Map<String, dynamic> json) =>
      _$ModelSummaryFromJson(json);
}

/// Reply to `models.list`.
@freezed
abstract class ModelList with _$ModelList {
  const factory ModelList({
    @Default(<ModelSummary>[]) List<ModelSummary> models,

    /// Show the default image generation model setting. One catalog model
    /// must offer both OpenRouter and image generation. Hidden selections
    /// and terminal agents do not count. Re-read on `models.changed`.
    @Default(false) bool showImageGenerationModel,

    /// The one new turns use when the caller does not name another. Null
    /// when the server offers none, which the composer shows rather than
    /// discovering at send time.
    String? selectedId,

    /// What [selectedId] is called in this chat, where [models] names another:
    /// the chat is on a saved Hermes connection that is not the one in use,
    /// whose agent has the same id. A message there asks whether to switch.
    String? selectedName,

    /// The account's own models couldn't be read, and no other service offers
    /// one: trying again may help, choosing can't.
    @Default(false) bool accountUnread,

    /// The picker's first list, as mobile's: the pinned models, or with
    /// none pinned the first few, the default and the selected one.
    @Default(<String>[]) List<String> featuredIds,

    /// The rest, under "More Models": an untitled group first, then the
    /// titled ones.
    @Default(<ModelSection>[]) List<ModelSection> moreSections,

    /// Models may be pinned and unpinned (`models.setPinned`).
    @Default(false) bool canPin,

    /// The account's default model (Settings › Personalization).
    String? defaultId,

    /// The service of the Default Model in Settings has yet to say what it
    /// offers: that [models] lacks the model doesn't mean it is gone.
    /// `models.changed` comes as that ends.
    @Default(false) bool defaultUnread,

    /// The selected terminal's coding agents, listed after the account's
    /// models under "Coding Agents" (core's `terminalAgentModelsProvider`):
    /// only the server's own terminals offer them, only in a saved chat
    /// ([ModelListQuery.chatId], or a new one that is not temporary), and
    /// only on Open WebUI 0.13.1 and later. Empty when the terminal could
    /// not be asked in time. [featuredIds] may name one (when it is
    /// selected or pinned), and so may [selectedId].
    @Default(<ModelSummary>[]) List<ModelSummary> agents,

    /// The coding agents this chat's replies came from, by model id, named
    /// as the picker names them ("Codex · gpt-5.1"), for a reply's header
    /// when its terminal no longer offers the agent.
    @Default(<String, String>{}) Map<String, String> agentNames,

    /// The coding agent this chat ([ModelListQuery.chatId]) was saved with,
    /// whatever [selectedId] is (that may be another chat's pick): the
    /// window offers to switch to it (`models.select` with it and the chat)
    /// while the chat has no pick of its own. The selection is never
    /// changed for it.
    String? chatAgent,

    /// The revision of the chat's own pick this list was put together with
    /// (0: the chat has none). Every pick `models.select` makes is newer
    /// than any before it, so of two answers for the chat, the one with the
    /// higher revision has the newer pick; for the same revision, the one
    /// asked later is newer.
    @Default(0) int revision,
  }) = _ModelList;

  factory ModelList.fromJson(Map<String, dynamic> json) =>
      _$ModelListFromJson(json);
}

/// A coding agent's place: the terminal it runs on, the agent (`codex`,
/// `claude-code`, ...) and the agent's own model, as its model id
/// (`agent:<terminal>:<agent>:<model>`) names them.
@freezed
abstract class TerminalAgentDto with _$TerminalAgentDto {
  const factory TerminalAgentDto({
    required String terminalId,

    /// The terminal's name, when the server listed it.
    String? terminalName,

    /// The agent's id (`codex`).
    required String agent,

    /// The agent's name as its maker gives it (`Codex`).
    @Default('') String agentName,

    /// The agent's own model (`gpt-5.1`).
    required String model,
  }) = _TerminalAgentDto;

  factory TerminalAgentDto.fromJson(Map<String, dynamic> json) =>
      _$TerminalAgentDtoFromJson(json);
}

/// Params for `models.list`: the chat the picker is for. Nothing set lists
/// for a new chat.
@freezed
abstract class ModelListQuery with _$ModelListQuery {
  const factory ModelListQuery({
    /// The open chat; null for a new one.
    String? chatId,

    /// The new chat is a temporary one, where no coding agent answers.
    @Default(false) bool temporary,
  }) = _ModelListQuery;

  factory ModelListQuery.fromJson(Map<String, dynamic> json) =>
      _$ModelListQueryFromJson(json);
}

/// Params for `models.select`.
@freezed
abstract class SelectModel with _$SelectModel {
  const factory SelectModel({
    required String id,

    /// The chat the picker is for: a coding agent ([ModelList.agents]) is
    /// found among the ones its terminal offers there. Null for a new
    /// chat.
    String? chatId,

    /// The new chat is a temporary one ([ModelListQuery.temporary]): its
    /// pick is its own, never New Chat's, and it offers no coding agent.
    @Default(false) bool temporary,
  }) = _SelectModel;

  factory SelectModel.fromJson(Map<String, dynamic> json) =>
      _$SelectModelFromJson(json);
}

/// A group of models under "More Models"; [label] is empty for the
/// untitled one.
@freezed
abstract class ModelSection with _$ModelSection {
  const factory ModelSection({
    @Default('') String label,
    @Default(<String>[]) List<String> ids,
  }) = _ModelSection;

  factory ModelSection.fromJson(Map<String, dynamic> json) =>
      _$ModelSectionFromJson(json);
}

/// Params for `models.refresh`, for a picker that opens, for Sync Now, for New Chat and
/// for a message without a model. `models.changed` tells what the reading brought.
@freezed
abstract class RefreshModels with _$RefreshModels {
  const factory RefreshModels({
    /// The person asked for it (Sync Now): read now, not only once the list is
    /// a minute old, as for a picker that opens.
    @Default(false) bool asked,

    /// Answered once the lists are read and the default is worked out, or can't
    /// be, five seconds later at most; otherwise at once.
    @Default(false) bool wait,

    /// A new chat starts: only the account's server is asked, and only for its default
    /// model. Nothing is, where a Default Model is set. Answered at once, also with
    /// [wait].
    @Default(false) bool newChat,
  }) = _RefreshModels;

  factory RefreshModels.fromJson(Map<String, dynamic> json) =>
      _$RefreshModelsFromJson(json);
}

/// Params for `models.setPinned`.
@freezed
abstract class SetModelPinned with _$SetModelPinned {
  const factory SetModelPinned({
    required String id,
    required bool pinned,

    /// The chat whose list answers (its selection, its Switch offer); null
    /// for a new chat's.
    String? chatId,
  }) = _SetModelPinned;

  factory SetModelPinned.fromJson(Map<String, dynamic> json) =>
      _$SetModelPinnedFromJson(json);
}

/// Params for `models.options`: the model a chat runs on.
@freezed
abstract class ModelOptionsQuery with _$ModelOptionsQuery {
  const factory ModelOptionsQuery({
    /// Null for the account's selection.
    String? modelId,

    /// The chat a reasoning pick is saved on; null for a new chat.
    String? chatId,

    /// A new chat's own settings, as it would be sent with
    /// (`SendTurn.chatParams`), which decide the effort it sends. Not read for
    /// a stored chat. Null: the answer goes by the model alone.
    Map<String, dynamic>? draft,
  }) = _ModelOptionsQuery;

  factory ModelOptionsQuery.fromJson(Map<String, dynamic> json) =>
      _$ModelOptionsQueryFromJson(json);
}

/// How the picker offers reasoning effort for one model.
@freezed
abstract class ReasoningOptions with _$ReasoningOptions {
  const factory ReasoningOptions({
    /// The model takes a reasoning effort at all.
    @Default(false) bool visible,

    /// The efforts to offer, `automatic` first.
    @Default(<String>[]) List<String> options,

    /// Another value may be typed.
    @Default(false) bool allowsCustom,

    /// What the next turn would send (`automatic` for the server's own).
    @Default('automatic') String current,

    /// The model is an Ollama model, whose effort is its thinking level.
    @Default(false) bool ollama,
  }) = _ReasoningOptions;

  factory ReasoningOptions.fromJson(Map<String, dynamic> json) =>
      _$ReasoningOptionsFromJson(json);
}

/// Reply to `models.options`, `models.setReasoningEffort` and
/// `models.setFastTier`: the picker's extras for one model.
@freezed
abstract class ModelOptionsDto with _$ModelOptionsDto {
  const factory ModelOptionsDto({
    String? modelId,
    @Default(ReasoningOptions()) ReasoningOptions reasoning,

    /// Hermes' Fast tier: null when the model has none, else whether it is
    /// on.
    bool? fastTier,

    /// A new chat's settings after a reasoning pick (it is saved on the
    /// chat as mobile saves it); null when the pick is not for a new chat.
    Map<String, dynamic>? draft,
  }) = _ModelOptionsDto;

  factory ModelOptionsDto.fromJson(Map<String, dynamic> json) =>
      _$ModelOptionsDtoFromJson(json);
}

/// Params for `models.setReasoningEffort`.
@freezed
abstract class SetReasoningEffort with _$SetReasoningEffort {
  const factory SetReasoningEffort({
    required String modelId,

    /// The chat the pick is saved on; null for a new chat, whose settings
    /// are [draft].
    String? chatId,
    @Default(<String, dynamic>{}) Map<String, dynamic> draft,

    /// A preset (`automatic`, `low`, ...) or a custom value.
    required String effort,
  }) = _SetReasoningEffort;

  factory SetReasoningEffort.fromJson(Map<String, dynamic> json) =>
      _$SetReasoningEffortFromJson(json);
}

/// Params for `models.setFastTier`.
@freezed
abstract class SetFastTier with _$SetFastTier {
  const factory SetFastTier({String? modelId, required bool on}) = _SetFastTier;

  factory SetFastTier.fromJson(Map<String, dynamic> json) =>
      _$SetFastTierFromJson(json);
}

/// One option of a model's control.
@freezed
abstract class ModelControlOptionDto with _$ModelControlOptionDto {
  const factory ModelControlOptionDto({
    /// What Open WebUI stores for it.
    required String value,

    /// The server's label; the window names the values it knows (a
    /// reasoning effort's `high`) in its own language.
    @Default('') String label,
  }) = _ModelControlOptionDto;

  factory ModelControlOptionDto.fromJson(Map<String, dynamic> json) =>
      _$ModelControlOptionDtoFromJson(json);
}

/// A setting a model offers beside its name, such as a coding agent's
/// reasoning effort or service tier (Open WebUI's `model_controls`, core's
/// `ModelControl`). Every one picks one of its [options].
@freezed
abstract class ModelControlDto with _$ModelControlDto {
  const factory ModelControlDto({
    /// Open WebUI's key: `reasoning_effort`, `service_tier`, or another
    /// the server names.
    required String key,

    /// The server's label; the window names the two keys above itself.
    @Default('') String label,
    String? description,
    @Default(<ModelControlOptionDto>[]) List<ModelControlOptionDto> options,

    /// The option that applies while the user has picked none, if any.
    String? defaultValue,

    /// The option that applies now: the user's pick, else [defaultValue];
    /// null for none ("Default").
    String? value,
  }) = _ModelControlDto;

  factory ModelControlDto.fromJson(Map<String, dynamic> json) =>
      _$ModelControlDtoFromJson(json);
}

/// Params for `models.controls`.
@freezed
abstract class ModelControlsQuery with _$ModelControlsQuery {
  const factory ModelControlsQuery({
    /// Null for the account's selection.
    String? modelId,

    /// The chat the picker is for, where a coding agent is looked up.
    String? chatId,
  }) = _ModelControlsQuery;

  factory ModelControlsQuery.fromJson(Map<String, dynamic> json) =>
      _$ModelControlsQueryFromJson(json);
}

/// Reply to `models.controls` and `models.setControl`: one model's
/// controls, in the order the server lists them. Empty for a model with
/// none.
@freezed
abstract class ModelControlList with _$ModelControlList {
  const factory ModelControlList({
    String? modelId,
    @Default(<ModelControlDto>[]) List<ModelControlDto> controls,
  }) = _ModelControlList;

  factory ModelControlList.fromJson(Map<String, dynamic> json) =>
      _$ModelControlListFromJson(json);
}

/// Params for `models.setControl`: the pick for one of a model's controls,
/// saved in the account's Open WebUI settings (`ui.params.model_controls`),
/// where every turn and the web client read it.
@freezed
abstract class SetModelControl with _$SetModelControl {
  const factory SetModelControl({
    /// Null for the account's selection.
    String? modelId,
    String? chatId,
    required String key,

    /// One of the control's option values; null clears the pick.
    String? value,
  }) = _SetModelControl;

  factory SetModelControl.fromJson(Map<String, dynamic> json) =>
      _$SetModelControlFromJson(json);
}
