/// The id of the row that says why the text of field [fieldId] is refused. Both
/// renderers take the row away while the field holds another text, and the page
/// says at its next description whether that one is refused too.
String nativeSheetRefusalId(String fieldId) => '$fieldId-error';
