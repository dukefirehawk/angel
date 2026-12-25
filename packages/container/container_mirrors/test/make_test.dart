import 'package:angel3_container/angel3_container.dart';
import 'package:angel3_container_mirrors/angel3_container_mirrors.dart';
import 'package:test/test.dart';

void main() {
  late Container container;

  setUp(() {
    container = Container(const MirrorsReflector())..registerSingleton(Dep());
  });

  group('make', () {
    test('injects required named parameters', () {
      expect(container.make<NamedRequired>().dep, isA<Dep>());
    });

    test('injects optional named parameters', () {
      expect(container.make<NamedOptional>().dep, isA<Dep>());
    });

    test('leaves out an optional named parameter it cannot make', () {
      expect(container.make<NamedNullable>().prefix, isNull);
    });

    test('makes an unregistered named parameter it can construct', () {
      expect(container.make<NamedConstructible>().other, isA<Other>());
    });

    test('keeps the default of an unregistered parameter', () {
      expect(container.make<PositionalDefault>().retries, 3);
      expect(container.make<NamedDefault>().retries, 3);
    });

    test('injects a registered parameter instead of its default', () {
      container.registerSingleton<int>(5);
      expect(container.make<PositionalDefault>().retries, 5);
      expect(container.make<NamedDefault>().retries, 5);
    });

    test('leaves out later optional positionals after an omitted one', () {
      var made = container.make<Positionals>();
      expect(made.retries, 3);
      expect(made.dep, isNull);
    });

    test('leaves out an optional named parameter of its own type', () {
      var node = container.make<Node>();
      expect(node.next, isNull);
    });

    test('rejects a required circular dependency', () {
      expect(
        () => container.make<CycleA>(),
        throwsA(isA<ReflectionException>()),
      );
    });

    test('leaves out an optional named parameter of an abstract type', () {
      expect(container.make<NamedAbstract>().shape, isNull);
    });

    test("does not hide errors thrown by a dependency's constructor", () {
      expect(() => container.make<NamedFailing>(), throwsA(isA<StateError>()));
    });

    test('does not hide an ArgumentError or an UnsupportedError of one', () {
      expect(() => container.make<NamedMailer>(), throwsArgumentError);
      expect(() => container.make<NamedPrinter>(), throwsUnsupportedError);
      // Of a dependency of the one left out otherwise.
      expect(() => container.make<NamedOffice>(), throwsArgumentError);
    });

    test("does not hide one of a dependency's factory", () {
      container.registerFactory<Mailer>(
        (_) => throw UnsupportedError('No mail here.'),
      );
      expect(() => container.make<NamedMailer>(), throwsUnsupportedError);
      expect(() => container.make<NamedOffice>(), throwsUnsupportedError);
    });

    test('tells errors of a constructor from those of a reflector', () {
      Object errorOf(void Function() make) {
        try {
          make();
        } catch (e) {
          return e;
        }
        return fail('It did not throw.');
      }

      expect(
        Container.isUnconstructible(errorOf(container.make<Mailer>)),
        isFalse,
      );
      expect(
        Container.isUnconstructible(errorOf(container.make<Shape>)),
        isTrue,
      );
      expect(
        Container.isUnconstructible(ArgumentError('Of any other.')),
        isTrue,
      );
    });
  });
}

class Mailer {
  Mailer() {
    throw ArgumentError('The SMTP host is empty.');
  }
}

class NamedMailer {
  final Mailer? mailer;
  NamedMailer({this.mailer});
}

class Printer {
  Printer() {
    throw UnsupportedError('There is no printer.');
  }
}

class NamedPrinter {
  final Printer? printer;
  NamedPrinter({this.printer});
}

class Office {
  final Mailer mailer;
  Office(this.mailer);
}

class NamedOffice {
  final Office? office;
  NamedOffice({this.office});
}

class Node {
  final Node? next;
  Node({this.next});
}

class CycleA {
  final CycleB b;
  CycleA(this.b);
}

class CycleB {
  final CycleA a;
  CycleB(this.a);
}

abstract class Shape {}

class NamedAbstract {
  final Shape? shape;
  NamedAbstract({this.shape});
}

class Failing {
  Failing() {
    throw StateError('missing config');
  }
}

class NamedFailing {
  final Failing? failing;
  NamedFailing({this.failing});
}

class Dep {}

class NamedRequired {
  final Dep dep;
  NamedRequired({required this.dep});
}

class NamedOptional {
  final Dep? dep;
  NamedOptional({this.dep});
}

class PositionalDefault {
  final int retries;
  PositionalDefault([this.retries = 3]);
}

class NamedDefault {
  final int retries;
  NamedDefault({this.retries = 3});
}

class Positionals {
  final int retries;
  final Dep? dep;
  // `dep` is registered, but cannot be passed without `retries`.
  Positionals([this.retries = 3, this.dep]);
}

class NamedNullable {
  final String? prefix;
  NamedNullable({this.prefix});
}

class Other {}

class NamedConstructible {
  final Other other;
  NamedConstructible({required this.other});
}
