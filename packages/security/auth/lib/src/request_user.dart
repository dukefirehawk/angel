import 'package:angel3_framework/angel3_framework.dart';

/// The value registered for [req] as [type], as its user, if any: not a
/// singleton of the app's container, or of an app it is mounted on, as a `Map`
/// of settings, which is of every request.
(Object?,)? registeredFor(RequestContext req, Type type) {
  var container = req.container;
  if (container == null || !container.has(type)) return null;
  var value = container.make(type);
  for (var app = req.app; app != null; app = app.parent) {
    if (app.container.hasSingleton(type) &&
        identical(app.container.make(type), value)) {
      return null;
    }
  }
  return (value,);
}
