// Readies Mermaid for one diagram, in a chat and in Preview. `t` are the
// window's greys, `t.other` those of the other appearance (`PreviewTheme::json`).
//
// Without a theme of its own a diagram is drawn in ours: Mermaid makes the other
// colours from these, so they follow the ones the diagram sets. A theme it names
// is drawn in that theme's colours alone.
//
// Resolves with the ground to draw it on, or null for the window's: the
// diagram's own, or one the theme it names was made for. What it leaves to us
// then suits that ground. A transparent ground is none.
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
  // Null for what is no colour, or can't be seen.
  const colourOf = (colour) => {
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
    x.fillRect(0, 0, 1, 1);
    const [r, g, b, a] = x.getImageData(0, 0, 1, 1).data;
    return a === 0 ? null : { colour, dark: r * 299 + g * 587 + b * 114 < 128000 };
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
  const ground = colourOf(colours.background);
  if (!ground) delete colours.background;
  if (own.theme && own.theme !== 'base') {
    const theme = Object.hasOwn(themes, own.theme) ? own.theme : 'default';
    setUp(theme, colours, ['themeVariables']);
    const dark = themes[theme];
    if (ground) return ground.colour;
    return dark === !!t.dark ? null : dark ? '#333333' : '#ffffff';
  }
  const ours = greys(ground && ground.dark !== !!t.dark ? t.other : t);
  // A sequence's numbers stand on badges in the colour of its arrows.
  const badge = colourOf(colours.signalColor || colours.textColor || ours.textColor);
  const sequenceNumberColor = badge && !badge.dark ? '#000000' : '#ffffff';
  setUp('base', { ...ours, sequenceNumberColor, ...colours }, ['themeVariables']);
  return ground && ground.colour;
};
