# CXO FilmPack iOS (port in progress)

Derived from https://github.com/Macchen666816/CXO-FilmPack (CXO FilmPack 非商业使用许可, see LICENSE).
Modifications: the `core` module is compiled for iOS through Kotlin Multiplatform with a thin JVM-compat
layer (`shared/src/commonMain/kotlin/java/**`, `core/CompatJvm.kt`); `NativeGrain8Resources` reads the grain
pack without java.util.zip; `NativeGrain8Cubic.coordinate` uses an error-free pair instead of BigDecimal;
`engine/` ports the platform-neutral part of the Android `PhotoProcessor`.
Non-commercial use only; keep this notice when redistributing.

Build the shared framework: double-click `build-shared.command` (writes `build.log`).
