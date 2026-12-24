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
