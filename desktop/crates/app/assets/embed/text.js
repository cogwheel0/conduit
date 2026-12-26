(() => {
  document.currentScript.remove();
  const paint = document.createElement('canvas')
    .getContext('2d', {willReadFrequently: true});
  const painted = (colour) => {
    paint.clearRect(0, 0, 1, 1);
    paint.fillStyle = colour;
    paint.fillRect(0, 0, 1, 1);
    const [red, green, blue, alpha] = paint.getImageData(0, 0, 1, 1).data;
    return {lightness: red * 0.3 + green * 0.59 + blue * 0.11,
      alpha: alpha / 255};
  };
  // How [element] is seen: not at all, faded out, or with more of the ground
  // around the page behind it than of the page's own.
  const seen = (element) => {
    if (!element.getClientRects().length ||
      getComputedStyle(element).visibility !== 'visible') return null;
    let through = 1, opacity = 1;
    for (; element; element = element.parentElement) {
      const style = getComputedStyle(element);
      opacity *= style.opacity;
      through *= style.backgroundImage !== 'none' ? 0
        : 1 - painted(style.backgroundColor).alpha;
    }
    return {bare: through > 0.5, faded: opacity < 0.1};
  };
  const look = () => {
    if (!document.body) return;
    const shown = [], faded = [];
    const texts = document.createTreeWalker(document.body, 4);
    let onGround = 0;
    for (let n = 0; n < 200 && onGround < 40 && texts.nextNode(); n++) {
      if (!texts.currentNode.data.trim()) continue;
      const element = texts.currentNode.parentElement, how = seen(element);
      if (!how) continue;
      const {color, fill} = getComputedStyle(element);
      const colour = element.ownerSVGElement ? fill : color;
      if (colour === 'none') continue;
      const {lightness, alpha} = painted(colour);
      const hidden = how.faded || alpha < 0.1;
      (hidden ? faded : shown).push({bare: how.bare, lightness});
      if (!hidden && how.bare) onGround++;
    }
    // Nothing but faded text is a page that is still to fade in.
    const read = shown.length ? shown : faded;
    const told = read.filter(({bare}) => bare).map(({lightness}) => lightness);
    if (!told.length && (!read.length ||
      [...document.querySelectorAll('canvas, svg')].some((e) => seen(e)?.bare))) {
      told.push(painted(getComputedStyle(document.body).color).lightness);
    }
    parent.postMessage({type: 'conduit-embed-text',
      darkest: Math.min(255, ...told), lightest: Math.max(0, ...told)}, '*');
  };
  addEventListener('DOMContentLoaded', look);
  addEventListener('load', look);
  // One that follows the system's look by itself has another text then: at once,
  // once its own scripts have heard of it, or as its colours have moved over.
  matchMedia('(prefers-color-scheme: dark)').addEventListener('change', () => {
    look();
    requestAnimationFrame(look);
    setTimeout(look, 500);
  });
})();
