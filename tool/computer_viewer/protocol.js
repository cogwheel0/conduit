// Open Terminal's patch header is six unsigned big-endian 16-bit values.
export function patchHeader(buffer) {
  if (!(buffer instanceof ArrayBuffer) || buffer.byteLength <= 12) return null;
  const view = new DataView(buffer);
  const [width, height, x, y, patchWidth, patchHeight] =
    Array.from({length: 6}, (_, i) => view.getUint16(i * 2));
  if (!width || !height || width > 8192 || height > 8192 ||
      !patchWidth || !patchHeight || x + patchWidth > width ||
      y + patchHeight > height) return null;
  return {width, height, x, y, patchWidth, patchHeight};
}

export function remotePoint(event, bounds, width, height) {
  return {
    x: Math.max(0, Math.min(width - 1, Math.round((event.clientX - bounds.left) * width / bounds.width))),
    y: Math.max(0, Math.min(height - 1, Math.round((event.clientY - bounds.top) * height / bounds.height))),
  };
}

export function canSendInput(controlling, connected, visible) {
  return controlling && connected && visible;
}

// How long to wait before reconnecting after a socket closes with [code].
// The app answers the 'lost' report with core's decision (null refuses). A
// host that only posts messages, as the desktop bridge does, answers nothing
// and gets the same policy as core's computerRetryDelay: a competing viewer,
// an expired session or a policy refusal needs an explicit reopen.
export function lostDelayMs(decision, code, attempt) {
  if (decision !== null && typeof decision === 'object') return decision.delayMs;
  if (code >= 4000 || code === 1008) return null;
  return [1000, 2000, 4000, 8000, 10000][Math.max(0, Math.min(4, attempt))];
}
