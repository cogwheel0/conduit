part of 'modern_chat_input.dart';

/// Native platform views are recomposited for every animated cursor-opacity
/// frame. Keep the normal animated caret everywhere else, but use a discrete
/// blink while the iOS 26 glass view is present.
@visibleForTesting
bool composerCursorOpacityAnimates({required bool usesNativePlatformView}) =>
    !usesNativePlatformView;

/// Whether the composer should delegate its edit menu to UIKit.
@visibleForTesting
bool composerUsesNativeSystemSelectionMenu({
  required bool isIOS,
  required bool systemMenuSupported,
}) => isIOS && systemMenuSupported;

@visibleForTesting
TextEditingValue composerTextValueAfterInsertion(
  TextEditingValue current,
  String content,
) {
  final selection = current.selection;
  final inserted = insertContentAtSelection(
    current.text,
    selectionStart: selection.isValid ? selection.start : null,
    selectionEnd: selection.isValid ? selection.end : null,
    content: content,
  );
  return TextEditingValue(
    text: inserted.text,
    selection: TextSelection.collapsed(offset: inserted.caret),
    composing: TextRange.empty,
  );
}

@visibleForTesting
TextEditingValue composerTextValueAfterTranscription(
  TextEditingValue current,
  String content,
) {
  if (content.isEmpty) return current;
  final text = current.text;
  final separator = text.isEmpty || RegExp(r'\s$').hasMatch(text) ? '' : ' ';
  return composerTextValueAfterInsertion(
    current.copyWith(selection: TextSelection.collapsed(offset: text.length)),
    '$separator$content',
  );
}

@visibleForTesting
bool directMcpInsertionFitsComposer(TextEditingValue current, String content) {
  final selection = current.selection;
  return core.directMcpInsertionFitsComposer(
    current.text,
    selectionStart: selection.isValid ? selection.start : null,
    selectionEnd: selection.isValid ? selection.end : null,
    content: content,
  );
}

/// Returns a stable UIKit edit-menu model for the composer.
///
/// Keep composer actions limited to operations that mutate the editable field.
/// In particular, "Ask Conduit" belongs to selected response text: adding it
/// here both reinserted the selection into the same field and created a fresh
/// callback identity whenever selection handles moved, forcing UIKit to
/// re-present the menu.
@visibleForTesting
List<IOSSystemContextMenuItem> buildComposerSystemContextMenuItems({
  required List<IOSSystemContextMenuItem> defaultItems,
  required bool ensurePaste,
}) {
  final items = List<IOSSystemContextMenuItem>.from(defaultItems);
  if (!ensurePaste ||
      items.any((item) => item is IOSSystemContextMenuItemPaste)) {
    return items;
  }

  final insertionIndex = items.indexWhere(
    (item) =>
        item is IOSSystemContextMenuItemSelectAll ||
        item is IOSSystemContextMenuItemLookUp ||
        item is IOSSystemContextMenuItemSearchWeb ||
        item is IOSSystemContextMenuItemShare ||
        item is IOSSystemContextMenuItemLiveText,
  );
  const pasteItem = IOSSystemContextMenuItemPaste();
  if (insertionIndex >= 0) {
    items.insert(insertionIndex, pasteItem);
  } else {
    items.add(pasteItem);
  }
  return items;
}

/// What is offered while the open chat has no model.
ComposerAttachmentKinds _kindsBeforeModel(ComposerRead read) =>
    composerAttachmentKindsBeforeModel(read, read(activeConversationProvider));

/// Whether the composer takes a pasted image for the selected model, read
/// through [read]: the native chat page offers paste by it too.
bool composerAcceptsImageInput(ComposerRead read) {
  final model = read(selectedModelProvider);
  if (model == null) return _kindsBeforeModel(read).image;
  if (isHermesModel(model)) {
    // Hermes image input is opt-in. Older servers and capabilities still in
    // flight must remain text-only rather than accepting an attachment the
    // transport cannot faithfully deliver.
    return read(hermesCapabilitiesProvider).asData?.value.inputImages == true;
  }
  return attachingAllowedFor(read, model) &&
      read(visionCapableModelsProvider).contains(model.id);
}

