import 'package:test/test.dart';

import 'detach_test.dart' as detach;
import 'discard_unsent_test.dart' as discard_unsent;
import 'embed_shelf_test.dart' as embed_shelf;
import 'hijack_test.dart' as hijack;
import 'shelf_request_test.dart' as shelf_request;

void main() {
  group('detach', detach.main);
  group('discard_unsent', discard_unsent.main);
  group('embed_shelf', embed_shelf.main);
  group('hijack', hijack.main);
  group('shelf_request', shelf_request.main);
}
