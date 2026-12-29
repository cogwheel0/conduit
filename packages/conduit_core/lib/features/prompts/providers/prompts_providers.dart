import 'package:riverpod_annotation/riverpod_annotation.dart';

import 'package:conduit_core/providers/held_for_account.dart';
import 'package:conduit_core/models/prompt.dart';
import 'package:conduit_core/services/prompts_service.dart';

part 'prompts_providers.g.dart';

@Riverpod(keepAlive: true)
class PromptsList extends _$PromptsList with HeldForAccount<List<Prompt>> {
  @override
  Future<List<Prompt>> build() async {
    startForAccount();
    final promptsService = ref.watch(promptsServiceProvider);
    if (promptsService == null) return const <Prompt>[];
    return promptsService.getPrompts();
  }
}

@Riverpod(keepAlive: true)
class ActivePromptCommand extends _$ActivePromptCommand {
  @override
  String? build() => null;

  void set(String? command) => state = command;
}