/// Whether the selected model may accept locally pasted/picked images.
/// Reserved direct identities fail closed when their mutable registry binding
/// has been removed or replaced.
bool directModelAcceptsImageInput(Model? model, DirectModelRegistry registry) {
  if (model == null || !hasReservedDirectIdentity(model)) return true;
  return registry.resolve(model) != null && model.isMultimodal == true;
}

/// Whether files may be picked now: the selected model reads some, or there is
/// none yet and they wait for it.
bool composerTakesPickedFiles(ComposerRead read) =>
    read(selectedModelProvider) == null
    ? _kindsBeforeModel(read).file
    : read(fileUploadCapableModelsProvider).isNotEmpty;

/// [composerTakesPickedFiles] for pictures.
bool composerTakesPickedImages(ComposerRead read) =>
    read(selectedModelProvider) == null
    ? _kindsBeforeModel(read).image
    : read(visionCapableModelsProvider).isNotEmpty;

/// Restricts local file picking to what the selected transport can consume.
///
/// OpenWebUI performs server-backed document ingestion, while Hermes and
/// Direct perform bounded local extraction. Direct also accepts image payloads
/// when the selected model advertises multimodal input.
List<String>? localFilePickerExtensionsForModel(
  Model? selectedModel, {
  bool desktopHermes = false,
  bool hermesResponsesFiles = false,
}) {
  if (selectedModel == null) return null;
  if (isHermesModel(selectedModel)) {
    if (desktopHermes) return null;
    final extensions = <String>{...kHermesLocalDocumentPickerExtensions};
    if (hermesResponsesFiles) extensions.add('pdf');
    return extensions.toList(growable: false)..sort();
  }
  if (hasReservedDirectIdentity(selectedModel)) {
    final extensions = <String>{...kDirectLocalDocumentPickerExtensions};
    if (selectedModel.capabilities?['pdf_input'] == true) {
      extensions.add('pdf');
    }
    if (selectedModel.isMultimodal == true) {
      extensions.addAll(
        allSupportedImageFormats.map((extension) => extension.substring(1)),
      );
    }
    return extensions.toList(growable: false)..sort();
  }
  return null;
}

/// Computes the height of the panel that replaces the visible IME.
///
/// The chat's outer safe area becomes active when Android hides the IME. The
/// panel excludes that newly reserved region while retaining the small overlap
/// needed to keep the composer on the same physical baseline.
double fallbackAttachmentPanelHeight({
  required double keyboardHeight,
  required double bottomSafeInset,
  required double retainedSafeAreaOverlap,
  required double availableHeight,
}) {
  final effectiveSafeInset = (bottomSafeInset - retainedSafeAreaOverlap)
      .clamp(0.0, double.infinity)
      .toDouble();
  if (keyboardHeight > 0) {
    return (keyboardHeight - effectiveSafeInset)
        .clamp(0.0, double.infinity)
        .toDouble();
  }

  final preferredHeight = (availableHeight * 0.38)
      .clamp(260.0, 320.0)
      .toDouble();
  return (preferredHeight - effectiveSafeInset)
      .clamp(0.0, double.infinity)
      .toDouble();
}

/// Shared visibility rule used by both compact and expanded '+' branches.
/// Save as Note lives only in the '+' panel, so a draft that can be kept
/// as a note shows the button on any backend.
bool shouldShowComposerOverflowButton({
  required bool isHermesComposer,
  required bool isDirectComposer,
  required bool directSupportsImages,
  bool directHasOverflowActions = false,
  bool hermesHasLocalAttachmentActions = false,
  bool isLibreChatComposer = false,
  bool libreChatHasOverflowActions = false,
  bool draftNoteAvailable = false,
}) {
  if (draftNoteAvailable) return true;
  if (isLibreChatComposer) return libreChatHasOverflowActions;
  if (isHermesComposer) return hermesHasLocalAttachmentActions;
  return !isDirectComposer || directSupportsImages || directHasOverflowActions;
}

