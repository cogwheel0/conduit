import 'dart:convert';

import 'package:conduit_core/features/visualizations/visualization_frame.dart';
import 'package:test/test.dart';

import '../../support/composed_page.dart';
import '../../support/run_node.dart';

/// The page's own script in node, with the real Chart.js and as little of a page
/// as it needs. What a model's script would do then follows in [script], which
/// gives its result as `result`.
Object? _inThePage(String script) {
  final page = visualizationHostPage(
    title: 'Tides',
    bridge: 'toHost',
    deliverName: 'deliver',
  );
  final runtime = ComposedPage(page).frame
      .split('<script nonce="conduit">')
      .last
      .split('</script>')
      .first;
  return runNode('''
const vm = require('vm');
const chart = require('fs').readFileSync('../../assets/chartjs.min.js', 'utf8');
const colors = {};
const nothing = {querySelectorAll: () => [], childNodes: []};
const context = vm.createContext({
  console, failed: [], hears: {},
  addEventListener: (type, run) => { context.hears[type] = run; },
  removeEventListener() {}, dispatchEvent() {},
  requestAnimationFrame() {}, cancelAnimationFrame() {},
  setTimeout, clearTimeout, navigator: {},
  CustomEvent: class {},
  ResizeObserver: class { observe() {} },
  DOMParser: class {
    parseFromString() { return {...nothing, head: nothing, body: {innerHTML: ''}}; }
  },
  DOMPurify: {sanitize: () => nothing},
  getComputedStyle: () => ({getPropertyValue: (name) => colors[name]}),
  OffscreenCanvas: class {
    constructor() { this.width = 300; this.height = 200; }
    getContext() {
      return this.context ??= new Proxy({canvas: this}, {
        get: (own, name) => name in own ? own[name]
          : name === 'measureText' ? () => ({width: 5}) : () => {},
      });
    }
  },
  document: {
    addEventListener() {},
    getElementById: () => nothing,
    createElement: () => ({}),
    head: {append: (script) => vm.runInContext(script.textContent, context)},
    documentElement: {
      dataset: {},
      style: {setProperty: (name, value) => { colors[name] = value; }},
    },
  },
});
context.window = context;
context.parent = {postMessage() {}};
vm.runInContext(${jsonEncode(runtime)}, context);
const port = {postMessage: (said) => { if (said.type === 'error') throw new Error(said.message); }};
context.hears.message({source: context.parent, data: {type: 'visualization:connect'}, ports: [port]});
context.theme = (theme, border) => port.onmessage({data: {
  type: 'context', context: {theme}, colors: {border, muted: '#777777'},
}});
port.onmessage({data: {type: 'init', purifierSource: '', context: {theme: 'light'},
  colors: {border: '#dddddd', muted: '#777777'}}});
port.onmessage({data: {type: 'finalize', html: '', chartSource: chart}});
vm.runInContext(${jsonEncode('''
const draw = (type, datasets, options = {}) => new Chart(new OffscreenCanvas(), {
  type, options: {animation: false, responsive: false, ...options},
  data: {labels: ['Mon', 'Tue'], datasets: datasets.map((set) => ({data: [1, 2], ...set}))},
});
// What is drawn of each dataset: its first and second element's fill and line.
const drawn = (chart) => chart.data.datasets.map((_, index) =>
  chart.getDatasetMeta(index).data.map(({options}) => [options.backgroundColor, options.borderColor]));
let result;
$script
console.log(JSON.stringify(result));
''')}, context);
''');
}

void main() {
  const blue = ['rgba(54, 162, 235, 0.5)', 'rgba(54, 162, 235, 1)'];
  const red = ['rgba(255, 99, 132, 0.5)', 'rgba(255, 99, 132, 1)'];

  test(
    'datasets without a colour get one each, also beside one with its own',
    () {
      final drawn = _inThePage('''
result = [
  drawn(draw('bar', [{}, {}])),
  drawn(draw('line', [{}, {borderColor: 'teal', backgroundColor: 'navy'}])),
  drawn(draw('pie', [{}])).map((slices) => slices.map(([fill]) => fill)),
];
''');
      if (drawn == null) return;
      expect(drawn, [
        [
          [blue, blue],
          [red, red],
        ],
        [
          [blue, blue],
          [
            ['navy', 'teal'],
            ['navy', 'teal'],
          ],
        ],
        [
          ['rgba(54, 162, 235, 1)', 'rgba(255, 99, 132, 1)'],
        ],
      ]);
    },
  );

  test('a colour the chart gives in another place wins', () {
    final fills = _inThePage('''
const fill = (chart) => drawn(chart)[0][0][0];
result = [
  fill(draw('bar', [{}], {backgroundColor: 'teal'})),
  fill(draw('bar', [{}], {elements: {bar: {backgroundColor: 'teal'}}})),
  fill(draw('bar', [{}], {datasets: {bar: {backgroundColor: 'teal'}}})),
];
Chart.defaults.elements.bar.backgroundColor = 'teal';
result.push(fill(draw('bar', [{}])));
''');
    if (fills == null) return;
    expect(fills, everyElement('teal'));
  });

  // The fill and the line of a bar whose data names no colour.
  for (final (given, light, dark) in [
    ('Chart.defaults.borderColor', ['#dddddd', 'teal'], ['#333333', 'teal']),
    (
      'Chart.defaults.elements.bar.borderColor',
      ['#dddddd', 'teal'],
      ['#333333', 'teal'],
    ),
    (
      'Chart.defaults.datasets.bar.backgroundColor',
      ['teal', '#dddddd'],
      ['teal', '#333333'],
    ),
  ]) {
    test('a colour in $given wins, in either theme', () {
      final bars = _inThePage('''
$given = 'teal';
const chart = draw('bar', [{}]);
result = [drawn(chart)[0][0]];
theme('dark', '#333333');
result.push(drawn(chart)[0][0]);
''');
      if (bars == null) return;
      expect(bars, [light, dark]);
    });
  }

  test('a fill or a grid left to the defaults follows the theme', () {
    final colors = _inThePage('''
const chart = draw('bar', [{borderColor: 'teal'}]);
const now = () => [drawn(chart)[0][0], chart.scales.x.options.grid.setContext(
  {chart, scale: chart.scales.x, type: 'tick', index: 0}).color];
result = [now()];
theme('dark', '#333333');
result.push(now());
''');
    if (colors == null) return;
    expect(colors, [
      for (final border in ['#dddddd', '#333333'])
        [
          [border, 'teal'],
          border,
        ],
    ]);
  });
}
