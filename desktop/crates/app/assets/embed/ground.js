      (() => {
        const system = matchMedia('(prefers-color-scheme: dark)');
        let dark = false;
        let text = null;
        const ground = () => {
          if (!text) return;
          const onDark = Math.max(0, text.darkest - 18);
          const onLight = 255 - text.lightest;
          const [here, there] = dark ? [onDark, onLight] : [onLight, onDark];
          document.getElementById('embed-frame').style.background =
            here >= 80 || there <= here ? '' : dark ? '#fff' : '#121212';
        };
        window.conduitEmbedDark = (now) => { dark = now; ground(); };
        
        window.addEventListener('message', (event) => {
          if (event.data?.type !== 'conduit-embed-text' ||
            event.source !== document.getElementById('embed-frame')?.contentWindow) return;
          const {darkest, lightest} = event.data;
          if (!Number.isFinite(darkest) || !Number.isFinite(lightest)) return;
          text = {darkest, lightest};
          ground();
        });
      })();
