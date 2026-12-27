window.MathJax = {
  tex: {
    packages: ['mhchem'],
    inlineMath: [
      ['$', '$'],
      ['\\(', '\\)'],
    ],
    displayMath: [
      ['$$', '$$'],
      ['\\[', '\\]'],
    ],
  },
  svg: {
    fontCache: 'global',
  },
};

// The renderer holds only part of its font, and asks for the rest by name
// while it draws (ℝ, ℓ, ✓). The parts the app ships are read from its own
// assets then, each once; for any other the letter is written as text.
// mathjax_font/README.md says where they come from.
document.addEventListener('DOMContentLoaded', () => {
  const engine = window.MathJax.flutterTeXLiteDOM;
  if (!engine) return;
  const parts = new Set([
    'arrows', 'calligraphic', 'double-struck', 'fraktur', 'math', 'monospace',
    'sans-serif', 'script', 'shapes', 'symbols', 'symbols-b-i',
  ]);
  const { mathjax } = window.MathJax._.mathjax;
  mathjax.asyncIsSynchronous = true;
  mathjax.asyncLoad = (path) => {
    const part = path.split('/').pop().replace(/\.js$/, '');
    if (!parts.has(part)) throw new Error(`No font part ${part}`);
    const request = new XMLHttpRequest();
    request.open('GET', `../../../assets/mathjax_font/${part}.js`, false);
    request.send();
    if (request.status !== 200) throw new Error(`Font part ${part} not read`);
    (0, eval)(request.responseText);
  };

  // MathJax would give up the formula, read the part and draw it again. Read
  // here, a letter is there at once, or for good is not.
  const { font } = engine.outputJax;
  const getChar = font.getChar.bind(font);
  font.getChar = (name, code) => {
    const variant = font.getVariant(name);
    const file = variant.chars[code];
    if (!file || Array.isArray(file)) return getChar(name, code);
    delete variant.chars[code];
    variant.linked.forEach((chars) => delete chars[code]);
    font.loadDynamicFileSync(file);
    const char = variant.chars[code];
    return Array.isArray(char) ? char : undefined;
  };
  const getDelimiter = font.getDelimiter.bind(font);
  font.getDelimiter = (code) => {
    const file = font.delimiters[code];
    if (!file || 'dir' in file) return getDelimiter(code);
    font.delimiters[code] = null;
    font.loadDynamicFileSync(file);
    return font.delimiters[code];
  };
});
