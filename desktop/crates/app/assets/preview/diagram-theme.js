// Readies Mermaid for one diagram, in a chat and in Preview. `t` are the
// window's greys, `t.other` those of the other appearance (`PreviewTheme::json`).
//
// Without a theme of its own a diagram is drawn in ours: Mermaid makes the other
// colours from these, so they follow the ones the diagram sets. A theme it names
// is drawn in that theme's colours alone.
//
// Resolves with the ground to draw it on, or null for the window's: the
// diagram's own, or one the theme it names was made for. What it leaves to us
// then suits that ground. A transparent ground is none, and one that can be seen
// through is as it looks on the window's.
window.conduitDiagramTheme = async function (code, t) {
  // Mermaid's themes, and whether each is made for a dark ground. It draws any
  // other name as `default`.
  const themes = {
    default: false, forest: false, neutral: false, neo: false, redux: false,
    'redux-color': false, dark: true, 'neo-dark': true, 'redux-dark': true,
    'redux-dark-color': true,
  };
  const greys = (g) => ({
    darkMode: !!g.dark, background: g.bg,
    primaryColor: g.fill, primaryTextColor: g.text, primaryBorderColor: g.line,
    secondaryColor: g.fillAlt, secondaryTextColor: g.text, secondaryBorderColor: g.line,
    tertiaryColor: g.fillAlt, tertiaryTextColor: g.text, tertiaryBorderColor: g.line,
    lineColor: g.line, textColor: g.text, edgeLabelBackground: g.bg,
    noteBkgColor: g.fillAlt, noteTextColor: g.text, noteBorderColor: g.line,
  });
  // `kept`: what the diagram has no say in.
  const setUp = (theme, colours, kept) => mermaid.initialize({
    startOnLoad: false, securityLevel: 'strict', theme, suppressErrorRendering: true,
    secure: [
      'secure', 'securityLevel', 'startOnLoad', 'maxTextSize', 'suppressErrorRendering',
      'maxEdges', ...kept,
    ],
    htmlLabels: false, flowchart: { htmlLabels: false },
    themeVariables: {
      fontFamily: '-apple-system,BlinkMacSystemFont,sans-serif', fontSize: '14px', ...colours,
    },
  });
  // A colour as it looks on the opaque `page`, and whether white can be read
  // better on it than black (WCAG's contrast). Null for what is no colour, or
  // can't be seen.
  const colourOn = (page, colour) => {
    const canvas = document.createElement('canvas');
    canvas.width = canvas.height = 1;
    const x = canvas.getContext('2d');
    // A canvas keeps the last colour where it can't read one.
    const [read, again] = ['#000000', '#ffffff'].map((before) => {
      x.fillStyle = before;
      x.fillStyle = colour;
      return x.fillStyle;
    });
    if (!colour || read !== again) return null;
    const paint = (fill) => {
      x.fillStyle = fill;
      x.fillRect(0, 0, 1, 1);
      return [...x.getImageData(0, 0, 1, 1).data];
    };
    if (paint(colour)[3] === 0) return null;
    paint(page);
    const seen = paint(colour).slice(0, 3);
    const [r, g, b] = seen.map((part) => {
      const share = part / 255;
      return share <= 0.04045 ? share / 12.92 : ((share + 0.055) / 1.055) ** 2.4;
    });
    return {
      colour: `rgb(${seen.join(', ')})`,
      dark: r * 0.2126 + g * 0.7152 + b * 0.0722 <= 0.179,
    };
  };
  const read = async (kept) => {
    // What the diagram before set stays otherwise, and can make this one fail.
    mermaid.mermaidAPI.reset();
    setUp('base', greys(t), kept);
    return (await mermaid.parse(code)).config || {};
  };
  // Mermaid draws a note instead of one this long, which it never reads.
  if (code.length > mermaid.mermaidAPI.defaultConfig.maxTextSize) {
    setUp('base', greys(t), []);
    return null;
  }
  // As Mermaid lets it through, of what the diagram says: it empties a colour
  // that is none.
  let own;
  try {
    own = await read([]);
  } catch {
    // Some themes can't be made with such a colour: then each apart.
    const { theme } = await read(['themeVariables']);
    own = { ...await read(['theme']), theme };
  }
  const colours = Object.fromEntries(
    Object.entries(own.themeVariables || {}).filter(([, value]) => value !== ''));
  const ground = colourOn(t.bg, colours.background);
  if (ground) colours.background = ground.colour;
  else delete colours.background;
  // A sequence's numbers stand on badges in the colour of its arrows, or on what
  // shows through those.
  const draw = (theme, all, paper) => {
    setUp(theme, all, ['themeVariables']);
    const { signalColor } = mermaid.mermaidAPI.getConfig().themeVariables;
    const badge = colourOn(paper, signalColor) || colourOn(paper, paper);
    const sequenceNumberColor = badge.dark ? '#ffffff' : '#000000';
    setUp(theme, { sequenceNumberColor, ...all }, ['themeVariables']);
  };
  if (own.theme && own.theme !== 'base') {
    const theme = Object.hasOwn(themes, own.theme) ? own.theme : 'default';
    const dark = themes[theme];
    const made = dark === !!t.dark ? null : dark ? '#333333' : '#ffffff';
    const paper = ground ? ground.colour : made;
    draw(theme, colours, paper || t.bg);
    return paper;
  }
  const paper = ground && ground.colour;
  const ours = greys(ground && ground.dark !== !!t.dark ? t.other : t);
  draw('base', { ...ours, ...colours }, paper || t.bg);
  return paper;
};
