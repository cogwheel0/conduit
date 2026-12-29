import 'package:conduit_protocol/conduit_protocol.dart';

final visualizationFixtures = <String, Object>{
  'toolCallWithVisualization': const ToolCallDto(
    id: 'call_v1',
    name: 'render_visualization',
    arguments: '{}',
    result: '{}',
    done: true,
    visualization: VisualizationDto(
      title: 'Tide heights',
      html: "<svg viewBox='0 0 10 10'><rect width='4' height='8'/></svg>",
      chartjs: true,
      state: VisualizationStateDto.accepted,
    ),
  ),
  'visualization': const VisualizationDto(
    title: 'Tide heights',
    html: "<p>High tide at 06:12</p><svg viewBox='0 0 10",
    showsToolRow: true,
  ),
  'visualizationPageQuery': const VisualizationPageQuery(title: 'Tide heights'),
  'visualizationPage': const VisualizationPage(
    html: '<!doctype html><iframe sandbox=allow-scripts></iframe>',
    frameScripts: '(() => {})();',
    contentRules: '[]',
    purifier: 'window.DOMPurify = {};',
  ),
  'visualizationLibraryQuery': const VisualizationLibraryQuery(
    library: 'chartjs',
  ),
  'visualizationLibrarySource': const VisualizationLibrarySource(
    source: 'window.Chart = {};',
  ),
};
