import 'dart:async';

import 'exception.dart';
import 'reflector.dart';

class Container {
  final Reflector reflector;
  final Map<Type, dynamic> _singletons = {};
  final Map<Type, dynamic Function(Container)> _factories = {};
  // Types of the singletons here that a factory of registerLazySingleton made.
  final Set<Type> _madeTypes = {};
  // Types of the singletons here that registerSingleton may replace.
  final Set<Type> _overridableTypes = {};
  final Map<String, dynamic> _namedSingletons = {};
  final Container? _parent;

  Container(this.reflector) : _parent = null;

  Container._child(Container this._parent) : reflector = _parent.reflector;

  bool get isRoot => _parent == null;

  /// The zone value of the scopes of [runScoped]: the child that stands for
  /// each container scoped.
  static final Object _scopesKey = Object();

  /// Whether [runScoped] has run, so that, until then, no container looks
  /// for a scope.
  static bool _anyScope = false;

  /// This container, or the child that stands for it in the scope of
  /// [runScoped] that the code runs in.
  Container get _current {
    if (!_anyScope) return this;
    var scopes = Zone.current[_scopesKey] as Map<Container, Container>?;
    return scopes?[this] ?? this;
  }

  /// Runs [body] in a scope of this container: in it, and in what it starts,
  /// as callbacks and futures, what is registered in this container goes to
  /// a new child of it, and what is made of it, or looked for, is of that
  /// child first. Once [body] is done, it is gone, and the scope of another
  /// call, as one that runs at the same time, never sees it.
  ///
  /// For what lasts longer than a unit of work, as the container of a
  /// WebSocket's request, of which each action is one: a handler can register
  /// a singleton for its action, as it does for an HTTP request, and again
  /// for the next action.
  R runScoped<R>(R Function() body) {
    _anyScope = true;
    var outer = Zone.current[_scopesKey] as Map<Container, Container>?;
    var scopes = Map<Container, Container>.identity();
    if (outer != null) scopes.addAll(outer);
    scopes[this] = Container._child(_current);
    return runZoned(body, zoneValues: {_scopesKey: scopes});
  }

  /// Creates a child [Container] that can define its own singletons and factories.
  ///
  /// Use this to create children of a global "scope."
  Container createChild() {
    return Container._child(_current);
  }

  /// Determines if the container has an injection of the given type.
  bool has<T>([Type? t]) {
    var current = _current;
    if (!identical(current, this)) return current.has<T>(t);
    var t2 = T;
    if (t != null) {
      t2 = t;
    } else if (T == dynamic && t == null) {
      return false;
    }

    Container? search = this;
    while (search != null) {
      if (search._singletons.containsKey(t2)) {
        return true;
      } else if (search._factories.containsKey(t2)) {
        return true;
      } else {
        search = search._parent;
      }
    }

    return false;
  }

  /// Whether an injection of the given type is registered in this container,
  /// or in a parent of it that is below [ancestor]: one of [ancestor], or of
  /// its own parents, does not count. It runs no factory.
  ///
  /// Nor does a singleton that a factory of [registerLazySingleton] made: it
  /// counts where that factory is registered. If [ancestor] is no parent of
  /// this container, all of its parents count.
  ///
  /// It tells what is registered for a request, whose container is a child of
  /// that of the app, from what the app gives every request.
  bool hasBelow<T>(Container ancestor, [Type? type]) {
    var t2 = type ?? T, end = ancestor._current;
    for (
      Container? search = _current;
      search != null && !identical(search, ancestor) && !identical(search, end);
      search = search._parent
    ) {
      if (search._factories.containsKey(t2) ||
          (search._singletons.containsKey(t2) &&
              !search._madeTypes.contains(t2))) {
        return true;
      }
    }
    return false;
  }

  /// Determines if the container has a named singleton with the given [name].
  bool hasNamed(String name) {
    var current = _current;
    if (!identical(current, this)) return current.hasNamed(name);
    Container? search = this;

    while (search != null) {
      if (search._namedSingletons.containsKey(name)) {
        return true;
      } else {
        search = search._parent;
      }
    }

    return false;
  }

  /// Instantiates an instance of [T], asynchronously.
  ///
  /// It is similar to [make], but resolves an injection of either
  /// `Future<T>` or `T`.
  Future<T> makeAsync<T>([Type? type]) {
    var t2 = T;
    if (type != null) {
      t2 = type;
    }

    Type? futureType; //.Future<T>.value(null).runtimeType;

    if (T == dynamic) {
      try {
        futureType = reflector.reflectFutureOf(t2).reflectedType;
      } on UnsupportedError {
        // Ignore this.
      }
    }

    if (has<T>(t2)) {
      return Future<T>.value(make(t2));
    } else if (has<Future<T>>()) {
      return make<Future<T>>();
    } else if (futureType != null) {
      return make(futureType);
    } else {
      throw ReflectionException(
        'No injection for Future<$t2> or $t2 was found.',
      );
    }
  }

