import 'dart:convert';
import 'dart:io';

import 'package:conduit_core/models/model.dart';

final modelCatalog = jsonDecode(
  File('test/fixtures/model_catalog.json').readAsStringSync(),
) as Map<String, dynamic>;

final cachedCatalog = (modelCatalog['cached'] as List)
    .cast<Map<String, dynamic>>()
    .map(Model.fromJson)
    .toList();

List<Model> catalogRows(List<dynamic> ids) => [
  for (final id in ids.cast<String>()) Model(id: id, name: id),
];
