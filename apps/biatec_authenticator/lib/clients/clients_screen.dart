import 'package:material_ui/material_ui.dart';

import '../links/link_entry.dart';
import '../security/settings_client.dart';
import '../security/settings_controller.dart';
import '../l10n/formats.dart';
import '../security/settings_frame.dart';
import '../theme.dart';
import 'client_detail_screen.dart';
import 'service_identity.dart';
import 'trust_strings.dart';
import 'trust_widgets.dart';

/// Settings, Security, Linked services: every service the user linked to this authenticator, each drawn by the one identity widget (its proven domain, or "Unproven application" and the fingerprint,
/// and the user's own label), with the date it was linked. A tap opens its detail. Nothing here is a name the operator or the service asserted.
class ClientsScreen extends StatelessWidget {
  const ClientsScreen({super.key, required this.services, this.controller});

  final SettingsServices services;

  /// Shared with the other settings screens (see [SettingsFrame.controller]).
  final SettingsController? controller;

  @override
  Widget build(BuildContext context) {
    final s = TrustStrings.of(Localizations.maybeLocaleOf(context));
    return SettingsFrame(
      title: s.t('linkedServicesTitle'),
      services: services,
      controller: controller,
      builder: (context, c) {
        // Only a service the user linked is a linked service. One that holds just a setting (a label, a threshold) is not listed; a running pause on it is, below, so it can still be lifted.
        final clients = [for (final x in c.settings!.clients) if (x.linked) x];
        final paused = [
          for (final x in c.settings!.clients)
            if (!x.linked && x.pauses.isNotEmpty) x
        ];
        return [
          ...inactiveBanner(c),
          // Protocol 1.2: a service is linked by scanning the QR code it shows (off against a Biatec OIDC without the relying-party protocol).
          if (services.links != null)
            LinkEntry(
                services: services.links!,
                onLinked: () => c.load(quiet: true)),
          if (clients.isEmpty)
            Padding(
              key: const Key('no-clients'),
              padding: const EdgeInsets.all(AppSpacing.l),
              child: Column(children: [
                const ExcludeSemantics(child: Icon(Icons.link_off, size: 48)),
                const SizedBox(height: AppSpacing.m),
                Text(s.t('noLinkedServices'), textAlign: TextAlign.center),
              ]),
            )
          else
            for (final client in clients)
              Padding(
                padding: const EdgeInsets.symmetric(
                    horizontal: AppSpacing.m, vertical: AppSpacing.s),
                child: _ServiceCard(
                    client: client,
                    onOpen: () => Navigator.of(context).push(
                        ClientDetailScreen.route(services, c, client.clientId))),
              ),
          if (paused.isNotEmpty) ...[
            Padding(
              padding: const EdgeInsets.fromLTRB(
                  AppSpacing.m, AppSpacing.l, AppSpacing.m, AppSpacing.xs),
              child: Semantics(
                  header: true,
                  child: Text(s.t('pausesTitle'),
                      style: Theme.of(context).textTheme.titleSmall)),
            ),
            for (final client in paused)
              Padding(
                key: Key('unlinked-paused-${client.clientId}'),
                padding: const EdgeInsets.symmetric(
                    horizontal: AppSpacing.m, vertical: AppSpacing.s),
                child: Card(
                  child: Padding(
                    padding: const EdgeInsets.all(AppSpacing.m),
                    child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          ServiceIdentity.setting(client, compact: true),
                          for (final pause in client.pauses) ...[
                            const SizedBox(height: AppSpacing.s),
                            Text(s.t('pausedOrigin', {
                              'origin': pause.origin,
                              'when': whenText(pause.pausedUntil,
                                  Localizations.maybeLocaleOf(context))
                            })),
                            const SizedBox(height: AppSpacing.xs),
                            FilledButton(
                              key: Key('lift-${client.clientId}-${pause.origin}'),
                              onPressed: !c.busy && c.deviceActive
                                  ? () => liftPause(
                                      context, c, client.clientId, pause)
                                  : null,
                              child: Text(s.t('liftPause')),
                            ),
                          ],
                        ]),
                  ),
                ),
              ),
          ],
        ];
      },
    );
  }
}

class _ServiceCard extends StatelessWidget {
  const _ServiceCard({required this.client, required this.onOpen});

  final ClientSetting client;
  final VoidCallback onOpen;

  @override
  Widget build(BuildContext context) {
    final s = TrustStrings.of(Localizations.maybeLocaleOf(context));
    final theme = Theme.of(context);
    final linked = client.linkedAt;
    final paused = client.pausedUntil != null;
    return Card(
      key: Key('client-${client.clientId}'),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        key: Key('open-${client.clientId}'),
        onTap: onOpen,
        child: Padding(
          padding: const EdgeInsets.all(AppSpacing.m),
          child: Row(children: [
            Expanded(
              child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    ServiceIdentity.setting(client, compact: true),
                    const SizedBox(height: AppSpacing.xs),
                    Text(
                        linked == null
                            ? s.t('notLinkedDate')
                            : s.t('linkedOn', {'when': whenText(linked,
                                Localizations.maybeLocaleOf(context))}),
                        key: Key('linked-${client.clientId}'),
                        style: theme.textTheme.bodySmall?.copyWith(
                            color: theme.colorScheme.onSurfaceVariant)),
                    if (paused || client.alwaysAsk)
                      Padding(
                        padding: const EdgeInsets.only(top: AppSpacing.xs),
                        child: Text(
                            [
                              if (paused) s.t('pausedShort'),
                              if (client.alwaysAsk) s.t('alwaysAskShort'),
                            ].join(' · '),
                            style: theme.textTheme.bodySmall),
                      ),
                  ]),
            ),
            const Icon(Icons.chevron_right),
          ]),
        ),
      ),
    );
  }
}