  /// Instantiates an instance of [T].
  ///
  /// In contexts where a static generic type cannot be used, use
  /// the [type] argument, instead of [T].
  T make<T>([Type? type]) => _current._make(type ?? T, {}) as T;

  /// [resolving] holds the types whose constructors are being resolved in
  /// this call, to detect circular dependencies.
  dynamic _make(Type t2, Set<Type> resolving) {
    Container? search = this;

    while (search != null) {
      // A lazy singleton that the container of its factory made belongs to
      // that one: a child calls the factory again, to get its own.
      if (search._singletons.containsKey(t2) &&
          (identical(search, this) ||
              !search._madeTypes.contains(t2) ||
              !search._factories.containsKey(t2))) {
        // Find a singleton, if any.
        return search._singletons[t2];
      } else if (search._factories.containsKey(t2)) {
        // Find a factory, if any.
        var factory = search._factories[t2]!;
        return _running(() => factory(this));
      } else {
        search = search._parent;
      }
    }

    if (!resolving.add(t2)) {
      throw ReflectionException(
        'Circular dependency: $t2 depends on itself, and therefore cannot be instantiated.',
      );
    }
    try {
      return _construct(t2, resolving);
    } finally {
      resolving.remove(t2);
    }
  }

  dynamic _construct(Type t2, Set<Type> resolving) {
    var reflectedType = _reflecting(() => reflector.reflectType(t2));
    var positional = [];
    var named = <String, dynamic>{};

    if (reflectedType is ReflectedClass) {
      bool isDefault(String name) {
        return name.isEmpty || name == reflectedType.name;
      }

      var constructor = reflectedType.constructors.firstWhere(
        (c) => isDefault(c.name),
        orElse: (() => throw ReflectionException(
          '${reflectedType.name} has no default constructor, and therefore cannot be instantiated.',
        )),
      );

      // Once an optional positional parameter is left out, the ones after it
      // cannot be passed either.
      var positionalOmitted = false;
      for (var param in constructor.parameters) {
        var type = param.type.reflectedType;
        // A parameter with a default (an optional positional one defaults to
        // null) keeps it unless something is registered for its type.
        var canOmit =
            param.hasDefaultValue || (!param.isNamed && !param.isRequired);
        if (!param.isNamed && positionalOmitted) continue;
        var registered = has(type);
        if (canOmit && !registered) {
          if (!param.isNamed) positionalOmitted = true;
          continue;
        }

        if (param.isNamed && !param.isRequired && !registered) {
          // Reflectors may not tell `{Logger? log}` from `{required Dep dep}`:
          // construct the value if possible, and leave it out otherwise.
          // Only failures to construct the type are caught; errors thrown
          // while running constructors or factories are not.
          try {
            named[param.name] = _make(type, resolving);
          } catch (e) {
            if (!isUnconstructible(e)) rethrow;
            // Left out; a required parameter then fails in newInstance.
          }
          continue;
        }

        var value = _make(type, resolving);
        if (param.isNamed) {
          named[param.name] = value;
        } else {
          positional.add(value);
        }
      }

      return _running(
        () => reflectedType.newInstance(
          isDefault(constructor.name) ? '' : constructor.name,
          positional,
          named,
          [],
        ),
      ).reflectee;
    } else {
      throw ReflectionException(
        '$t2 is not a class, and therefore cannot be instantiated.',
      );
    }
  }

  /// Of the errors that look like those of a reflector, whether a constructor
  /// or a factory threw it, or a reflector did, as of a type that one of them
  /// needs.
  static final Expando<bool> _thrownByCode = Expando('thrownByCode');

  /// Runs [code], a constructor or a factory, and marks what it throws for
  /// [isUnconstructible]: a [ReflectionException] is of a type that it needs,
  /// and cannot be constructed itself.
  static T _running<T>(T Function() code) {
    try {
      return code();
    } on UnsupportedError catch (e) {
      _thrownByCode[e] ??= true;
      rethrow;
    } on ArgumentError catch (e) {
      _thrownByCode[e] ??= true;
      rethrow;
    }
  }

  /// Runs [reflect], of the [reflector], and marks what it throws as its own,
  /// also for the factory or constructor that it is thrown through.
  static T _reflecting<T>(T Function() reflect) {
    try {
      return reflect();
    } on UnsupportedError catch (e) {
      _thrownByCode[e] = false;
      rethrow;
    } on ArgumentError catch (e) {
      _thrownByCode[e] = false;
      rethrow;
    }
  }

