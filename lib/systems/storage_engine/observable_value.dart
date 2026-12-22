// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

final class ObservableValue<T> {
  ObservableValue(this._value);

  T _value;
  final List<void Function()> _listeners = [];
  bool _disposed = false;

  T get value => _value;

  set value(T next) {
    if (_disposed || next == _value) return;
    _value = next;
    for (final listener in List<void Function()>.of(_listeners)) {
      listener();
    }
  }

  void addListener(void Function() listener) => _listeners.add(listener);

  void removeListener(void Function() listener) => _listeners.remove(listener);

  void dispose() {
    _listeners.clear();
    _disposed = true;
  }
}