/// Builds the actions rendered by the iOS keyboard attachment panel.
///
/// Kept platform-independent so its model-specific restrictions and action
/// payload can be covered by widget tests without an iOS host process.
List<IosKeyboardAttachmentActionConfig> buildIosKeyboardAttachmentActions({
  required AppLocalizations l10n,
  required ComposerOverflowAttachmentAvailability attachmentAvailability,
  required bool hermesMode,
  required bool directMode,
  required bool webSearchAvailable,
  required bool webSearchEnabled,
  required bool imageGenerationAvailable,
  required bool imageGenerationEnabled,
  required List<Tool> availableTools,
  required List<String> selectedToolIds,
  Map<String, String> restingTools = const {},
  required List<ToggleFilter> availableFilters,
  required List<String> selectedFilterIds,
  ComposerPersonalConnections connections = ComposerPersonalConnections.none,
  bool toolSettingsAvailable = false,
  bool compareModelsAvailable = false,
  bool hasMessage = true,
  bool draftNoteAvailable = false,
  CodeInterpreterOffer? codeInterpreter,
}) {
  final items = buildComposerOverflowItems(
    l10n: l10n,
    attachmentAvailability: attachmentAvailability,
    // Web search is also a native Ollama Cloud capability. The availability
    // provider has already resolved whether the active direct model can use it.
    webSearchAvailable: !hermesMode && webSearchAvailable,
    webSearchEnabled: webSearchEnabled,
    imageGenerationAvailable: !hermesMode && imageGenerationAvailable,
    imageGenerationEnabled: imageGenerationEnabled,
    availableTools: hermesMode ? const <Tool>[] : availableTools,
    selectedToolIds: selectedToolIds,
    restingTools: restingTools,
    availableFilters: hermesMode || directMode
        ? const <ToggleFilter>[]
        : availableFilters,
    selectedFilterIds: selectedFilterIds,
    // Personal tool servers and terminals belong to the Open WebUI account.
    connections: hermesMode || directMode
        ? ComposerPersonalConnections.none
        : connections,
    // Personal valves are an Open WebUI server feature.
    toolSettingsAvailable: !hermesMode && !directMode && toolSettingsAvailable,
    // Comparing models is an Open WebUI server feature.
    compareModelsAvailable:
        !hermesMode && !directMode && compareModelsAvailable,
    hasMessage: hasMessage,
    // Notes are the app's own, so every backend can keep a draft as one.
    draftNoteAvailable: draftNoteAvailable,
    codeInterpreter: codeInterpreter,
  );

  return items
      .where((item) {
        if (item.id == ComposerOverflowActionIds.saveDraftAsNote) return true;
        if (hermesMode) {
          return item.enabled &&
              (item.id == ComposerOverflowActionIds.file ||
                  item.id == ComposerOverflowActionIds.photo ||
                  item.id == ComposerOverflowActionIds.camera);
        }
        if (!directMode) {
          return item.id != ComposerOverflowActionIds.mcpContent;
        }
        return item.enabled &&
            (item.section == ComposerOverflowSection.tools ||
                item.id == ComposerOverflowActionIds.file ||
                item.id == ComposerOverflowActionIds.photo ||
                item.id == ComposerOverflowActionIds.camera ||
                item.id == ComposerOverflowActionIds.mcpContent ||
                item.id == ComposerOverflowActionIds.webSearch ||
                item.id == ComposerOverflowActionIds.imageGeneration);
      })
      .map(
        (item) => IosKeyboardAttachmentActionConfig(
          id: item.id,
          label: item.label,
          subtitle: item.subtitle,
          sfSymbol: item.sfSymbol,
          section: item.section.nativeValue,
          // Headings come from the app's strings, never the native side.
          sectionTitle: item.section.titleFor(l10n),
          kind: item.kind == ComposerOverflowItemKind.toggle
              ? IosKeyboardAttachmentActionKind.toggle
              : IosKeyboardAttachmentActionKind.command,
          stateLabel: item.kind == ComposerOverflowItemKind.toggle
              ? (item.selected ? l10n.switchOnLabel : l10n.switchOffLabel)
              : null,
          enabled: item.enabled,
          selected: item.selected,
          dismissesKeyboard: item.dismissesKeyboard,
        ),
      )
      .toList(growable: false);
}
