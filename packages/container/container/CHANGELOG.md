# Change Log

## 10.3.0

### Breaking changes in 10.3.0

* **Breaking:** `make` no longer hides an `ArgumentError` or an `UnsupportedError` that the constructor or factory of an optional dependency throws. The dependency was left out, as if it could not be constructed. `Container.isUnconstructible` is `false` for such an error, so handlers of `angel3_framework` with an optional parameter fail with it too. A dependency that needs a type the reflector does not know is still left out. A `Reflector` of your own must throw a `ReflectionException`, not one of these errors, from `newInstance` of a type that it cannot instantiate

### New in 10.3.0

* **Replacing singletons:** `Container.replaceSingleton` registers a singleton in place of the one a container has, `unregisterSingleton` removes it, and `hasSingleton` tells whether the container itself has one. They never change a parent: in a scope of `runScoped`, they end with it. With `overridable: true`, `registerSingleton` may replace the new one, which `isOverridable` tells. `angel3_auth` 10.4.0 needs them
* **Replacing factories:** `Container.replaceFactory` registers a factory in place of the one a container has, and returns a function that puts the old one back. It never changes a parent. `angel3_auth` 10.4.0 needs it
* **`hasSingletonUpTo`:** `Container.hasSingletonUpTo` looks for a singleton in a container and its parents, no further than the nearest that has one of another type; `hasUpTo` looks for a factory too. `angel3_auth` 10.4.0 needs them
* **`registrationOf`:** `Container.registrationOf` gives a value that is equal as long as a type resolves to the same singleton or factory, and runs no factory. It tells whether a type was registered anew, as in a scope. `angel3_auth` 10.4.0 needs it
* **`hasBelow`:** `Container.hasBelow` tells whether a type is registered in a container or its parents, up to a given one. It tells what is registered for a request from what the app gives every request. `angel3_auth` 10.4.0 needs it

### Fixes in 10.3.0

* **Singleton beside a lazy one:** If a container has both a singleton that you registered and a `registerLazySingleton` of the same type, its children get your singleton, as the container does. They ran the lazy factory
* **Reflected functions:** `ReflectedFunction`s with different parameters are no longer equal

## 10.2.0

### New in 10.2.0

* **Inherited annotations:** `ReflectedClass.inheritedAnnotations` and `ReflectedFunction.inheritedAnnotations`, empty by default, list annotations of superclasses and overridden methods that the reflector does not describe. `angel3_framework` 10.5.0 and `angel3_container_generator` 10.1.1 need them
* **Scopes:** `Container.runScoped` runs a function in a scope of a container: what it, or what it starts, registers in the container is gone once it is done. Scopes that run at the same time do not see each other's. `angel3_websocket` 10.2.0 runs the guards of each action in one

## 10.1.0

### Changes in 10.1.0

* **SDK:** Requires Dart 3.14 or later, where it required 3.13

## 10.0.0

### Breaking changes in 10.0.0

* **Breaking:** `package:angel3_container/mirrors.dart` is removed: `MirrorsReflector` is in the new `angel3_container_mirrors` package, so `angel3_container` no longer depends on `dart:mirrors`
* **Breaking:** `Container.make` leaves out an optional positional parameter whose type is not registered (it is `null`, or keeps its default), instead of constructing it by reflection
* **Breaking:** `StaticReflectedInstance.getField` throws a `ReflectionException` for a name that is no member, instead of returning `null`; a `StaticMemberReader` returns the new `noStaticMember` for it

### New in 10.0.0

* Static reflection, without `dart:mirrors`: `@injectable`, `ReflectionData`, `StaticReflector.combine` and the `StaticReflected*` classes, for the data `angel3_container_generator` generates
* `ReflectedClass.supertypes`, `ReflectedParameter.hasDefaultValue` and `Container.isUnconstructible` (whether an error of `make` means a type cannot be constructed)

### Fixes in 10.0.0

