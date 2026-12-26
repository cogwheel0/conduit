  (() => {
    let frame = null;
    let told = 0;
    let settled = false;
    const reportHeight = () => {
      const root = document.documentElement;
      const whole = root.scrollHeight;
      const own = Math.ceil(root.getBoundingClientRect().height);
      // Without anything in a row, the page is placed freely in the window.
      const height = whole > innerHeight || !document.body?.offsetHeight
        ? whole : own;
      // It may still fill itself.
      if (!settled && height < innerHeight) return;
      const shrunk = frame !== null && innerHeight < frame;
      const same = frame === null || innerHeight === frame;
      frame = innerHeight;
      if (height === told) return;
      told = height;
      if (same || shrunk && whole > innerHeight) {
        parent.postMessage({ type: 'conduit-embed-height', height }, '*');
      }
    };

    window.addEventListener('resize', reportHeight);
    const settle = () => { settled = true; reportHeight(); };
    window.addEventListener('load', () => {
      reportHeight();
      setTimeout(settle, 250);
      setTimeout(reportHeight, 1000);
    });
    // Something it loads may never answer.
    setTimeout(settle, 2000);
    if (typeof ResizeObserver !== 'undefined') {
      const observer = new ResizeObserver(reportHeight);
      const observeDocument = () => {
        if (document.documentElement) observer.observe(document.documentElement);
        if (document.body) observer.observe(document.body);
      };
      observeDocument();
      document.addEventListener('DOMContentLoaded', observeDocument, { once: true });
    }
  })();
