import 'dart:async';

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:material_ui/material_ui.dart';
import 'package:flutter/semantics.dart';

import '../security/settings_frame.dart' show confirmSheet;
import '../theme.dart';
import '../totp/core/otp_account.dart';
import '../totp/core/otp_generator.dart';
import '../totp/vault/vault_key_store.dart';
import '../ui/ui.dart';
import 'add/add_account_screen.dart';
import 'backup_screen.dart';
import 'add/qr_scan_screen.dart';
import 'code_ticker.dart';
import 'codes_controller.dart';
import 'codes_services.dart';
import 'codes_texts.dart';
import 'widgets/code_tile.dart';

/// The Codes tab: the two-factor accounts with their current codes.
///
/// The secrets are held in memory only while this screen exists, and only while the app is unlocked: locking wipes them, also while this screen waits under the lock (see `LockCover`); the countdowns run on one ticker that stops when the tab is hidden, the app is in the background or the screen is gone.
class CodesScreen extends StatefulWidget {
  const CodesScreen({
    super.key,
    required this.services,
    this.active,
    this.foreground,
    this.scanner = QrScanScreen.cameraScanner,
  });

  final CodesServices services;

  /// Whether the Codes tab is the one showing; the ticker runs only then. Always on when null.
  final ValueListenable<bool>? active;

  /// False while the app is in the background.
  final ValueListenable<bool>? foreground;
  final QrScannerBuilder scanner;

  @override
  State<CodesScreen> createState() => _CodesScreenState();
}

class _CodesScreenState extends State<CodesScreen> {
  late final CodesController _controller = CodesController(widget.services);
  late final CodeTicker _ticker = CodeTicker(clock: widget.services.clock);
  final Map<String, DateTime> _revealed = {};
  late final VoidCallback _removeHook;
  final _search = TextEditingController();
  bool _searching = false;
  String? _lastAnnounced;

  static const revealFor = Duration(seconds: 10);

  CodesTexts get _t => CodesTexts.from(context);

  @override
  void initState() {
    super.initState();
    _controller.addListener(_sync);
    // Codes that were uncovered by a tap are covered again after a lock.
    _removeHook = widget.services.lock.addLockListener(_revealed.clear);
    widget.active?.addListener(_sync);
    widget.foreground?.addListener(_sync);
    _ticker.addListener(_onTick);
    _controller.load();
  }

  @override
  void dispose() {
    _removeHook();
    widget.active?.removeListener(_sync);
    widget.foreground?.removeListener(_sync);
    _controller.removeListener(_sync);
    _ticker.removeListener(_onTick);
    _ticker.dispose();
    _controller.dispose();
    _search.dispose();
    super.dispose();
  }

  bool get _shouldTick =>
      (widget.active?.value ?? true) &&
      (widget.foreground?.value ?? true) &&
      _controller.phase == CodesPhase.ready &&
      _controller.entries.isNotEmpty;

  void _sync() {
    if (_shouldTick) {
      _ticker.start();
    } else {
      _ticker.stop();
    }
  }

  void _onTick() {
    _controller.noteShownAt(_ticker.value);
    _announce(_ticker.value);
  }

  /// Says "codes renew in 10 seconds", "in 5 seconds" and "renewed" to a screen reader, once each, and not every second.
  void _announce(DateTime now) {
    if (!mounted || !MediaQuery.accessibleNavigationOf(context)) return;
    String? text;
    for (final e in _controller.entries) {
      if (e.account.type != OtpType.totp) continue;
      final left = OtpGenerator.secondsLeft(e.account, now);
      if (left == 10) text = _t.text('renewIn10');
      if (left == 5) text = _t.text('renewIn5');
      if (left == e.account.period) text ??= _t.text('renewed');
    }
    if (text == null) return;
    final id = '$text ${now.millisecondsSinceEpoch ~/ 1000}';
    if (id == _lastAnnounced) return;
    _lastAnnounced = id;
    SemanticsService.sendAnnouncement(
        View.of(context), text, Directionality.of(context));
  }

  bool _hidden(CodeEntry e, DateTime now) {
    if (!_controller.tapToReveal) return false;
    final until = _revealed[e.info.id];
    return until == null || !now.isBefore(until);
  }

