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
        window.addEventListener('scroll', moves, true);
        window.addEventListener('scrollend', stops, true);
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
          window.removeEventListener('scroll', moves, true);
          window.removeEventListener('scrollend', stops, true);
          if (mine === turn && !late) {
            parent.postMessage({type: 'conduit-embed-part', top}, '*');
          }
        };
        look();
      };
    })()