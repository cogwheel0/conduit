import 'package:conduit_protocol/conduit_protocol.dart';

/// The list of saved artifacts, as `protocolFixtures` takes it.
const Map<String, Object> artifactFixtures = <String, Object>{
  'savedArtifact': SavedArtifactDto(
    id: '0b6f2c1e-6a53-4f0e-8f55-3c1f6f1f7f10',
    title: 'Tide table',
    updatedAtMs: 1798507867203,
    mine: true,
  ),
  'savedArtifactShared': SavedArtifactDto(
    id: '7d0c6c1a-20f4-4d0b-9a52-0c1b7f0f6a11',
    ownerName: 'Robin',
  ),
  'artifactListQuery': ArtifactListQuery(query: 'tide', shown: 'mine'),
  'artifactListMore': ArtifactListQuery(more: true),
  'artifactListRefresh': ArtifactListQuery(refresh: true),
  'artifactList': ArtifactList(
    query: 'tide',
    shown: 'mine',
    items: [
      SavedArtifactDto(
        id: '0b6f2c1e-6a53-4f0e-8f55-3c1f6f1f7f10',
        title: 'Tide table',
        mine: true,
      ),
    ],
    total: 61,
    hasMore: true,
  ),
  'artifactListRefused': ArtifactList(failure: 'offline'),
  'artifactRef': ArtifactRef(id: '0b6f2c1e-6a53-4f0e-8f55-3c1f6f1f7f10'),
  'hermesShown': HermesShownDto(
    target: 'https://tides.example.com/today',
    label: 'Tide table',
    place: HermesShownPlaceDto.web,
  ),
  'messageBlockHermesShown': MessageBlockDto(
    kind: MessageBlockKind.hermesShown,
    hermesShown: <HermesShownDto>[
      HermesShownDto(
        target: 'https://tides.example.com/today',
        label: 'Tide table',
        place: HermesShownPlaceDto.web,
      ),
      HermesShownDto(
        target: '/srv/demo/harbour.html',
        place: HermesShownPlaceDto.hermesComputer,
      ),
    ],
  ),
};
