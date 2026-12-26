/// The writes to an unbuffered response that wait for its finalizers.
extension QueuedWrites on List<List<int>> {
  /// The number of bytes in them.
  int get byteLength => fold(0, (length, data) => length + data.length);

  /// Drops all but the first [keep] bytes, and returns how many of [keep] are
  /// left, for what was written after them.
  int discardAfter(int keep) {
    RangeError.checkNotNegative(keep, 'keep');
    for (var i = 0; i < length; i++) {
      var data = this[i];
      if (data.length > keep) {
        replaceRange(i, length, [if (keep > 0) data.sublist(0, keep)]);
        return 0;
      }
      keep -= data.length;
    }
    return keep;
  }
}

/// A stream that was to be sent, but whose response was dropped.
extension DroppedStream on Stream<List<int>> {
  /// Ends it, without reading it.
  void drop() => listen(null, onError: (_) {}).cancel().ignore();
}
