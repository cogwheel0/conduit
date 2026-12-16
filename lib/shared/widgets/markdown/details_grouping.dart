import 'package:conduit_markdown/conduit_markdown.dart';

import 'compiled_markdown_document.dart';

/// [data] as a section of a group, or null when it is not a section a group
/// takes (a plain `<details>`), so it ends a run.
GroupSection? groupSectionOfDetails(CompiledMarkdownDetailsData data) =>
    switch (data.kind) {
      CompiledMarkdownDetailsKind.reasoning => GroupSection.reasoning(
        done: data.isDone,
        pending: data.isPending,
        hasBody: data.hasBody,
      ),
      CompiledMarkdownDetailsKind.toolCall => GroupSection.toolCall(
        name: data.name,
        done: data.isDone,
        pending: data.isPending,
        status: data.status,
        isError: data.toolCallData?.isError ?? false,
      ),
      CompiledMarkdownDetailsKind.codeInterpreter =>
        GroupSection.codeInterpreter(pending: data.isPending),
      CompiledMarkdownDetailsKind.generic => null,
    };

/// [blocks] with each run of sections joined into one group when the core's
/// rule groups it ([sectionsFormGroup]), in one pass: the list
/// [appendGroupedCompiledBlock] builds block by block, without copying a
/// growing run on every append.
List<CompiledMarkdownBlock> groupCompiledBlocks(
  Iterable<CompiledMarkdownBlock> blocks,
) {
  final grouped = <CompiledMarkdownBlock>[];
  final runBlocks = <CompiledMarkdownBlock>[];
  final runItems = <CompiledMarkdownDetailsBlock>[];
  void endRun() {
    if (runItems.isNotEmpty &&
        sectionsFormGroup(
          runItems.map((item) => groupSectionOfDetails(item.detailsData)!),
        )) {
      grouped.add(
        CompiledMarkdownDetailsGroup(
          blockId: 'group:${runItems.first.blockId}:${runItems.first.type}',
          items: List.of(runItems),
        ),
      );
    } else {
      grouped.addAll(runBlocks);
    }
    runBlocks.clear();
    runItems.clear();
  }

  for (final block in blocks) {
    final items = _sectionItems(block);
    if (items == null) {
      endRun();
      grouped.add(block);
    } else {
      runBlocks.add(block);
      runItems.addAll(items);
    }
  }
  endRun();
  return grouped;
}

/// Adds [block] after [blocks], joined with the sections at their end into
/// one group when the core's rule groups them ([sectionsFormGroup]). Only
/// the end of [blocks] changes, so building a list block by block gives the
/// same groups as building it whole ([groupCompiledBlocks]). Returns the
/// index of the block that holds [block].
int appendGroupedCompiledBlock(
  List<CompiledMarkdownBlock> blocks,
  CompiledMarkdownBlock block,
) {
  final incoming = _sectionItems(block);
  if (incoming != null) {
    var start = blocks.length;
    while (start > 0 && _sectionItems(blocks[start - 1]) != null) {
      start--;
    }
    if (start < blocks.length) {
      final items = <CompiledMarkdownDetailsBlock>[
        for (final previous in blocks.skip(start)) ..._sectionItems(previous)!,
        ...incoming,
      ];
      if (sectionsFormGroup(
        items.map((item) => groupSectionOfDetails(item.detailsData)!),
      )) {
        blocks.replaceRange(start, blocks.length, [
          CompiledMarkdownDetailsGroup(
            blockId: 'group:${items.first.blockId}:${items.first.type}',
            items: items,
          ),
        ]);
        return start;
      }
    }
  }
  blocks.add(block);
  return blocks.length - 1;
}

/// The sections [block] adds to a run, or null when it ends one. A
/// visualization's block stands alone, as Open WebUI draws one outside any
/// group: it is drawn only as a display part of its own
/// (`VisualizationSlot.around`).
List<CompiledMarkdownDetailsBlock>? _sectionItems(
  CompiledMarkdownBlock block,
) => switch (block) {
  CompiledMarkdownDetailsGroup(:final items) => items,
  CompiledMarkdownDetailsBlock(:final detailsData)
      when detailsData.kind != CompiledMarkdownDetailsKind.generic &&
          !detailsData.isVisualization =>
    [block],
  _ => null,
};
