import 'model.dart';

/// Reviewer mode's list.
const List<Model> demoModels = [
  Model(
    id: 'demo/gemma-2-mini',
    name: 'Gemma 2 Mini (Demo)',
    description: 'Demo model for reviewer mode',
    isMultimodal: true,
    supportsStreaming: true,
    supportedParameters: ['max_tokens', 'stream'],
  ),
  Model(
    id: 'demo/llama-3-8b',
    name: 'Llama 3 8B (Demo)',
    description: 'Fast text model for demo',
    isMultimodal: false,
    supportsStreaming: true,
    supportedParameters: ['max_tokens', 'stream'],
  ),
];

bool isDemoModel(String? id) => demoModels.any((model) => model.id == id);
