/// Whether decoded [text] holds a control character no text file has: its
/// bytes were binary, though they read as UTF-8. Tabs, line ends and form
/// feeds are a text's.
bool holdsBinaryControls(String text) =>
    text.contains(RegExp(r'[\x00-\x08\x0b\x0e-\x1f\x7f]'));
