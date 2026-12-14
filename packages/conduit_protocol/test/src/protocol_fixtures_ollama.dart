import 'package:conduit_protocol/conduit_protocol.dart';

final ollamaFixtures = <String, Object>{
  'ollamaModelRef': const OllamaModelRef(
    profileId: 'home',
    remoteModelId: 'llama3:8b',
  ),
  'ollamaModelStatus': const OllamaModelStatus(
    id: 'llama3.2:1b',
    name: 'llama3.2:1b',
    loaded: true,
    keepAlive: '30m',
    logo: 'meta',
  ),
  'ollamaModelList': const OllamaModelList(
    models: <OllamaModelStatus>[
      OllamaModelStatus(
        id: 'gpt-oss:120b',
        name: 'gpt-oss:120b',
        thinking: 'high',
      ),
    ],
    cloud: true,
  ),
  'ollamaModelAction': const OllamaModelAction(
    id: 'ollama',
    model: 'llama3.2:1b',
    value: '-1',
  ),
};
