import 'dart:math' as math;

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';

import '../approvals/approval_services.dart';
import '../approvals/history_screen.dart';
import '../approvals/pending_screen.dart';
import '../channel/stay_connected.dart';
import '../codes/codes_screen.dart';
import '../codes/codes_services.dart';
import '../config.dart';
import '../devices/devices_screen.dart';
import '../links/link_screen.dart';
import '../lock/lock_controller.dart';
import '../privacy/phone_eraser.dart';
import '../push/device_event_controller.dart';
import '../settings/settings_screen.dart';
import '../security/settings_controller.dart';
import '../ui/ui.dart';
import '../update/update_guard.dart';
import 'shell_controller.dart';
import 'tab_reload.dart';
import '../l10n/common_texts.dart';

/// Width from which the bar moves to the side as a navigation rail (tablets, desktop).
const double kRailBreakpoint = 840;

/// Shortest window that still shows the rail (dp), at normal text size.
const double kRailMinHeight = 480;

/// Height the rail needs for its five labelled destinations at [textScale]; it does not scroll.
double railHeightNeeded(double textScale) =>
    math.max(kRailMinHeight, 5 * (48 + 20 * textScale) + 40);

/// The text size for the labels of the bottom bar: the user's, up to what fits. A label breaks inside a word when its [slot] is too narrow, so no label is larger than the longest one of [labels] can be on one line.
/// The full name in the user's own size is the tooltip (a long press).
double tabLabelScale(
    {required Iterable<String> labels,
    required TextStyle style,
    required TextScaler user,
    required double slot}) {
  final size = style.fontSize ?? 12;
  // The bar itself draws no label larger than this.
  final wanted = math.min(user.scale(size) / size, 1.3);
  var longest = 0.0;
  for (final label in labels) {
    final painter = TextPainter(
        text: TextSpan(text: label, style: style),
        textDirection: TextDirection.ltr,
        maxLines: 1)
      ..layout();
    longest = math.max(longest, painter.width);
    painter.dispose();
  }
  if (longest == 0) return wanted;
  // A hair less than the slot: widths do not scale exactly with the size.
  return math.min(wanted, (slot - 2) / longest).clamp(0.6, 1.3);
}

/// The signed-in app: five destinations in a bottom navigation bar (a rail on wide screens). Each destination keeps its own stack and scroll position while another is showing.
class AppShell extends StatefulWidget {
  const AppShell({
    super.key,
    required this.config,
    required this.approvals,
    required this.settings,
    required this.codes,
    required this.controller,
    this.push,
    this.stayConnected,
    this.banner,
  });

  final AppConfig config;
  final ApprovalServices approvals;
  final SettingsServices settings;
  final CodesServices codes;
  final ShellController controller;

  /// Null when the device channel is not wired (tests); the pending list then polls only.
  final DeviceEventController? push;

  /// The Android "Stay connected for approvals" setting, shown in Settings; null when not wired.
  final StayConnectedController? stayConnected;

  /// A notice shown above every tab (for example that the recovery code has not been saved), or null.
  final Widget? banner;

  @override
  State<AppShell> createState() => _AppShellState();
}

class _AppShellState extends State<AppShell> {
  /// Tabs are built the first time they are shown, so a tab nobody opened makes no requests.
  late final Set<AppTab> _visited = {
    // Approvals is always built: its first load decides whether the shell opens on it (ShellController.pendingLoaded).
    AppTab.approvals,
    widget.controller.selected
  };

