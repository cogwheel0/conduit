window.MathJax = {
  tex: {
    // Only what draws: none of these loads, links, styles or runs anything
    // (action, html, require, setoptions, unicode, bbox and enclose can).
    packages: [
      'mhchem', 'amscd', 'boldsymbol', 'braket', 'cancel', 'color', 'extpfeil',
      'gensymb', 'mathtools', 'newcommand', 'textcomp', 'verb', 'configmacros',
    ],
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

// Names KaTeX has and MathJax does not, as KaTeX defines them.
const formulaMacros = {
  AA: 'Å',
  aa: 'å',
  AE: 'Æ',
  ae: 'æ',
  alef: '\\aleph',
  alefsym: '\\aleph',
  Alpha: '\\mathrm{A}',
  approxcoloncolon: '\\mathrel{\\approx\\mathrel{\\mkern-1.2mu}\\dblcolon}',
  arcctg: '\\operatorname{arcctg}',
  arctg: '\\operatorname{arctg}',
  argmax: '\\operatorname*{arg\\,max}',
  argmin: '\\operatorname*{arg\\,min}',
  Beta: '\\mathrm{B}',
  bm: '\\boldsymbol',
  bold: '\\mathbf',
  bull: '\\bullet',
  ch: '\\operatorname{ch}',
  Chi: '\\mathrm{X}',
  clubs: '\\clubsuit',
  cnums: '\\mathbb{C}',
  coloncolon: '\\dblcolon',
  coloncolonapprox: '\\Colonapprox',
  coloncolonequals: '\\Coloneqq',
  coloncolonminus: '\\Coloneq',
  coloncolonsim: '\\Colonsim',
  colonequals: '\\coloneqq',
  colonminus: '\\coloneq',
  Complex: '\\mathbb{C}',
  copyright: '©',
  cosec: '\\operatorname{cosec}',
  cotg: '\\operatorname{cotg}',
  ctg: '\\operatorname{ctg}',
  cth: '\\operatorname{cth}',
  dag: '\\dagger',
  Dagger: '\\ddagger',
  Darr: '\\Downarrow',
  dArr: '\\Downarrow',
  darr: '\\downarrow',
  ddag: '\\ddagger',
  diamonds: '\\diamondsuit',
  DOTSB: '',
  DOTSI: '',
  DOTSX: '',
  dotsx: '\\ldots\\,',
  empty: '\\emptyset',
  enskip: '\\kern.5em',
  Epsilon: '\\mathrm{E}',
  equalscolon: '\\eqqcolon',
  equalscoloncolon: '\\Eqqcolon',
  Eta: '\\mathrm{H}',
  exist: '\\exists',
  gdef: '\\def',
  gray: ['\\textcolor{gray}{#1}', 1],
  Harr: '\\Leftrightarrow',
  hArr: '\\Leftrightarrow',
  harr: '\\leftrightarrow',
  hearts: '\\heartsuit',
  i: 'ı',
  image: '\\Im',
  infin: '\\infty',
  Iota: '\\mathrm{I}',
  isin: '\\in',
  j: 'ȷ',
  Kappa: '\\mathrm{K}',
  KaTeX: '\\text{KaTeX}',
  lang: '\\langle',
  Larr: '\\Leftarrow',
  lArr: '\\Leftarrow',
  larr: '\\leftarrow',
  lBrace: '\\mathopen{\\{\\mkern-3.2mu[}',
  llbracket: '\\mathopen{[\\mkern-3.2mu[}',
  lq: '`',
  Lrarr: '\\Leftrightarrow',
  lrArr: '\\Leftrightarrow',
  lrarr: '\\leftrightarrow',
  mathellipsis: '\\ldots',
  mathsterling: '£',
  medspace: '\\:',
  minuscolon: '\\eqcolon',
  minuscoloncolon: '\\Eqcolon',
  minuso: '\\ominus',
  Mu: '\\mathrm{M}',
  N: '\\mathbb{N}',
  natnums: '\\mathbb{N}',
  notni: '\\not\\ni',
  Nu: '\\mathrm{N}',
  O: 'Ø',
  o: 'ø',
  OE: 'Œ',
  oe: 'œ',
  Omicron: '\\mathrm{O}',
  operatornamewithlimits: '\\operatorname*',
  P: '¶',
  plim: '\\operatorname*{plim}',
  plusmn: '\\pm',
  pounds: '£',
  R: '\\mathbb{R}',
  rang: '\\rangle',
  Rarr: '\\Rightarrow',
  rArr: '\\Rightarrow',
  rarr: '\\rightarrow',
  ratio: '\\vcentcolon',
  rBrace: '\\mathclose{]\\mkern-3.2mu\\}}',
  real: '\\Re',
  Reals: '\\mathbb{R}',
  reals: '\\mathbb{R}',
  relax: '',
  Rho: '\\mathrm{P}',
  rq: '\'',
  rrbracket: '\\mathclose{]\\mkern-3.2mu]}',
  sdot: '\\cdot',
  sect: '\\S',
  sh: '\\operatorname{sh}',
  simcoloncolon: '\\mathrel{\\sim\\mathrel{\\mkern-1.2mu}\\dblcolon}',
  spades: '\\spadesuit',
  ss: 'ß',
  sub: '\\subset',
  sube: '\\subseteq',
  supe: '\\supseteq',
  Tau: '\\mathrm{T}',
  textmd: '\\textrm',
  tg: '\\operatorname{tg}',
  th: '\\operatorname{th}',
  thetasym: '\\vartheta',
  thickspace: '\\;',
  Uarr: '\\Uparrow',
  uArr: '\\Uparrow',
  uarr: '\\uparrow',
  underbar: ['\\underline{\\text{#1}}', 1],
  varvdots: '\\vdots',
  vcentcolon: '\\mathrel{\\mathop\\ordinarycolon}',
  weierp: '\\wp',
  Z: '\\mathbb{Z}',
  Zeta: '\\mathrm{Z}',
};
const formulaColors = {
  blue: '6495ed', blueA: 'ccfaff', blueB: '80f6ff', blueC: '63d9ea',
  blueD: '11accd', blueE: '0c7f99', goldA: 'ffd0a9', goldB: 'ffbb71',
  goldC: 'ff9c39', goldD: 'e07d10', goldE: 'a75a05', grayA: 'f6f7f7',
  grayB: 'f0f1f2', grayC: 'e3e5e6', grayD: 'd6d8da', grayE: 'babec2',
  grayF: '888d93', grayG: '626569', grayH: '3b3e40', grayI: '21242c',
  green: '28ae7b', greenA: 'b6ffb0', greenB: '8af281', greenC: '74cf70',
  greenD: '1fab54', greenE: '0d923f', kaBlue: '314453', kaGreen: '71b307',
  maroonA: 'ffbde0', maroonB: 'ff92c6', maroonC: 'ed5fa6', maroonD: 'ca337c',
  maroonE: '9e034e', mintA: 'f5f9e8', mintB: 'edf2df', mintC: 'e0e5cc',
  orange: 'ffa500', pink: 'ff00af', purple: '9d38bd', purpleA: 'ddd7ff',
  purpleB: 'c6b9fc', purpleC: 'aa87ff', purpleD: '7854ab', purpleE: '543b78',
  red: 'df0030', redA: 'fca9a9', redB: 'ff8482', redC: 'f9685d',
  redD: 'e84d39', redE: 'bc2612', tealA: '94fff5', tealB: '26edd5',
  tealC: '01d1c1', tealD: '01a995', tealE: '208170',
};
for (const [name, color] of Object.entries(formulaColors)) {
  formulaMacros[name] = [`\\textcolor{##${color}}{#1}`, 1];
}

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

  // \providecommand is a \newcommand that leaves a name that is taken alone.
  const { MapHandler, Token, newcommand } = window.MathJax._.input.tex;
  const { NewCommand } = newcommand.NewcommandMethods.default;
  const { NewcommandUtil } = newcommand.NewcommandUtil;
  const provide = (parser, name) => {
    const start = parser.i;
    const command = NewcommandUtil.GetCsNameArgument(parser, name);
    const { handlers } = parser.configuration;
    if (
      !handlers.get('macro').lookup(command) &&
      !handlers.get('delimiter').lookup(`\\${command}`)
    ) {
      parser.i = start;
      NewCommand(parser, name);
      return;
    }
    NewcommandUtil.GetArgCount(parser, name);
    parser.GetBrackets(name);
    parser.GetArgument(name);
    parser.Push(parser.itemFactory.create('null'));
  };
  MapHandler.MapHandler.getMap('Newcommand-macros')
    .add('providecommand', new Token.Macro('providecommand', provide));

  // What a formula defines (a command, a colour, a label) holds for it alone,
  // as in KaTeX. A renderer of its own is slow, so only such a formula gets one.
  const defines =
    /\\(?:(?:re)?new(?!line)|Newextarrow|provide|g?def|let(?![a-z])|label|Declare|mathtoolsset|usetagform)/;
  engine.options = { macros: formulaMacros };
  const own = () => {
    const other = new engine.constructor();
    other.adaptor = engine.adaptor;
    other.outputJax = engine.outputJax;
    other.options = engine.options;
    return other;
  };
  const draw = engine.math2SVG.bind(engine);
  engine.math2SVG = (math, type = 'teX', options = {}) => {
    const defining = type === 'teX' && defines.test(math);
    const svg = defining
      ? own().math2SVG(math, type, options)
      : draw(math, type, options);
    return svg && pointsNowhere(svg) ? inOnePicture(svg) : '';
  };
});

