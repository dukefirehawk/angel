import 'package:angel3_container/angel3_container.dart';
import 'package:test/test.dart';

void main() {
  late Container container;

  setUp(() => container = Container(const EmptyReflector()));

  group('replaceSingleton', () {
    test('registers one, or replaces it', () {
      expect(container.replaceSingleton<String>('a'), 'a');
      expect(container.replaceSingleton<String>('b'), 'b');
      expect(container.make<String>(), 'b');
      expect(() => container.registerSingleton<String>('c'), throwsStateError);
    });

    test('takes the type of registerSingleton', () {
      container
        ..registerSingleton<Object>('a', as: String)
        ..replaceSingleton<Object>('b', as: String);
      expect(container.make<String>(), 'b');
      expect(container.has<Object>(), isFalse);

      dynamic value = 'c';
      container.replaceSingleton<dynamic>(value);
      expect(container.make<String>(), 'c');
    });

    test('does not change a parent', () {
      container.registerSingleton<String>('parent');
      var child = container.createChild()..replaceSingleton<String>('child');
      expect(child.make<String>(), 'child');
      expect(child.createChild().make<String>(), 'child');
      expect(container.make<String>(), 'parent');
    });

    test('goes before a factory', () {
      container
        ..registerFactory<String>((_) => 'factory')
        ..replaceSingleton<String>('a');
      expect(container.make<String>(), 'a');
      container.unregisterSingleton<String>();
      expect(container.make<String>(), 'factory');
    });

    for (var made in [false, true]) {
      test('goes before a lazy singleton${made ? ' made already' : ''}, '
          'also of children', () {
        container.registerLazySingleton<String>((_) => 'lazy');
        var child = container.createChild();
        if (made) expect(container.make<String>(), 'lazy');
        container.replaceSingleton<String>('a');
        expect(container.make<String>(), 'a');
        expect(child.make<String>(), 'a');
        expect(child.createChild().make<String>(), 'a');
        container.runScoped(() => expect(container.make<String>(), 'a'));
      });
    }

    test('gives way to registerSingleton once, if overridable', () {
      container.replaceSingleton<String>('a', overridable: true);
      expect(container.make<String>(), 'a');
      expect(container.isOverridable<String>(), isTrue);
      expect(container.createChild().isOverridable(String), isFalse);
      expect(container.registerSingleton<String>('b'), 'b');
      expect(container.isOverridable<String>(), isFalse);
      expect(container.make<String>(), 'b');
      expect(() => container.registerSingleton<String>('c'), throwsStateError);

      container
        ..replaceSingleton<String>('a', overridable: true)
        ..replaceSingleton<String>('b');
      expect(() => container.registerSingleton<String>('c'), throwsStateError);
      container
        ..replaceSingleton<String>('a', overridable: true)
        ..unregisterSingleton<String>()
        ..registerSingleton<String>('b');
      expect(() => container.registerSingleton<String>('c'), throwsStateError);
    });

    test('of a lazy singleton ends with unregisterSingleton', () {
      var count = 0;
      container
        ..registerLazySingleton<int>((_) => ++count)
        ..replaceSingleton<int>(-1)
        ..unregisterSingleton<int>();
      expect(container.make<int>(), 1);
      // A child has one of its own again.
      expect(container.createChild().make<int>(), 2);
      expect(container.make<int>(), 1);
    });
  });

  group('unregisterSingleton', () {
    test('removes one, and tells whether it did', () {
      container.registerSingleton<String>('a');
      expect(container.unregisterSingleton<String>(), isTrue);
      expect(container.has<String>(), isFalse);
      expect(container.unregisterSingleton<String>(), isFalse);
      expect(container.registerSingleton<String>('b'), 'b');
    });

    test('takes a type', () {
      container.registerSingleton<String>('a');
      expect(container.unregisterSingleton(String), isTrue);
      expect(container.has<String>(), isFalse);
    });

    test('removes one that is null', () {
      container.registerSingleton<String?>(null);
      expect(container.unregisterSingleton<String?>(), isTrue);
      expect(container.has<String?>(), isFalse);
    });

    test('leaves that of a parent', () {
      container.registerSingleton<String>('parent');
      var child = container.createChild();
      expect(child.unregisterSingleton<String>(), isFalse);
      child.replaceSingleton<String>('child');
      expect(child.unregisterSingleton<String>(), isTrue);
      expect(child.make<String>(), 'parent');
    });

    test('has a lazy singleton made again', () {
      var made = 0;
      container.registerLazySingleton<int>((_) => ++made);
      expect(container.make<int>(), 1);
      expect(container.make<int>(), 1);
      expect(container.unregisterSingleton<int>(), isTrue);
      expect(container.make<int>(), 2);
    });
  });

  test('hasSingleton is of the container itself, and runs no factory', () {
    container
      ..registerSingleton<String>('a')
      ..registerFactory<int>((_) => fail('It ran.'));
    expect(container.hasSingleton<String>(), isTrue);
    expect(container.hasSingleton(String), isTrue);
    expect(container.hasSingleton<int>(), isFalse);
    expect(container.createChild().hasSingleton<String>(), isFalse);
  });

  test('replaceFactory replaces that of the container until undone', () {
    var parent = Container(const EmptyReflector())
      ..registerFactory<int>((_) => 1);
    var child = parent.createChild();
    var undo = child.replaceFactory<int>((_) => 2);
    var undoAgain = child.replaceFactory<num>((_) => 3, as: int);
    expect([parent.make<int>(), child.make<int>()], [1, 3]);
    undoAgain();
    expect(child.make<int>(), 2);
    undo();
    expect(child.make<int>(), 1);

    // A singleton goes before it.
    child.registerSingleton<int>(4);
    child.replaceFactory<int>((_) => 5);
    expect(child.make<int>(), 4);
    child.unregisterSingleton<int>();
    expect(child.make<int>(), 5);

    // In a scope, of the scope.
    child.runScoped(() {
      child.replaceFactory<int>((_) => 6);
      expect(child.make<int>(), 6);
    });
    expect(child.make<int>(), 5);
  });

  test('hasSingletonUpTo looks no further than the container of another', () {
    var child = container.createChild(), grandchild = child.createChild();
    container.registerSingleton<String>('a');
    expect(grandchild.hasSingletonUpTo<String>(int), isTrue);
    child.registerSingleton<int>(1);
    expect(grandchild.hasSingletonUpTo<String>(int), isFalse);
    expect(container.hasSingletonUpTo<String>(int), isTrue);
    child.registerSingleton<String>('b');
    expect(grandchild.hasSingletonUpTo<String>(int), isTrue);
    expect(grandchild.hasSingletonUpTo(int, String), isTrue);
    child.runScoped(() {
      child.registerSingleton<int>(2);
      expect(child.hasSingletonUpTo<String>(int), isFalse);
    });
    // A factory is no singleton, and does not run.
    grandchild.registerFactory<bool>((_) => fail('It ran.'));
    expect(grandchild.hasSingletonUpTo<bool>(int), isFalse);
  });

  test('hasUpTo counts factories too, and runs none', () {
    var child = container.createChild(), grandchild = child.createChild();
    container.registerFactory<String>((_) => fail('It ran.'));
    expect(grandchild.hasUpTo<String>(int), isTrue);
    child.registerSingleton<int>(1);
    expect(grandchild.hasUpTo<String>(int), isFalse);
    expect(container.hasUpTo<String>(int), isTrue);
    child.registerFactory<String>((_) => fail('It ran.'));
    expect(grandchild.hasUpTo<String>(int), isTrue);
    expect(grandchild.hasUpTo(int, String), isTrue);
    child.runScoped(() {
      child.registerSingleton<int>(2);
      expect(child.hasUpTo<String>(int), isFalse);
      child.registerLazySingleton<String>((_) => fail('It ran.'));
      expect(child.hasUpTo<String>(int), isTrue);
      child.registerSingleton<bool>(true);
      expect(child.hasUpTo<bool>(int), isTrue);
    });
  });

  group('registrationOf', () {
    test('is equal for the same registration, and runs no factory', () {
      var child = container.createChild();
      expect(child.registrationOf<String>(), isNull);
      container.registerFactory<String>((_) => fail('It ran.'));
      var ofFactory = child.registrationOf<String>();
      expect(ofFactory, isNotNull);
      expect(child.registrationOf(String), ofFactory);
      expect(child.registrationOf(String).hashCode, ofFactory.hashCode);
      expect(container.registrationOf<String>(), ofFactory);
      child.registerSingleton<String>('a');
      var ofSingleton = child.registrationOf<String>();
      expect(ofSingleton, isNot(ofFactory));
      child.replaceSingleton<String>('b');
      expect(child.registrationOf<String>(), isNot(ofSingleton));
      child.unregisterSingleton<String>();
      expect(child.registrationOf<String>(), ofFactory);
      container.replaceFactory<String>((_) => fail('It ran.'));
      expect(child.registrationOf<String>(), isNot(ofFactory));
    });

    test('of the same factory in another container is another', () {
      String make(Container _) => 'a';
      container.registerFactory<String>(make);
      var before = container.registrationOf<String>();
      container.runScoped(() {
        expect(container.registrationOf<String>(), before);
        container.registerFactory<String>(make);
        expect(container.registrationOf<String>(), isNot(before));
      });
      expect(container.registrationOf<String>(), before);
    });

    test('of a lazy singleton stays the same once it is made', () {
      container.registerLazySingleton<String>((_) => 'a');
      var child = container.createChild();
      var before = child.registrationOf<String>();
      expect(child.make<String>(), 'a');
      expect(child.registrationOf<String>(), before);
      expect(container.registrationOf<String>(), before);
    });
  });

  group('hasBelow', () {
    late Container child;
    setUp(() => child = container.createChild());

    test('is of what is registered below the ancestor', () {
      var grandchild = child.createChild();
      expect(grandchild.hasBelow<String>(container), isFalse);
      child.registerSingleton<String>('a');
      expect(grandchild.hasBelow<String>(container), isTrue);
      expect(grandchild.hasBelow(container, String), isTrue);
      expect(grandchild.hasBelow<String>(child), isFalse);
      expect(child.hasBelow<String>(child), isFalse);
      expect(child.hasBelow<String>(Container(const EmptyReflector())), isTrue);
    });

    test('runs no factory', () {
      container.registerFactory<String>((_) => fail('It ran.'));
      expect(child.hasBelow<String>(container), isFalse);
      child.registerFactory<String>((_) => fail('It ran.'));
      expect(child.hasBelow<String>(container), isTrue);
    });

    test('counts a lazy singleton where it is registered', () {
      container.registerLazySingleton<String>((_) => 'lazy');
      expect(child.make<String>(), 'lazy');
      expect(child.hasSingleton<String>(), isTrue);
      expect(child.hasBelow<String>(container), isFalse);
      child.replaceSingleton<String>('a');
      expect(child.hasBelow<String>(container), isTrue);

      child.registerLazySingleton<int>((_) => 1);
      expect(child.hasBelow<int>(container), isTrue);
      child.make<int>();
      expect(child.hasBelow<int>(container), isTrue);
    });

    test('in a scope, counts what the scope has', () {
      child.runScoped(() {
        child.registerSingleton<String>('a');
        expect(child.hasBelow<String>(container), isTrue);
      });
      expect(child.hasBelow<String>(container), isFalse);
      container.runScoped(() {
        container.registerSingleton<String>('a');
        expect(container.createChild().hasBelow<String>(container), isFalse);
      });
    });
  });

  test('children get a singleton registered beside a lazy one', () {
    container
      ..registerSingleton<String>('a')
      ..registerLazySingleton<String>((_) => 'lazy');
    expect(container.createChild().make<String>(), 'a');
  });

  test('in a scope, they are of the scope', () {
    container.registerSingleton<String>('a');
    container.runScoped(() {
      expect(container.hasSingleton<String>(), isFalse);
      expect(container.unregisterSingleton<String>(), isFalse);
      container.replaceSingleton<String>('b');
      expect(container.make<String>(), 'b');
      expect(container.hasSingleton<String>(), isTrue);
    });
    expect(container.make<String>(), 'a');
    expect(container.hasSingleton<String>(), isTrue);
  });
}
