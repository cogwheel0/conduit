import 'package:collection/collection.dart';
import 'package:conduit_core/features/notifications/models/notification_target.dart';
import 'package:conduit_core/utils/http_endpoint.dart';

enum WebhookUrlIssue { urlRequired, urlInvalid }

WebhookUrlIssue? webhookUrlIssue(String value, {required bool creating}) {
  final url = value.trim();
  if (url.isEmpty) return creating ? WebhookUrlIssue.urlRequired : null;
  // Open WebUI uses this marker for a masked URL, never a replacement.
  if (url.contains('...') || !isHttpEndpoint(url)) {
    return WebhookUrlIssue.urlInvalid;
  }
  return null;
}

/// A nonempty catalog is authoritative. If the catalog failed to load,
/// existing subscriptions remain visible and can still be switched off.
List<NotificationEvent> webhookEventChoices(
  NotificationTarget? target,
  List<NotificationEvent> catalog,
) {
  final seen = <String>{};
  return [
    if (catalog.isEmpty)
      for (final id in target?.events ?? const <String>[])
        if (id.isNotEmpty && seen.add(id))
          NotificationEvent(event: id, label: id),
    for (final item in catalog)
      if (item.event.isNotEmpty && seen.add(item.event)) item,
  ];
}

/// A null field leaves the stored value alone. An empty event list explicitly
/// unsubscribes from everything.
typedef WebhookChanges = ({
  String? url,
  bool? enabled,
  String? delivery,
  List<String>? events,
});

final class WebhookDraft {
  WebhookDraft.from(NotificationTarget? target)
    : enabled = target?.enabled ?? true,
      delivery = target?.delivery ?? NotificationTarget.deliveryAway,
      events = {...?target?.events};

  String url = '';
  String name = '';
  bool enabled;
  String delivery;
  final Set<String> events;

  bool differsFrom(NotificationTarget? target) =>
      url.trim().isNotEmpty ||
      name.trim().isNotEmpty ||
      enabled != (target?.enabled ?? true) ||
      delivery != (target?.delivery ?? NotificationTarget.deliveryAway) ||
      !const SetEquality<String>().equals(events, {...?target?.events});

  void selectDelivery(String value) {
    if (value == NotificationTarget.deliveryAway ||
        value == NotificationTarget.deliveryAlways) {
      delivery = value;
    }
  }

  void selectEvent(
    String id,
    bool selected,
    NotificationTarget? target,
    List<NotificationEvent> catalog,
  ) {
    if (!webhookEventChoices(target, catalog).any((e) => e.event == id)) return;
    selected ? events.add(id) : events.remove(id);
  }

  WebhookChanges changes(
    NotificationTarget? target,
    List<NotificationEvent> catalog,
  ) {
    final selected = [
      for (final item in webhookEventChoices(target, catalog))
        if (events.contains(item.event)) item.event,
    ];
    // Even an unrelated edit must remove retired subscriptions: the server
    // validates the entire stored list on every update.
    final unchanged =
        target != null &&
        const SetEquality<String>().equals(
          selected.toSet(),
          target.events.toSet(),
        );
    return (
      url: url.trim().isEmpty ? null : url.trim(),
      enabled: enabled == target?.enabled ? null : enabled,
      delivery: delivery == target?.delivery ? null : delivery,
      events: unchanged ? null : selected,
    );
  }
}
