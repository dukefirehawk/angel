import 'package:test/test.dart';

import 'convert_request_test.dart' as convert_request;
import 'detach_test.dart' as detach;
import 'discard_unsent_test.dart' as discard_unsent;
import 'driver_test.dart' as driver;
import 'embed_shelf_test.dart' as embed_shelf;
import 'finalizers_test.dart' as finalizers;
import 'hijack_test.dart' as hijack;
import 'response_test.dart' as response;
import 'shelf_request_test.dart' as shelf_request;

void main() {
  group('convert_request', convert_request.main);
  group('detach', detach.main);
  group('discard_unsent', discard_unsent.main);
  group('driver', driver.main);
  group('embed_shelf', embed_shelf.main);
  group('finalizers', finalizers.main);
  group('hijack', hijack.main);
  group('response', response.main);
  group('shelf_request', shelf_request.main);
}