  /// Whether [error] says that a type cannot be constructed by reflection,
  /// as opposed to being thrown by a constructor or factory: a
  /// [ReflectionException], a reflector that cannot reflect the type
  /// ([UnsupportedError], [ArgumentError]), or an abstract class. One of those
  /// that a constructor or factory threw in [make] is not, unless it is of a
  /// type that it asked a container for.
  ///
  /// Use it to leave an optional dependency out when [make] cannot build it.
  static bool isUnconstructible(Object error) =>
      error is ReflectionException ||
      ((error is UnsupportedError || error is ArgumentError) &&
          _thrownByCode[error] != true) ||
      (error is Error &&
          '$error'.startsWith('Cannot instantiate abstract class'));

  /// Shorthand for registering a factory that injects a singleton when it runs.
  ///
  /// The singleton belongs to the container that resolves it: [f] runs with
  /// that container, and its result is registered there. A child container
  /// (e.g. one per request) therefore gets its own instance, which lets [f]
  /// depend on what that child provides, such as the current request, even
  /// if this container has made one for itself. Children of that child share
  /// the child's instance.
  /// Register a plain [registerSingleton] for one instance shared everywhere.
  ///
  /// In many cases, you might prefer this to [registerFactory].
  ///
  /// Returns [f].
  T Function(Container) registerLazySingleton<T>(
    T Function(Container) f, {
    Type? as,
  }) {
    var current = _current;
    if (!identical(current, this)) {
      return current.registerLazySingleton<T>(f, as: as);
    }
    registerFactory<T>((container) {
      var r = f(container);
      container.registerSingleton<T>(r, as: as);
      container._current._madeTypes.add(
        as ?? (T == dynamic ? r.runtimeType : T),
      );
      return r;
    }, as: as);
    return f;
  }

  /// Registers a factory. Any attempt to resolve the
  /// type within *this* container will return the result of [f].
  ///
  /// Returns [f].
  T Function(Container) registerFactory<T>(
    T Function(Container) f, {
    Type? as,
  }) {
    var current = _current;
    if (!identical(current, this)) return current.registerFactory<T>(f, as: as);
    Type t2 = T;
    if (as != null) {
      t2 = as;
    }

    if (_factories.containsKey(t2)) {
      throw StateError('This container already has a factory for $t2.');
    }

    _factories[t2] = f;
    return f;
  }

  /// Registers [f] as [registerFactory] does, in place of the factory of the
  /// type that this container has, if any, and returns a function that puts
  /// that one back.
  ///
  /// One of a parent is not changed: this container, and its children, use [f]
  /// instead. A singleton of the type that this container has stays, and goes
  /// before [f]: see [unregisterSingleton].
  void Function() replaceFactory<T>(T Function(Container) f, {Type? as}) {
    var factories = _current._factories, t2 = as ?? T;
    var before = factories[t2];
    factories[t2] = f;
    return () {
      before == null ? factories.remove(t2) : factories[t2] = before;
    };
  }

  /// Registers a singleton. Any attempt to resolve the
  /// type within *this* container will return [object].
  ///
  /// Returns [object].
  T registerSingleton<T>(T object, {Type? as}) {
    var current = _current;
    if (!identical(current, this)) {
      return current.registerSingleton<T>(object, as: as);
    }
    Type t2 = T;
    if (as != null) {
      t2 = as;
    } else if (T == dynamic) {
      t2 = as ?? object.runtimeType;
    }
    //as ??= T == dynamic ? as : T;

    if (_singletons.containsKey(t2) && !_overridableTypes.remove(t2)) {
      throw StateError('This container already has a singleton for $t2.');
    }

    _singletons[t2] = object;
    return object;
  }

  /// Whether this container itself has a singleton of the given type, as
  /// opposed to a parent, or a factory: it runs none, as [make] would.
  ///
  /// One of [registerLazySingleton] counts once it is made.
  bool hasSingleton<T>([Type? type]) =>
      _current._singletons.containsKey(type ?? T);

  /// Whether this container, or a parent of it, has a singleton of the given
  /// type, up to and with the nearest that has one of the type [end], which
  /// is the last looked in, or any parent if none has. It runs no factory.
  ///
  /// It tells what was registered since [end] was, as in a scope, from what
  /// parents had before it.
  bool hasSingletonUpTo<T>(Type end, [Type? type]) {
    var t2 = type ?? T;
    for (
      Container? search = _current;
      search != null;
      search = search._parent
    ) {
      if (search._singletons.containsKey(t2)) return true;
      if (search._singletons.containsKey(end)) return false;
    }
    return false;
  }