  @override
  void initState() {
    super.initState();
    // The controller may have been told to start on another tab (see ShellController.reset for the rest).
    widget.controller.approvalsActive.value =
        widget.controller.selected == AppTab.approvals;
    widget.controller.sessionStarted();
    widget.controller.addListener(_onSelect);
    widget.controller.foreground.addListener(_onLock);
    _lock.addListener(_onLock);
    _onLock();
    // A link code another app opened this app with (`biatec-authenticator://link?...`) waits in the intake until the signed-in app can show the link screen for it.
    widget.settings.links?.intake.addListener(_onLinkCode);
    // Once the tab navigators exist, open a card a notification asked for.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      widget.controller.openQueued();
      _onLinkCode();
    });
  }

  LockController get _lock => widget.codes.lock;

  /// The user can see the tabs: the app is in front and unlocked. Nothing polls and nothing is announced otherwise.
  final ValueNotifier<bool> _inUse = ValueNotifier(true);
  DateTime? _lockedAt;

  /// Under the lock the shell stays as it is. What arrived meanwhile (a tapped notification, a deep link) opens after the unlock, and lists that waited for a while load again.
  void _onLock() {
    final c = widget.controller;
    final open = _lock.isUnlocked;
    final was = !c.locked;
    c.locked = !open;
    _inUse.value = open && c.foreground.value;
    if (was == open) return;
    if (!open) {
      _lockedAt = c.clock();
      return;
    }
    final at = _lockedAt;
    if (at != null) {
      final away = c.clock().difference(at);
      if (away.isNegative || away >= ShellController.reloadAfter) {
        c.reloads[c.selected]!.value++;
        c.requestsChanged.value++;
      }
    }
    // After this frame: the cover is gone then.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      c.openQueued();
      _onLinkCode();
    });
  }

  /// Opens the link screen for a waiting deep link, exactly as for a scanned code: it is parsed strictly and nothing is linked until the user types the code and presses Link.
  void _onLinkCode() {
    final links = widget.settings.links;
    if (links == null ||
        !mounted ||
        !_lock.isUnlocked ||
        !links.intake.hasPending) {
      return;
    }
    final raw = links.intake.take();
    if (raw == null) return;
    openLinkCode(context, links, raw,
        rootNavigator: true,
        onLinked: () => _settingsController?.load(quiet: true));
  }

  @override
  void didUpdateWidget(AppShell old) {
    super.didUpdateWidget(old);
    // The tabs are built once from these, so they are fixed for the life of the shell.
    assert(old.controller == widget.controller &&
        old.approvals == widget.approvals &&
        old.settings == widget.settings &&
        old.push == widget.push);
  }

  /// One for the Devices and Settings tabs and the Trusted clients screen inside Settings: they show the same data, which is then loaded once.
  SettingsController get _settings =>
      _settingsController ??= widget.settings.controller();
  SettingsController? _settingsController;

  @override
  void dispose() {
    widget.settings.links?.intake.removeListener(_onLinkCode);
    _settingsController?.dispose();
    widget.controller.removeListener(_onSelect);
    widget.controller.foreground.removeListener(_onLock);
    _lock.removeListener(_onLock);
    _inUse.dispose();
    // The next shell (after a sign-out and a new enrollment) starts on Codes, or Approvals if a request is waiting.
    widget.controller.reset();
    super.dispose();
  }

  AppTab? _shown;

  void _onSelect() {
    final tab = widget.controller.selected;
    // What a settings tab's last step said stays on that tab.
    if (tab != _shown) _settingsController?.clearStatus();
    _shown = tab;
    setState(() => _visited.add(tab));
  }

  /// Built once: the Privacy screen keeps the one it was opened with.
  late final PhoneEraser _eraser = PhoneEraser(
    lock: widget.codes.lock,
    vaultKeys: widget.codes.vault.keys,
    vaultStorage: widget.codes.vault.storage,
    vaultVersions: widget.codes.vault.versions,
    deviceKeys: widget.approvals.keys,
    enrollment: widget.approvals.enrollment,
    secure: const DeviceBoundSecureWipe(),
    backupFiles: widget.codes.files,
    // Also in a build without the setting: an older one may have left a choice.
    forgetStayConnected: widget.stayConnected?.forget ??
        const MethodChannelStayConnected().forget,
    clearNotifications: widget.push?.notifier.cancelAll,
    afterWipe: MinimumBuildMonitor.instance.persist,
  );

  Widget _root(AppTab tab) => switch (tab) {
        AppTab.codes => CodesScreen(
            services: widget.codes,
            active: widget.controller.codesActive,
            foreground: _inUse),
        AppTab.approvals => PendingScreen(
            services: widget.approvals,
            pushes: widget.push?.requestArrived,
            active: widget.controller.approvalsActive,
            foreground: _inUse,
            refreshOn: widget.controller.requestsChanged,
            onCount: widget.controller.pendingLoaded,
          ),
        AppTab.history => HistoryScreen(history: widget.approvals.history),
        AppTab.devices =>
          DevicesScreen(services: widget.settings, controller: _settings),
        AppTab.settings => SettingsScreen(
            services: widget.settings,
            config: widget.config,
            controller: _settings,
            stayConnected: widget.stayConnected,
            eraser: _eraser),
      };

  /// Back goes up inside the tab first, then to the first tab (Codes), and only then leaves the app.
  Future<void> _back() async {
    final c = widget.controller;
    final navigator = c.navigators[c.selected]?.currentState;
    if (navigator != null && await navigator.maybePop()) return;
    if (c.selected != AppTab.codes) {
      c.select(AppTab.codes);
      return;
    }
    await SystemNavigator.pop();
  }

  Widget _icon(AppTab tab, {required bool selected}) {
    final icon = selected ? tab.selectedIcon : tab.icon;
    if (tab != AppTab.approvals) return Icon(icon);
    return ValueListenableBuilder<int>(
      valueListenable: widget.controller.pendingCount,
      builder: (context, n, _) => Badge(
        label: Text('$n',
            semanticsLabel: CommonTexts.of(Localizations.maybeLocaleOf(context))
                .text('pendingCount', {'n': n})),
        isLabelVisible: n > 0,
        child: Icon(icon),
      ),
    );
  }

  /// A destination of the bar. The name on a long press is around it and not its own: its own would take the size of the label, and is there to be read in the user's.
  Widget _tabInBar(AppTab tab, String label, double labelScale) => Tooltip(
        message: label,
        // As the bar's own: above the bar, and the screen reader has the label.
        verticalOffset: 42,
        preferBelow: false,
        excludeFromSemantics: true,
        child: Builder(
          builder: (context) => MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(textScaler: TextScaler.linear(labelScale)),
            child: NavigationDestination(
              icon: _icon(tab, selected: false),
              selectedIcon: _icon(tab, selected: true),
              label: label,
              tooltip: '',
            ),
          ),
        ),
      );

  @override
  Widget build(BuildContext context) {
    final c = widget.controller;
    final size = MediaQuery.sizeOf(context);
    // A rail needs height for five labelled destinations; a phone on its side keeps the bar.
    final textScale = MediaQuery.textScalerOf(context).scale(1);
    final wide = size.width >= kRailBreakpoint &&
        size.height >= railHeightNeeded(textScale);
    // The soft keyboard needs the room, and the bar is no use while typing.
    final typing = MediaQuery.viewInsetsOf(context).bottom > 0;
    final index = c.selected.index;
    final tabs = IndexedStack(
      index: index,
      children: [
        for (final tab in AppTab.values)
          _visited.contains(tab)
              // Tabs that are not showing stop their animations and cannot be reached with the keyboard or switch access.
              ? TickerMode(
                  enabled: tab == c.selected,
                  child: ExcludeFocus(
                    excluding: tab != c.selected,
                    child: _TabNavigator(
                      key: ValueKey(tab),
                      navigatorKey: c.navigators[tab]!,
                      messengerKey: c.messengers[tab]!,
                      push: widget.push,
                      stack: switch (tab) {
                        AppTab.approvals => c.approvalsObserver,
                        AppTab.devices || AppTab.settings => _PageObserver(
                            () => _settingsController?.screenChanged()),
                        _ => null,
                      },
                      root: _root(tab),
                      reload: c.reloads[tab]!,
                      tab: tab,
                    ),
                  ),
                )
              : const SizedBox.shrink(),
      ],
    );
    // A build pointed at the mock Biatec OIDC says so on every screen.
    final header = [
      if (widget.config.isMock) MockNotice(config: widget.config),
      if (widget.banner != null) widget.banner!,
    ];
    // The same widgets with and without a header, so a banner that comes or goes does not rebuild the tabs.
    // From inside the Scaffold, which has taken the keyboard's height off the body: with the context out here, each screen in a tab would take it off again.
    final body = Builder(
      builder: (context) => KeyboardState(
        up: typing,
        child: Column(children: [
          if (header.isEmpty)
            const SizedBox.shrink()
          else
            SafeArea(bottom: false, child: Column(children: header)),
          Expanded(
              child: MediaQuery.removePadding(
                  context: context,
                  removeTop: header.isNotEmpty,
                  // A container of its own: the navigator of a tab hides from a screen reader what is painted before it, which is the header.
                  child: Semantics(container: true, child: tabs))),
        ]),
      ),
    );
    final locale = Localizations.maybeLocaleOf(context);
    final labelStyle = NavigationBarTheme.of(context)
        .labelTextStyle
        ?.resolve({WidgetState.selected});
    final padding = MediaQuery.paddingOf(context);
    final labelScale = tabLabelScale(
        labels: [for (final tab in AppTab.values) tab.labelIn(locale)],
        style: (Theme.of(context).textTheme.bodyMedium ?? const TextStyle())
            .merge(labelStyle ?? Theme.of(context).textTheme.labelMedium),
        user: MediaQuery.textScalerOf(context),
        slot: (size.width - padding.horizontal) / AppTab.values.length);
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _back();
      },
      child: Scaffold(
        body: wide
            ? Row(children: [
                // Keeps the first destination out from under a display cutout in landscape.
                SafeArea(
                  right: false,
                  child: NavigationRail(
                    selectedIndex: index,
                    onDestinationSelected: (i) => c.select(AppTab.values[i]),
                    destinations: [
                      for (final tab in AppTab.values)
                        NavigationRailDestination(
                          icon: _icon(tab, selected: false),
                          selectedIcon: _icon(tab, selected: true),
                          label: Text(tab
                              .labelIn(Localizations.maybeLocaleOf(context))),
                        ),
                    ],
                  ),
                ),
                const VerticalDivider(width: 1),
                Expanded(child: body),
              ])
            : body,
        bottomNavigationBar: wide || typing
            ? null
            : NavigationBar(
                // Labels grow with the text, so the bar does too.
                height: math.max(72, 56 + 18 * labelScale),
                selectedIndex: index,
                onDestinationSelected: (i) => c.select(AppTab.values[i]),
                destinations: [
                  for (final tab in AppTab.values)
                    _tabInBar(tab, tab.labelIn(locale), labelScale),
                ],
              ),
      ),
    );
  }
}