* **Parameters:** `Container.make` keeps the default of a constructor parameter whose type is not registered, and leaves out an optional named one whose type cannot be constructed; an error thrown by a constructor is no longer swallowed
* **MirrorsReflector:** Named constructor parameters are passed, where required ones failed and optional ones were `null`
* **Cycles:** A circular dependency throws a `ReflectionException`, instead of overflowing the stack
* **Lazy singletons:** A child container gets its own `registerLazySingleton` instance, and `registerLazySingleton` returns `f`, as documented
* **Docs:** The README tells how to install and use the package, and how to migrate from 9.x


## 9.1.0

* Require Dart >= 3.13

## 9.0.0

* Require Dart >= 3.12
* Refactored code

## 8.4.0

* Require Dart >= 3.8
* Updated `lints` to 6.0.0
* Updated dependencies to the latest release

## 8.3.0

* Require Dart >= 3.6
* Updated `lints` to 5.0.0
* Updated dependencies to the latest release

## 8.2.0

* Require Dart >= 3.3
* Updated `lints` to 4.0.0

## 8.1.1

* Updated repository link

## 8.1.0

* Updated `lints` to 3.0.0
* Fixed analyser warnings

## 8.0.0

* Require Dart >= 3.0

## 7.1.0-beta.2

* Require Dart >= 2.19
* Refactored `EmptyReflector`

## 7.1.0-beta.1

* Require Dart >= 2.18
* Moved `defaultErrorMessage` to `ContainerConst` class to resolve reflectatable issue.
* Added `hashCode`

## 7.0.0

* Require Dart >= 2.17

## 6.0.0

* Require Dart >= 2.16
* Removed `error`

## 5.0.0

* Skipped release

## 4.0.0

* Skipped release
  
## 3.1.1

* Updated `_ReflectedMethodMirror` to have optional `returnType` parameter
* Updated `Container` to handle non nullable type

## 3.1.0

* Updated linter to `package:lints`

## 3.0.2

* Resolved static analysis warnings

## 3.0.1

* Updated README

## 3.0.0

* Migrated to support Dart >= 2.12 NNBD

## 2.0.0

* Migrated to work with Dart >= 2.12 Non NNBD

## 1.1.0

* `pedantic` lints.
* Add `ThrowingReflector`, which throws on all operations.
* `EmptyReflector` uses `Object` instead of `dynamic` as its returned
type, as the `dynamic` type is (apparently?) no longer a valid constant value.
* `registerSingleton` now returns the provided `object`.
* `registerFactory` and `registerLazySingleton` now return the provided function `f`.

## 1.0.4

* Slight patch to prevent annoying segfault.

## 1.0.3

* Added `Future` support to `Reflector`.

## 1.0.2

* Added `makeAsync<T>`.

## 1.0.1

* Added `hasNamed`.

## 1.0.0

* Removed `@GenerateReflector`.

## 1.0.0-alpha.12

* `StaticReflector` now defaults to empty arguments.

## 1.0.0-alpha.11

* Added `StaticReflector`.

## 1.0.0-alpha.10

* Added `Container.registerLazySingleton<T>`.
* Added named singleton support.

## 1.0.0-alpha.9

* Added `Container.has<T>`.

## 1.0.0-alpha.8

* Fixed a bug where `_ReflectedTypeInstance.isAssignableTo` always failed.
* Added `@GenerateReflector` annotation.

## 1.0.0-alpha.7

* Add `EmptyReflector`.
* `ReflectedType.newInstance` now returns a `ReflectedInstance`.
* Moved `ReflectedInstance.invoke` to `ReflectedFunction.invoke`.

## 1.0.0-alpha.6

* Add `getField` to `ReflectedInstance`.

## 1.0.0-alpha.5

* Remove concrete type from `ReflectedTypeParameter`.

## 1.0.0-alpha.4

* Safely handle `void` return types of methods.

## 1.0.0-alpha.3

* Reflecting `void` in `MirrorsReflector` now forwards to `dynamic`.

## 1.0.0-alpha.2

* Added `ReflectedInstance.reflectee`.

## 1.0.0-alpha.1

* Allow omission of the first argument of `Container.make`, to use
a generic type argument instead.
* `singleton` -> `registerSingleton`
* Add `createChild`, and support hierarchical containers.