  /// Whether a singleton or a factory of the given type is registered in this
  /// container, or in a parent of it, as [hasSingletonUpTo] looks for a
  /// singleton: up to and with the nearest that has a singleton of the type
  /// [end], or any parent if none has. It runs no factory.
  bool hasUpTo<T>(Type end, [Type? type]) {
    var t2 = type ?? T;
    for (
      Container? search = _current;
      search != null;
      search = search._parent
    ) {
      if (search._singletons.containsKey(t2) ||
          search._factories.containsKey(t2)) {
        return true;
      }
      if (search._singletons.containsKey(end)) return false;
    }
    return false;
  }

  /// What [make] resolves the given type with, a singleton or a factory of
  /// this container or of the nearest parent that has one, or `null` if there
  /// is none. It runs no factory.
  ///
  /// The value only serves to be compared: it is equal to that of another call
  /// if the registration is the same, in the same container. A singleton that
  /// a factory of [registerLazySingleton] made is of that factory.
  ///
  /// It tells whether a type was registered anew since, as in a scope.
  Object? registrationOf<T>([Type? type]) {
    var t2 = type ?? T;
    for (
      Container? search = _current;
      search != null;
      search = search._parent
    ) {
      if (search._singletons.containsKey(t2) &&
          !search._madeTypes.contains(t2)) {
        return _Registration(search, search._singletons[t2]);
      }
      if (search._factories[t2] case var factory?) {
        return _Registration(search, factory);
      }
    }
    return null;
  }

  /// Whether this container itself has a singleton of the given type that
  /// [registerSingleton] may replace, of an `overridable` [replaceSingleton].
  bool isOverridable<T>([Type? type]) =>
      _current._overridableTypes.contains(type ?? T);

  /// Registers [object] as [registerSingleton] does, in place of the singleton
  /// of the type that this container has, if any.
  ///
  /// One of a parent is not changed: this container, and its children, have
  /// [object] instead, until [unregisterSingleton]. A factory of the type stays
  /// too, and is not used until then.
  ///
  /// If [overridable], [registerSingleton] may replace it, once, where it
  /// would throw: for a default that others may register their own in place of.
  ///
  /// Returns [object].
  T replaceSingleton<T>(T object, {Type? as, bool overridable = false}) {
    var t2 = as ?? (T == dynamic ? object.runtimeType : T);
    unregisterSingleton(t2);
    registerSingleton<T>(object, as: as);
    if (overridable) _current._overridableTypes.add(t2);
    return object;
  }

  /// Removes the singleton of the given type that this container has, and
  /// returns whether it had one.
  ///
  /// One of a parent stays, and is what [make] gives then, as does a factory:
  /// one of [registerLazySingleton] makes a new singleton when next asked.
  bool unregisterSingleton<T>([Type? type]) {
    var current = _current, t2 = type ?? T;
    if (!current._singletons.containsKey(t2)) return false;
    current._singletons.remove(t2);
    current._madeTypes.remove(t2);
    current._overridableTypes.remove(t2);
    return true;
  }

  /// Finds a named singleton.
  ///
  /// In general, prefer using [registerSingleton] and [registerFactory].
  ///
  /// [findByName] is best reserved for internal logic that end users of code should
  /// not see.
  T findByName<T>(String name) {
    var current = _current;
    if (!identical(current, this)) return current.findByName<T>(name);
    if (_namedSingletons.containsKey(name)) {
      return _namedSingletons[name] as T;
    } else if (_parent != null) {
      return _parent.findByName<T>(name);
    } else {
      throw StateError(
        'This container does not have a singleton named "$name".',
      );
    }
  }

  /// Registers a *named* singleton.
  ///
  /// Note that this is not related to type-based injections, and exists as a mechanism
  /// to enable injecting multiple instances of a type within the same container hierarchy.
  T registerNamedSingleton<T>(String name, T object) {
    var current = _current;
    if (!identical(current, this)) {
      return current.registerNamedSingleton<T>(name, object);
    }
    if (_namedSingletons.containsKey(name)) {
      throw StateError('This container already has a singleton named "$name".');
    }

    _namedSingletons[name] = object;
    return object;
  }
}

/// A singleton or a factory, [value], of [container], for
/// [Container.registrationOf]: equal to another of the same one.
class _Registration {
  final Container container;
  final Object? value;

  _Registration(this.container, this.value);

  @override
  bool operator ==(Object other) =>
      other is _Registration &&
      identical(other.container, container) &&
      identical(other.value, value);

  @override
  int get hashCode =>
      Object.hash(identityHashCode(container), identityHashCode(value));
}
