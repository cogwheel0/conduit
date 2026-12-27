(part) => {
      let last, looks = 0;
      const look = () => {
        const {top} = part.getBoundingClientRect();
        if (top === last || looks++ > 20) {
          parent.postMessage({type: 'conduit-embed-part', top}, '*');
          return;
        }
        last = top;
        setTimeout(look, 50);
      };
      look();
    }