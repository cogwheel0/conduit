import 'package:conduit_core/services/api_service.dart';

/// Its server can't be asked for a note: what is added to one goes into the copy here.
mixin NoteNotRead on ApiService {
  @override
  Future<Map<String, dynamic>> getNoteById(String id) async =>
      throw StateError('not read here');
}
