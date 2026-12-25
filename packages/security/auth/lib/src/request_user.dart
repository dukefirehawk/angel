import 'package:angel3_framework/angel3_framework.dart';

/// The value registered for [req] as [type], as its user, if any: not one of
/// the container of its app, or of an app it is mounted on, as a `Map` of
/// settings, which is of every request. A factory there does not run, and what
/// it made for [req] earlier, as a lazy singleton, does not count.
(Object?,)? registeredFor(RequestContext req, Type type) {
  var container = req.container;
  if (container == null || !container.has(type)) return null;
  for (var app = req.app; app != null; app = app.parent) {
    if (!container.hasBelow(app.container, type)) return null;
  }
  return (container.make(type),);
}
