/// How a fenced block is shown. A preview classification says nothing
/// about permissions in the host's web view.
enum CompiledMarkdownBlockKind { none, code, mermaid, chartJs, previewableCode }

/// Preserve the original spelling for the header. Only exact fence ids
/// select diagram runtimes, while preview controls accept mixed case.
({CompiledMarkdownBlockKind blockKind, String language, bool inlinePreview})
classifyCodeBlock(String language, String code) {
  final normalized = language.trim().toLowerCase();
  final svg =
      normalized == 'svg' || (normalized == 'xml' && code.contains('<svg'));
  final kind = switch (language) {
    'mermaid' => CompiledMarkdownBlockKind.mermaid,
    'html' when code.contains('new Chart(') || code.contains('Chart.') =>
      CompiledMarkdownBlockKind.chartJs,
    _ when normalized == 'html' || svg =>
      CompiledMarkdownBlockKind.previewableCode,
    _ => CompiledMarkdownBlockKind.code,
  };
  return (blockKind: kind, language: language, inlinePreview: svg);
}

/// The grammar to request from the highlighter. Unrecognized names pass
/// through so the host can use any extra grammars it has registered.
String codeHighlightLanguage(String language) {
  final lower = language.trim().toLowerCase();
  if (lower.isEmpty) return 'plaintext';
  const languageMap = <String, String>{
    'js': 'javascript',
    'ts': 'typescript',
    'py': 'python',
    'rb': 'ruby',
    'sh': 'bash',
    'shell': 'bash',
    'zsh': 'bash',
    'yml': 'yaml',
    'dockerfile': 'docker',
    'kt': 'kotlin',
    'cs': 'csharp',
    'c++': 'cpp',
    'objc': 'objectivec',
    'objective-c': 'objectivec',
    'txt': 'plaintext',
    'text': 'plaintext',
    'md': 'markdown',
  };

  return languageMap[lower] ?? lower;
}

/// Guard the cost of highlighting large streaming blocks. Lengths are
/// UTF-16 code units, and lineCount includes a trailing empty line.
bool renderCodeAsPlainText({
  required String highlightLanguage,
  required bool collapsed,
  required int lineCount,
  required int sourceLength,
  required int displayedLength,
}) =>
    displayedLength > 50000 ||
    (collapsed &&
        highlightLanguage == 'json' &&
        (lineCount > 60 || sourceLength > 4000));

/// Semantic roles of highlight.js classes. Unknown classes inherit the
/// enclosing style. Colour and typeface stay with each renderer.
enum CodeTokenRole {
  keyword,
  docTag,
  comment,
  string,
  number,
  declaration,
  strong,
  type,
  builtIn,
  name,
  attribute,
  meta,
  variable,
  addition,
  deletion,
  emphasis,
}

const codeTokenRoles = <String, CodeTokenRole>{
  'keyword': CodeTokenRole.keyword,
  'selector-tag': CodeTokenRole.keyword,
  'meta-keyword': CodeTokenRole.keyword,
  'literal': CodeTokenRole.keyword,
  'doctag': CodeTokenRole.docTag,
  'comment': CodeTokenRole.comment,
  'quote': CodeTokenRole.comment,
  'string': CodeTokenRole.string,
  'meta-string': CodeTokenRole.string,
  'regexp': CodeTokenRole.string,
  'symbol': CodeTokenRole.string,
  'number': CodeTokenRole.number,
  'bullet': CodeTokenRole.number,
  'title': CodeTokenRole.declaration,
  'selector-id': CodeTokenRole.declaration,
  'selector-class': CodeTokenRole.declaration,
  'link': CodeTokenRole.declaration,
  'section': CodeTokenRole.strong,
  'strong': CodeTokenRole.strong,
  'type': CodeTokenRole.type,
  'class': CodeTokenRole.type,
  'built_in': CodeTokenRole.builtIn,
  'builtin-name': CodeTokenRole.builtIn,
  'name': CodeTokenRole.name,
  'attr': CodeTokenRole.attribute,
  'attribute': CodeTokenRole.attribute,
  'selector-attr': CodeTokenRole.attribute,
  'selector-pseudo': CodeTokenRole.attribute,
  'meta': CodeTokenRole.meta,
  'variable': CodeTokenRole.variable,
  'template-variable': CodeTokenRole.variable,
  'addition': CodeTokenRole.addition,
  'deletion': CodeTokenRole.deletion,
  'emphasis': CodeTokenRole.emphasis,
};