// A formula is somebody else's text. Whatever a command lets through, its
// picture has no link, no address and no style that could name one.
function pointsNowhere(svg) {
  const drawn = svg.replace(/ data-[\w-]+="[^"]*"/g, '');
  const colors = [...drawn.matchAll(/ (?:fill|stroke|color)="([^"]*)"/g)];
  return (
    !/<(?:a|image|script|style|foreignObject)\b/i.test(drawn) &&
    !/href="(?!#)/i.test(drawn) &&
    !/ style="[^"]*(?:\(|\\|@|&)/i.test(drawn) &&
    colors.every(([, color]) => /^(?:#[\da-f]{3,8}|[a-z]+)$/i.test(color))
  );
}

// The app's painter knows no picture within a picture, and MathJax makes one of
// the middle of a tall bracket or a long arrow, and two of a formula with a
// number beside it. Nor does it have MathJax's style sheet, which says how a
// table's lines are drawn. Both become part of the picture itself.
function inOnePicture(svg) {
  const [, root, rest] = svg.match(/^<svg ([^>]*)>(.*)$/s);
  const read = (attributes, name) =>
    (attributes.match(new RegExp(`(?:^| )${name}="([^"]*)"`)) || [])[1];
  // A formula with a number is as wide as its page, but at least this (in ex).
  const [, least] = root.match(/min-width: ([\d.]+)ex/) || [];
  let sized = root;
  let cuts = 0;
  const inner = /<svg ([^>]*)>((?:(?!<\/?svg\b).)*)<\/svg>/gs;
  const part = (_, attributes, content) => {
    const [left, top, width, height] = read(attributes, 'viewBox')
      .split(' ')
      .map(Number);
    const numbers = attributes.includes('data-labels');
    if (numbers || attributes.includes('data-table')) {
      const page = (least * height) / parseFloat(read(root, 'height'));
      sized = root.replace(
        'width="100%"',
        `width="${least}ex" viewBox="0 ${top} ${page} ${height}"`,
      );
      // The numbers stand at the right, the formula in the middle.
      const x = numbers ? page - left - width : (page - width) / 2 - left;
      return `<g transform="translate(${x},0)">${content}</g>`;
    }
    const x = read(attributes, 'x') - left;
    const y = read(attributes, 'y') - top;
    const id = `cut-${++cuts}`;
    return (
      `<clipPath id="${id}"><rect x="${left}" y="${top}" ` +
      `width="${width}" height="${height}"></rect></clipPath>` +
      `<g transform="translate(${x},${y})">` +
      `<g clip-path="url(#${id})">${content}</g></g>`
    );
  };
  // An attribute can hold the formula's source, and with it a "<svg".
  let parts = rest.replace(
    /<\w+(?: [\w:-]+="[^"]*")*/g,
    (tag) => `<${tag.slice(1).replace(/</g, '&lt;')}`,
  );
  // From the inside out: a bracket can stand in a formula with a number.
  for (let before; before !== parts; ) {
    before = parts;
    parts = parts.replace(inner, part);
  }
  const lined = parts.replace(
    /<(?:line data-line|rect data-frame)="\w+" class="mjx-(\w+)"/g,
    (line, look) =>
      `${line} fill="none" stroke-width="70"` +
      ({
        dashed: ' stroke-dasharray="140"',
        dotted: ' stroke-linecap="round" stroke-dasharray="0,140"',
      }[look] || ''),
  );
  return `<svg ${sized}>${lined}`;
}
