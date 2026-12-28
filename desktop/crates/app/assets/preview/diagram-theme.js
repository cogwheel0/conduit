// Readies Mermaid for one diagram, in a chat and in Preview. `t` are the
// window's greys, `t.other` those of the other appearance (`PreviewTheme::json`).
//
// Without a theme of its own a diagram is drawn in ours: Mermaid makes the other
// colours from these, so they follow the ones the diagram sets. A theme it names
// is drawn in that theme's colours alone.
//
// Resolves with the ground to draw it on, or null for the window's: the
// diagram's own, or one the theme it names was made for. What it leaves to us
// then suits that ground.
window.conduitDiagramTheme = async function (code, t) {
  const greys = (g) => ({
    darkMode: !!g.dark, background: g.bg,
    primaryColor: g.fill, primaryTextColor: g.text, primaryBorderColor: g.line,
    secondaryColor: g.fillAlt, secondaryTextColor: g.text, secondaryBorderColor: g.line,
    tertiaryColor: g.fillAlt, tertiaryTextColor: g.text, tertiaryBorderColor: g.line,
    lineColor: g.line, textColor: g.text, edgeLabelBackground: g.bg,
    noteBkgColor: g.fillAlt, noteTextColor: g.text, noteBorderColor: g.line,
  });
  const setUp = (theme, colours) => mermaid.initialize({
    startOnLoad: false, securityLevel: 'strict', theme, suppressErrorRendering: true,
    htmlLabels: false, flowchart: { htmlLabels: false },
    themeVariables: {
      ...colours, fontFamily: '-apple-system,BlinkMacSystemFont,sans-serif', fontSize: '14px',
    },
  });
  const isDark = (colour) => {
    const canvas = document.createElement('canvas');
    canvas.width = canvas.height = 1;
    const x = canvas.getContext('2d');
    x.fillStyle = colour;
    x.fillRect(0, 0, 1, 1);
    const [r, g, b] = x.getImageData(0, 0, 1, 1).data;
    return r * 299 + g * 587 + b * 114 < 128000;
  };
  // What the diagram before set stays otherwise, and can make this one fail.
  mermaid.mermaidAPI.reset();
  setUp('base', greys(t));
  // As Mermaid lets it through, of what the diagram says: it empties a colour
  // that is none.
  const own = (await mermaid.parse(code)).config || {};
  const colours = Object.fromEntries(
    Object.entries(own.themeVariables || {}).filter(([, value]) => value !== ''));
  if (own.theme && own.theme !== 'base') {
    setUp(own.theme, colours);
    const dark = /dark/.test(own.theme);
    return colours.background || (dark === !!t.dark ? null : dark ? '#333333' : '#ffffff');
  }
  const ground = colours.background || null;
  setUp('base', { ...greys(ground && isDark(ground) !== !!t.dark ? t.other : t), ...colours });
  return ground;
};
