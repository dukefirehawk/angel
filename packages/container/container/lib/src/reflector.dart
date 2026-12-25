import 'package:collection/collection.dart';
import 'package:quiver/core.dart';

import 'exception.dart';

/// What tells a `Container` of the types that it constructs.
///
/// One of your own throws a [ReflectionException] for a type that it cannot
/// describe or instantiate: a `Container` then leaves an optional dependency of
/// that type out. An [UnsupportedError] or an [ArgumentError] of
/// [ReflectedType.newInstance] is taken for one that the constructor threw, and
/// fails `Container.make`.
abstract class Reflector {
  const Reflector();

  String? getName(Symbol symbol);

  ReflectedClass? reflectClass(Type clazz);

  ReflectedFunction? reflectFunction(Function function);

  ReflectedType? reflectType(Type type);

  ReflectedInstance? reflectInstance(Object object);

  ReflectedType reflectFutureOf(Type type) {
    throw UnsupportedError('`reflectFutureOf` requires `dart:mirrors`.');
  }
}

abstract class ReflectedInstance {
  final ReflectedType type;
  final ReflectedClass clazz;
  final Object? reflectee;

  const ReflectedInstance(this.type, this.clazz, this.reflectee);

  @override
  int get hashCode => hash2(type, clazz);

  @override
  bool operator ==(other) =>
      other is ReflectedInstance && other.type == type && other.clazz == clazz;

  ReflectedInstance getField(String name);
}

abstract class ReflectedType {
  final String name;
  final List<ReflectedTypeParameter> typeParameters;
  final Type reflectedType;

  const ReflectedType(this.name, this.typeParameters, this.reflectedType);

  @override
  int get hashCode => hash3(name, typeParameters, reflectedType);

  @override
  bool operator ==(other) =>
      other is ReflectedType &&
      other.name == name &&
      const ListEquality<ReflectedTypeParameter>().equals(
        other.typeParameters,
        typeParameters,
      ) &&
      other.reflectedType == reflectedType;

  /// An instance, of the constructor [constructorName]. Throws a
  /// [ReflectionException] if the type cannot be instantiated; what the
  /// constructor throws, it throws too.
  ReflectedInstance newInstance(
    String constructorName,
    List positionalArguments, [
    Map<String, dynamic> namedArguments = const {},
    List<Type> typeArguments = const [],
  ]);

  bool isAssignableTo(ReflectedType? other);
}

abstract class ReflectedClass extends ReflectedType {
  final List<ReflectedInstance> annotations;
  final List<ReflectedFunction> constructors;
  final List<ReflectedDeclaration> declarations;

  const ReflectedClass(
    String name,
    List<ReflectedTypeParameter> typeParameters,
    this.annotations,
    this.constructors,
    this.declarations,
    Type reflectedType,
  ) : super(name, typeParameters, reflectedType);

  /// The superclasses of the class, nearest first, without `Object`, as far
  /// as the reflector knows them, whose [declarations] the class inherits;
  /// none by default.
  List<Type> get supertypes => const [];

  /// The annotations of the superclasses that the reflector does not
  /// describe through [supertypes], as a generic or a private one, or of
  /// such mixins, farthest first, that apply to the class too, as the [annotations] of a
  /// superclass it describes do; none by default.
  ///
  /// `package:angel3_container_generator` lists those that the framework
  /// applies to a controller's routes, as a role a base controller requires.
  List<ReflectedInstance> get inheritedAnnotations => const [];

  @override
  int get hashCode =>
      hash4(super.hashCode, annotations, constructors, declarations);

  @override
  bool operator ==(other) =>
      other is ReflectedClass &&
      super == other &&
      const ListEquality<ReflectedInstance>().equals(
        other.annotations,
        annotations,
      ) &&
      const ListEquality<ReflectedFunction>().equals(
        other.constructors,
        constructors,
      ) &&
      const ListEquality<ReflectedDeclaration>().equals(
        other.declarations,
        declarations,
      );
}

class ReflectedDeclaration {
  final String name;
  final bool isStatic;
  final ReflectedFunction? function;

  const ReflectedDeclaration(this.name, this.isStatic, this.function);

  @override
  int get hashCode => hash3(name, isStatic, function);

  @override
  bool operator ==(other) =>
      other is ReflectedDeclaration &&
      other.name == name &&
      other.isStatic == isStatic &&
      other.function == function;
}

abstract class ReflectedFunction {
  final String name;
  final List<ReflectedTypeParameter> typeParameters;
  final List<ReflectedInstance> annotations;
  final ReflectedType? returnType;
  final List<ReflectedParameter> parameters;
  final bool isGetter, isSetter;

  const ReflectedFunction(
    this.name,
    this.typeParameters,
    this.annotations,
    this.parameters,
    this.isGetter,
    this.isSetter, {
    this.returnType,
  });

  /// Of a method that overrides one of a superclass that the reflector does
  /// not describe through [ReflectedClass.supertypes], as a generic or a
  /// private one, the annotations of the method it overrides, farthest
  /// first, that apply to it too; none by default.
  ///
  /// `package:angel3_container_generator` lists those that the framework
  /// applies to a controller method's route, as a role the method of a base
  /// controller requires.
  List<ReflectedInstance> get inheritedAnnotations => const [];

  @override
  int get hashCode => hashObjects([
    name,
    typeParameters,
    annotations,
    returnType,
    parameters,
    isGetter,
    isSetter,
  ]);

  @override
  bool operator ==(other) =>
      other is ReflectedFunction &&
      other.name == name &&
      const ListEquality<ReflectedTypeParameter>().equals(
        other.typeParameters,
        typeParameters,
      ) &&
      const ListEquality<ReflectedInstance>().equals(
        other.annotations,
        annotations,
      ) &&
      other.returnType == returnType &&
      const ListEquality<ReflectedParameter>().equals(
        other.parameters,
        parameters,
      ) &&
      other.isGetter == isGetter &&
      other.isSetter == isSetter;

  ReflectedInstance invoke(Invocation invocation);
}

class ReflectedParameter {
  final String name;
  final List<ReflectedInstance> annotations;
  final ReflectedType type;
  final bool isRequired;
  final bool isNamed;

  /// Whether the parameter declares a default value. `false` when the
  /// reflector cannot tell.
  final bool hasDefaultValue;

  const ReflectedParameter(
    this.name,
    this.annotations,
    this.type,
    this.isRequired,
    this.isNamed, {
    this.hasDefaultValue = false,
  });

  @override
  int get hashCode => hashObjects([
    name,
    annotations,
    type,
    isRequired,
    isNamed,
    hasDefaultValue,
  ]);

  @override
  bool operator ==(other) =>
      other is ReflectedParameter &&
      other.name == name &&
      const ListEquality<ReflectedInstance>().equals(
        other.annotations,
        annotations,
      ) &&
      other.type == type &&
      other.isRequired == isRequired &&
      other.isNamed == isNamed &&
      other.hasDefaultValue == hasDefaultValue;
}

class ReflectedTypeParameter {
  final String name;

  const ReflectedTypeParameter(this.name);

  @override
  int get hashCode => hashObjects([name]);

  @override
  bool operator ==(other) =>
      other is ReflectedTypeParameter && other.name == name;
}
