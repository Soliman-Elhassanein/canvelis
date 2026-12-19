import 'dart:async';

import 'package:canvelis/canvas/app/autosave.dart';
import 'package:canvelis/canvas/app/ports.dart';

/// A [CanvasStore] without files: it counts saves, and a test can make them fail or wait.
class MemoryStore implements CanvasStore {
  /// Called as each save starts.
  void Function()? onSave;

  /// Saves that ran to the end without failing.
  int saved = 0;

  /// While set, each save throws it.
  Object? failure;

  /// While set, the next save waits for it to complete before it ends.
  Completer<void>? gate;

  @override
  Future<void> save() async {
    onSave?.call();
    final pending = gate;
    if (pending != null) {
      gate = null;
      await pending.future;
    }
    final error = failure;
    if (error != null) throw error;
    saved++;
  }
}

/// [Autosave] over a [MemoryStore] that notes each edit mark, flush and save as `autosave.edited`,
/// `autosave.flush` and `autosave.save`, the spelling the recorded sequences use.
class NotedAutosave extends Autosave {
  NotedAutosave(void Function(String line) note, {MemoryStore? store, void Function(Object error)? onFailure})
    : this._(note, store ?? MemoryStore(), onFailure);

  NotedAutosave._(this.note, this.store, void Function(Object error)? onFailure) : super(store, onFailure: onFailure) {
    store.onSave = () => note('autosave.save');
  }

  final void Function(String line) note;
  final MemoryStore store;

  @override
  void edited() {
    note('autosave.edited');
    super.edited();
  }

  @override
  Future<void> flush() {
    note('autosave.flush');
    return super.flush();
  }
}