  Future<void> _tap(CodeEntry e) async {
    final now = _ticker.value;
    if (_hidden(e, now)) {
      setState(() => _revealed[e.info.id] = now.add(revealFor));
      return;
    }
    final code = OtpGenerator.code(e.account, now);
    await widget.services.clipboard.copy(code);
    if (!mounted) return;
    unawaited(Haptics.instance.copy(context));
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(_t.text('copied'))));
  }

  Future<void> _add([AddMethod? start]) async {
    await Navigator.of(context).push<bool>(MaterialPageRoute(
        builder: (_) => AddAccountScreen(
            controller: _controller, scanner: widget.scanner, start: start)));
    _sync();
  }

  Future<void> _action(CodeEntry e, TileAction action) async {
    final all = _controller.entries;
    final index = all.indexOf(e);
    try {
      await _run(e, action, index);
    } on Object {
      if (!mounted) return;
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(_t.text('changeNotSaved'))));
    }
  }

  Future<void> _run(CodeEntry e, TileAction action, int index) async {
    switch (action) {
      case TileAction.rename:
        await _rename(e);
      case TileAction.delete:
        await _delete(e);
      case TileAction.moveUp:
        await _controller.reorder(index, index - 1);
      case TileAction.moveDown:
        await _controller.reorder(index, index + 1);
    }
  }

  Future<void> _delete(CodeEntry e) async {
    final name = e.info.issuer.isEmpty
        ? e.info.label
        : '${e.info.issuer}, ${e.info.label}';
    final yes = await confirmSheet(
      context,
      title: _t.text('deleteTitle'),
      message: _t.text('deleteMessage', {'name': name}),
      warning: _t.text('deleteWarning'),
      confirmLabel: _t.text('delete'),
      cancelLabel: _t.text('keep'),
      confirmKey: const Key('confirm-delete'),
      cancelKey: const Key('keep-account'),
      biometric: true,
      icon: Icons.delete_outline,
    );
    if (!yes || !mounted) return;
    final done = await _controller.delete(e.info.id);
    if (!mounted || done) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(_t.text('deleteAuthFailed'))));
  }

  /// The way on from damaged accounts for a user who has no backup.
  Future<void> _goOnWithoutDamaged() async {
    final yes = await confirmSheet(
      context,
      title: _t.text('goOnTitle'),
      message: _t.text('goOnMessage'),
      warning: _t.text('goOnWarning'),
      confirmLabel: _t.text('goOn'),
      cancelLabel: _t.text('cancel'),
      confirmKey: const Key('confirm-go-on'),
      cancelKey: const Key('keep-damaged'),
      biometric: true,
      icon: Icons.warning_amber,
    );
    if (!yes || !mounted) return;
    String? problem;
    try {
      if (!await _controller.goOnWithoutDamaged()) {
        problem = 'authFailedTryAgain';
      }
    } on VaultAuthFailed {
      problem = 'authFailedTryAgain';
    } on VaultNotOpening {
      problem = 'notOpening';
    } on Object {
      problem = 'changeNotSaved';
    }
    if (problem == null || !mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(_t.text(problem))));
  }

  Future<void> _rename(CodeEntry e) async {
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (_) => _RenameSheet(entry: e, controller: _controller),
    );
  }

  @override
  Widget build(BuildContext context) {
    final t = _t;
    return Scaffold(
      appBar: AppBar(
        title: _searching
            ? TextField(
                key: const Key('search-field'),
                controller: _search,
                autofocus: true,
                decoration: InputDecoration(
                    hintText: t.text('searchHint'), border: InputBorder.none),
                onChanged: (v) => _controller.query = v,
              )
            : Text(t.text('codesTitle')),
        actions: [
          IconButton(
            key: const Key('search'),
            tooltip: t.text(_searching ? 'closeSearch' : 'search'),
            constraints: const BoxConstraints(
                minWidth: kMinTapTarget, minHeight: kMinTapTarget),
            icon: Icon(_searching ? Icons.close : Icons.search),
            onPressed: () => setState(() {
              _searching = !_searching;
              if (!_searching) {
                _search.clear();
                _controller.query = '';
              }
            }),
          ),
          IconButton(
            key: const Key('backup'),
            tooltip: t.text('backupAndRestore'),
            constraints: const BoxConstraints(
                minWidth: kMinTapTarget, minHeight: kMinTapTarget),
            icon: const Icon(Icons.save_alt),
            onPressed: () => Navigator.of(context).push(MaterialPageRoute<void>(
                builder: (_) => BackupScreen(
                    service: widget.services.backup, controller: _controller))),
          ),
          ListenableBuilder(
            listenable: _controller,
            builder: (context, _) => IconButton(
              key: const Key('tap-to-reveal'),
              tooltip: t.text(
                  _controller.tapToReveal ? 'showWithoutTap' : 'hideUntilTap'),
              constraints: const BoxConstraints(
                  minWidth: kMinTapTarget, minHeight: kMinTapTarget),
              icon: Icon(_controller.tapToReveal
                  ? Icons.visibility_off
                  : Icons.visibility),
              onPressed: () =>
                  _controller.setTapToReveal(!_controller.tapToReveal),
            ),
          ),
        ],
      ),
      floatingActionButton: ListenableBuilder(
        listenable: _controller,
        builder: (context, _) => _controller.phase == CodesPhase.ready &&
                _controller.entries.isNotEmpty
            ? FloatingActionButton.extended(
                key: const Key('add-account'),
                onPressed: _add,
                icon: const Icon(Icons.add),
                label: Text(t.text('addAccount')),
              )
            : const SizedBox.shrink(),
      ),
      body: ListenableBuilder(
        listenable: Listenable.merge(
            [_controller, _ticker, widget.services.serverClock]),
        builder: (context, _) => _body(context),
      ),
    );
  }

  Widget _body(BuildContext context) {
    final t = _t;
    switch (_controller.phase) {
      case CodesPhase.loading:
        return const LoadingSkeleton(key: Key('codes-loading'));
      case CodesPhase.failed:
        return ErrorState(
          key: const Key('codes-failed'),
          title: t.text('openFailedTitle'),
          message: _controller.problem ?? t.text('tryAgain'),
          onRetry: _controller.load,
          retryLabel: t.text('retry'),
          actions: [
            if (_controller.damaged) ...[
              FilledButton.icon(
                key: const Key('damaged-restore'),
                onPressed: () => Navigator.of(context).push(
                    MaterialPageRoute<void>(
                        builder: (_) => ImportBackupScreen(
                            service: widget.services.backup,
                            controller: _controller))),
                icon: const Icon(Icons.download),
                label: Text(t.text('restoreTitle')),
              ),
              OutlinedButton.icon(
                key: const Key('damaged-go-on'),
                onPressed: _goOnWithoutDamaged,
                icon: const Icon(Icons.arrow_forward),
                label: Text(t.text('goOn')),
              ),
            ],
          ],
        );
      case CodesPhase.ready:
        break;
    }
    if (_controller.entries.isEmpty) return _empty();
    final now = _ticker.value;
    final plausible = !_controller.clockIsDoubted(now);
    final canConfirm = !plausible && _controller.canConfirmClock(now);
    final all = _controller.entries;
    final shown = _controller.visible
        .where((e) => plausible || e.account.type == OtpType.hotp)
        .toList();
    final searching = _controller.query.isNotEmpty;
    return Column(children: [
      if (!plausible)
        Padding(
          padding: const EdgeInsets.all(AppSpacing.s),
          child: StatusBanner(
            key: const Key('clock-reset'),
            severity: StatusSeverity.danger,
            title: t.text('clockResetTitle'),
            message: canConfirm
                ? '${t.text('clockResetMessage')} ${t.text('clockResetConfirm', {'now': _spokenTime(now)})}'
                : t.text('clockResetMessage'),
            actionLabel: canConfirm ? t.text('clockIsRight') : null,
            onAction: canConfirm ? _controller.confirmClock : null,
          ),
        )
      else if (widget.services.serverClock.isOff)
        Padding(
          padding: const EdgeInsets.all(AppSpacing.s),
          child: StatusBanner(
            key: const Key('clock-off'),
            severity: StatusSeverity.warning,
            title: t.text('clockOffTitle'),
            message: t.text('clockOffMessage', {'offBy': _offBy()}),
          ),
        ),
      Expanded(
        child: shown.isEmpty
            ? Center(
                child: Padding(
                  padding: const EdgeInsets.all(AppSpacing.l),
                  child: Text(
                      searching
                          ? t.text('noMatch', {'query': _controller.query})
                          : t.text('noCodes'),
                      key: const Key('no-match'),
                      textAlign: TextAlign.center),
                ),
              )
            : _list(shown, all, now, canReorder: !searching),
      ),
    ]);
  }

  String _spokenTime(DateTime now) {
    final l = MaterialLocalizations.of(context);
    final local = now.toLocal();
    return '${l.formatFullDate(local)}, ${l.formatTimeOfDay(TimeOfDay.fromDateTime(local), alwaysUse24HourFormat: MediaQuery.alwaysUse24HourFormatOf(context))}';
  }

  String _offBy() {
    final d = widget.services.serverClock.offset!;
    final secs = d.abs().inSeconds;
    final t = _t;
    final how = secs >= 120
        ? t.count('minutes', d.abs().inMinutes)
        : t.count('seconds', secs);
    return t.text(d.isNegative ? 'offAhead' : 'offBehind', {'how': how});
  }

  Widget _list(List<CodeEntry> shown, List<CodeEntry> all, DateTime now,
      {required bool canReorder}) {
    Widget tile(CodeEntry e, int position) {
      final index = all.indexOf(e);
      return CodeTile(
        key: ValueKey(e.info.id),
        entry: e,
        now: now,
        hidden: _hidden(e, now),
        onTap: () => _tap(e),
        onAction: (a) => _action(e, a),
        onNextCounter: () => _controller.nextCounter(e.info.id),
        canMoveUp: canReorder && index > 0,
        canMoveDown: canReorder && index < all.length - 1,
        dragHandle: canReorder && all.length > 1
            ? ReorderableDragStartListener(
                index: position,
                child: const SizedBox(
                  width: kMinTapTarget,
                  height: kMinTapTarget,
                  child: ExcludeSemantics(child: Icon(Icons.drag_handle)),
                ),
              )
            : null,
      );
    }

    const padding =
        EdgeInsets.fromLTRB(AppSpacing.s, AppSpacing.s, AppSpacing.s, 96);
    if (!canReorder) {
      return ListView.builder(
        padding: padding,
        itemCount: shown.length,
        itemBuilder: (_, i) => tile(shown[i], i),
      );
    }
    return ReorderableListView.builder(
      key: const Key('code-list'),
      padding: padding,
      buildDefaultDragHandles: false,
      itemCount: shown.length,
      onReorderItem: (from, to) => _controller.reorder(from, to),
      itemBuilder: (_, i) => tile(shown[i], i),
    );
  }

  Widget _empty() {
    final t = _t;
    return ScrollableCenter(
      key: const Key('codes-empty'),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const ExcludeSemantics(child: Icon(Icons.pin_outlined, size: 56)),
          const SizedBox(height: AppSpacing.m),
          Semantics(
            header: true,
            child: Text(t.text('emptyTitle'),
                textAlign: TextAlign.center,
                style: Theme.of(context).textTheme.titleLarge),
          ),
          const SizedBox(height: AppSpacing.s),
          Text(t.text('emptyText'), textAlign: TextAlign.center),
          const SizedBox(height: AppSpacing.l),
          FilledButton.icon(
            key: const Key('empty-scan'),
            onPressed: () => _add(AddMethod.scan),
            icon: const Icon(Icons.qr_code_scanner),
            label: Text(t.text('scanQr')),
          ),
          const SizedBox(height: AppSpacing.s),
          OutlinedButton.icon(
            key: const Key('empty-link'),
            onPressed: () => _add(AddMethod.link),
            icon: const Icon(Icons.link),
            label: Text(t.text('pasteLink')),
          ),
          const SizedBox(height: AppSpacing.s),
          OutlinedButton.icon(
            key: const Key('empty-key'),
            onPressed: () => _add(AddMethod.key),
            icon: const Icon(Icons.keyboard),
            label: Text(t.text('enterKey')),
          ),
        ],
      ),
    );
  }
}

