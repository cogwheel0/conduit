(() => {
      const ends = 'onscrollend' in window;
      // Without a word on the end, a rest that no pause lasts.
      const rest = ends ? 6 : 15;
      let turn = 0;
      return (part) => {
        const mine = ++turn;
        const from = performance.now();
        const moving = new Set();
        const moves = ({target}) => { if (ends) moving.add(target); };
        const stops = ({target}) => moving.delete(target);
        // The host can't tell whose tap it saw: a later one is not for this.
        const later = ({isTrusted}) => { if (isTrusted) turn++; };
        const hears = Object.entries({scroll: moves, scrollend: stops,
          pointerdown: later, keydown: later});
        for (const [type, run] of hears) window.addEventListener(type, run, true);
        let last, still = 0;
        const look = () => {
          const {top} = part.getBoundingClientRect();
          still = top === last && !moving.size ? still + 1 : 0;
          last = top;
          const late = performance.now() - from > 1500;
          if (mine === turn && !late && still < rest) {
            requestAnimationFrame(look);
            return;
          }
          for (const [type, run] of hears) {
            window.removeEventListener(type, run, true);
          }
          if (mine === turn && !late) {
            parent.postMessage({type: 'conduit-embed-part', top}, '*');
          }
        };
        look();
      };
    })()