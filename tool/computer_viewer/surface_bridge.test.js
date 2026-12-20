// The scripts the app's Computer surface runs in the viewer page, read from
// the Dart source itself (raw strings there, so what runs here is exactly
// what the app injects), driven in a stand-in page whose viewer is ready
// when the test says so.
import test from 'node:test';
import assert from 'node:assert/strict';
import {readFile} from 'node:fs/promises';
import vm from 'node:vm';

const dart = await readFile(
  new URL('../../lib/features/terminal/widgets/computer_surface.dart', import.meta.url), 'utf8');

function script(name) {
  const match = dart.match(new RegExp(`const ${name} = r'''([\\s\\S]*?)''';`));
  assert.ok(match, `${name} is a raw string in computer_surface.dart`);
  return match[1];
}

/// A page where the viewer installs `window.computer` and announces it with
/// `computerReady` only when [ready] is called, as the bundled viewer does.
function page() {
  const listeners = [];
  const calls = [];
  const context = vm.createContext({
    addEventListener(type, listener, options) { listeners.push({type, listener, once: options?.once}); },
  });
  context.window = context;
  return {
    calls,
    // As the app evaluates them: the script applied to its argument as JSON.
    run(name, value) { vm.runInContext(`(${script(name)})(${JSON.stringify(value)})`, context); },
    ready() {
      context.computer = {
        start: config => calls.push(['start', config.visible]),
        visibility: visible => calls.push(['visibility', visible]),
      };
      for (const {type, listener} of listeners.splice(0)) if (type === 'computerReady') listener();
    },
  };
}

test('a page hidden before its viewer is ready starts hidden', () => {
  const view = page();
  view.run('computerViewerStartScript', {surface: 'browser', visible: true});
  view.run('computerViewerVisibilityScript', false);
  view.ready();
  assert.deepEqual(view.calls, [['start', false]]);
});

test('a page shown again before its viewer is ready starts shown', () => {
  const view = page();
  view.run('computerViewerStartScript', {surface: 'browser', visible: false});
  view.run('computerViewerVisibilityScript', true);
  view.ready();
  assert.deepEqual(view.calls, [['start', true]]);
});

test('a ready viewer starts at once, and takes later visibility itself', () => {
  const view = page();
  view.ready();
  view.run('computerViewerStartScript', {surface: 'desktop', visible: true});
  view.run('computerViewerVisibilityScript', false);
  assert.deepEqual(view.calls, [['start', true], ['visibility', false]]);
});