/// Tells when a tab shows another of its screens. A sheet or a dialog over a screen is not one.
class _PageObserver extends NavigatorObserver {
  _PageObserver(this.changed);

  final VoidCallback changed;

  void _page(Route<dynamic>? route, Route<dynamic>? other) {
    // The first screen of the tab is not a change.
    if (route is PageRoute && other != null) changed();
  }

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) =>
      _page(route, previousRoute);

  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) =>
      _page(route, previousRoute);
}

/// One tab's own navigator. Pushes inside the tab stay inside it, below the navigation bar.
class _TabNavigator extends StatefulWidget {
  const _TabNavigator({
    super.key,
    required this.navigatorKey,
    required this.messengerKey,
    required this.root,
    required this.tab,
    required this.reload,
    this.push,
    this.stack,
  });

  final GlobalKey<NavigatorState> navigatorKey;

  /// Notices of this tab are shown inside it.
  final GlobalKey<ScaffoldMessengerState> messengerKey;
  final Widget root;

  /// Changes when the tab is shown after a while away; the first screen reloads its data then (see [TabReload]).
  final ValueListenable<int> reload;
  final AppTab tab;
  final DeviceEventController? push;

  /// Follows this tab's stack: the first one given is kept.
  final NavigatorObserver? stack;

  @override
  State<_TabNavigator> createState() => _TabNavigatorState();
}

class _TabNavigatorState extends State<_TabNavigator> {
  /// Made once: a new observer on every rebuild would be detached and attached again, and miss what happened before.
  late final List<NavigatorObserver> _observers = [
    if (widget.stack != null) widget.stack!,
  ];

  @override
  Widget build(BuildContext context) {
    return TabReload(
      reload: widget.reload,
      child: ScaffoldMessenger(
        key: widget.messengerKey,
        child: Navigator(
          key: widget.navigatorKey,
          observers: _observers,
          onGenerateRoute: (settings) => MaterialPageRoute<void>(
            settings: RouteSettings(name: '/${widget.tab.name}'),
            builder: (_) => widget.root,
          ),
        ),
      ),
    );
  }
}
