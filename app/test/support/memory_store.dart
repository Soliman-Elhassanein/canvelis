import 'dart:async';

import 'package:canvelis/canvas/app/autosave.dart';
import 'package:canvelis/canvas/app/ports.dart';

class MemoryStore implements CanvasStore {
  void Function()? onSave;

  int saved = 0;

  Object? failure;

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

class NotedAutosave extends Autosave {
  NotedAutosave(void Function(String line) note, {MemoryStore? store, void Function(Object error, StackTrace stack)? onFailure})
    : this._(note, store ?? MemoryStore(), onFailure);

  NotedAutosave._(this.note, this.store, void Function(Object error, StackTrace stack)? onFailure) : super(store, onFailure: onFailure) {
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