class _RenameSheet extends StatefulWidget {
  const _RenameSheet({required this.entry, required this.controller});

  final CodeEntry entry;
  final CodesController controller;

  @override
  State<_RenameSheet> createState() => _RenameSheetState();
}

class _RenameSheetState extends State<_RenameSheet> {
  late final _issuer = TextEditingController(text: widget.entry.info.issuer);
  late final _label = TextEditingController(text: widget.entry.info.label);
  String? _problem;

  @override
  void dispose() {
    _issuer.dispose();
    _label.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    try {
      await widget.controller.rename(widget.entry.info.id,
          issuer: _issuer.text, label: _label.text);
      if (mounted) Navigator.of(context).pop();
    } on OtpAccountException catch (e) {
      setState(() => _problem = e.message as String);
    } on Object {
      setState(() => _problem = CodesTexts.from(context).text('renameFailed'));
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = CodesTexts.from(context);
    return SafeArea(
      child: SingleChildScrollView(
        padding: EdgeInsets.fromLTRB(AppSpacing.l, 0, AppSpacing.l,
            AppSpacing.l + MediaQuery.viewInsetsOf(context).bottom),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Semantics(
                header: true,
                child: Text(t.text('rename'),
                    style: Theme.of(context).textTheme.titleLarge)),
            const SizedBox(height: AppSpacing.m),
            TextField(
              key: const Key('rename-issuer'),
              controller: _issuer,
              decoration: InputDecoration(labelText: t.text('service')),
            ),
            const SizedBox(height: AppSpacing.m),
            TextField(
              key: const Key('rename-label'),
              controller: _label,
              decoration: InputDecoration(
                  labelText: t.text('accountName'), errorText: _problem),
            ),
            const SizedBox(height: AppSpacing.l),
            FilledButton(
                key: const Key('rename-save'),
                onPressed: _save,
                child: Text(t.text('save'))),
            const SizedBox(height: AppSpacing.s),
            OutlinedButton(
                key: const Key('rename-cancel'),
                onPressed: () => Navigator.of(context).pop(),
                child: Text(t.text('cancel'))),
          ],
        ),
      ),
    );
  }
}
