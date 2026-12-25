import 'package:material_ui/material_ui.dart';

/// Tells what lies in the tabs whether the soft keyboard is up. The shell's `Scaffold` has already made room for the keyboard, so inside it `MediaQuery.viewInsets` is zero, as it must be: a
/// screen that made room again would lose the height of the keyboard twice.
class KeyboardState extends InheritedWidget {
  const KeyboardState({super.key, required this.up, required super.child});

  final bool up;

  /// Whether the soft keyboard is up, inside the shell or outside it.
  static bool isUp(BuildContext context) =>
      (context.dependOnInheritedWidgetOfExactType<KeyboardState>()?.up ??
          false) ||
      MediaQuery.viewInsetsOf(context).bottom > 0;

  @override
  bool updateShouldNotify(KeyboardState old) => old.up != up;
}
