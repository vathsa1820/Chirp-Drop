import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

/// Base exception for GGWave native or codec errors.
class GgwaveException implements Exception {
  const GgwaveException(this.message);

  final String message;

  @override
  String toString() => 'GgwaveException: $message';
}

/// Thrown when the native GGWave dynamic library cannot be located or loaded.
class GgwaveUnavailableException extends GgwaveException {
  const GgwaveUnavailableException(super.message);
}

/// Thrown when UTF-8 text exceeds GGWave's payload byte limit.
class GgwavePayloadTooLargeException extends GgwaveException {
  const GgwavePayloadTooLargeException(super.message);
}

/// Thrown when a decoded GGWave payload contains invalid UTF-8 bytes.
class GgwaveInvalidUtf8Exception extends FormatException implements GgwaveException {
  const GgwaveInvalidUtf8Exception(super.message);

  @override
  String toString() => 'GgwaveInvalidUtf8Exception: $message';
}

/// Native C struct layout matching `ggwave_Parameters` in `ggwave.h`.
final class NativeGgwaveParameters extends Struct {
  @Int32()
  external int payloadLength;

  @Float()
  external double sampleRateInp;

  @Float()
  external double sampleRateOut;

  @Float()
  external double sampleRate;

  @Int32()
  external int samplesPerFrame;

  @Float()
  external double soundMarkerThreshold;

  @Int32()
  external int sampleFormatInp;

  @Int32()
  external int sampleFormatOut;

  @Int32()
  external int operatingMode;
}

typedef _SetLogFileNative = Void Function(Pointer<Void> fptr);
typedef GgwaveSetLogFileDart = void Function(Pointer<Void> fptr);
typedef _GetDefaultParametersNative = NativeGgwaveParameters Function();
typedef GgwaveGetDefaultParametersDart = NativeGgwaveParameters Function();
typedef _InitNative = Int32 Function(NativeGgwaveParameters parameters);
typedef GgwaveInitDart = int Function(NativeGgwaveParameters parameters);
typedef _FreeNative = Void Function(Int32 instance);
typedef GgwaveFreeDart = void Function(int instance);

typedef _EncodeNative = Int32 Function(
  Int32 instance,
  Pointer<Void> payloadBuffer,
  Int32 payloadSize,
  Int32 protocolId,
  Int32 volume,
  Pointer<Void> waveformBuffer,
  Int32 query,
);
typedef GgwaveEncodeDart = int Function(
  int instance,
  Pointer<Void> payloadBuffer,
  int payloadSize,
  int protocolId,
  int volume,
  Pointer<Void> waveformBuffer,
  int query,
);

typedef _NDecodeNative = Int32 Function(
  Int32 instance,
  Pointer<Void> waveformBuffer,
  Int32 waveformSize,
  Pointer<Void> payloadBuffer,
  Int32 payloadSize,
);
typedef GgwaveNDecodeDart = int Function(
  int instance,
  Pointer<Void> waveformBuffer,
  int waveformSize,
  Pointer<Void> payloadBuffer,
  int payloadSize,
);

// Win32 Kernel32 native heap allocator functions (zero external pub dependency).
typedef _GetProcessHeapNative = IntPtr Function();
typedef _GetProcessHeapDart = int Function();
typedef _HeapAllocNative = Pointer<Void> Function(
  IntPtr hHeap,
  Uint32 dwFlags,
  IntPtr dwBytes,
);
typedef _HeapAllocDart = Pointer<Void> Function(
  int hHeap,
  int dwFlags,
  int dwBytes,
);
typedef _HeapFreeNative = Int32 Function(
  IntPtr hHeap,
  Uint32 dwFlags,
  Pointer<Void> lpMem,
);
typedef _HeapFreeDart = int Function(
  int hHeap,
  int dwFlags,
  Pointer<Void> lpMem,
);

// POSIX libc calloc/free fallback for non-Windows targets.
typedef _CallocNative = Pointer<Void> Function(IntPtr count, IntPtr size);
typedef _CallocDart = Pointer<Void> Function(int count, int size);
typedef _LibcFreeNative = Void Function(Pointer<Void> ptr);
typedef _LibcFreeDart = void Function(Pointer<Void> ptr);

const int _heapZeroMemory = 0x00000008;

/// Low-level FFI binding to the compiled native `ggwave` shared library.
class GgwaveNativeBindings {
  GgwaveNativeBindings._(DynamicLibrary lib)
    : setLogFile = lib.lookupFunction<_SetLogFileNative, GgwaveSetLogFileDart>(
        'ggwave_setLogFile',
      ),
      getDefaultParameters = lib.lookupFunction<
        _GetDefaultParametersNative,
        GgwaveGetDefaultParametersDart
      >('ggwave_getDefaultParameters'),
      init = lib.lookupFunction<_InitNative, GgwaveInitDart>('ggwave_init'),
      free = lib.lookupFunction<_FreeNative, GgwaveFreeDart>('ggwave_free'),
      encode = lib.lookupFunction<_EncodeNative, GgwaveEncodeDart>(
        'ggwave_encode',
      ),
      ndecode = lib.lookupFunction<_NDecodeNative, GgwaveNDecodeDart>(
        'ggwave_ndecode',
      ),
      _allocator = _NativeMemoryAllocator.platform() {
    setLogFile(nullptr);
  }

  static GgwaveNativeBindings? _cached;

  /// Loads and caches the native GGWave shared library for the active platform.
  factory GgwaveNativeBindings.open({String? libraryPath}) {
    if (libraryPath == null && _cached != null) {
      return _cached!;
    }
    final lib = _openDynamicLibrary(explicitPath: libraryPath);
    final bindings = GgwaveNativeBindings._(lib);
    if (libraryPath == null) {
      _cached = bindings;
    }
    return bindings;
  }

  final _NativeMemoryAllocator _allocator;

  final GgwaveSetLogFileDart setLogFile;
  final GgwaveGetDefaultParametersDart getDefaultParameters;
  final GgwaveInitDart init;
  final GgwaveFreeDart free;
  final GgwaveEncodeDart encode;
  final GgwaveNDecodeDart ndecode;

  /// Allocates [byteCount] zero-initialized native bytes. Caller must [freeMemory].
  Pointer<Uint8> allocateZeroed(int byteCount) =>
      _allocator.allocateZeroed(byteCount);

  /// Releases native memory allocated via [allocateZeroed].
  void freeMemory(Pointer<Void> ptr) => _allocator.free(ptr);

  /// Copies Dart [bytes] into newly allocated native memory (null-safe for empty).
  Pointer<Uint8> copyToNative(Uint8List bytes) {
    final len = bytes.isEmpty ? 1 : bytes.length;
    final ptr = allocateZeroed(len);
    if (bytes.isNotEmpty) {
      ptr.asTypedList(bytes.length).setAll(0, bytes);
    }
    return ptr;
  }

  /// Copies Dart float32 [samples] into newly allocated native memory.
  Pointer<Uint8> copyFloat32ToNative(Float32List samples) {
    final byteLen = samples.length * Float32List.bytesPerElement;
    final allocLen = byteLen <= 0 ? 4 : byteLen;
    final ptr = allocateZeroed(allocLen);
    if (samples.isNotEmpty) {
      ptr.cast<Float>().asTypedList(samples.length).setAll(0, samples);
    }
    return ptr;
  }

  /// Resolves ordered native GGWave library search paths for [operatingSystem].
  static List<String> libraryCandidatesFor({
    required String operatingSystem,
    String? executablePath,
    String? currentDirectory,
  }) {
    final sep = operatingSystem == 'windows' ? '\\' : '/';
    final exeDir = executablePath != null && executablePath.trim().isNotEmpty
        ? File(executablePath).parent.path
        : File(Platform.resolvedExecutable).parent.path;
    final cwd = currentDirectory ?? Directory.current.path;

    return switch (operatingSystem) {
      'windows' => <String>[
        '$exeDir${sep}ggwave.dll',
        '$cwd${sep}build${sep}windows${sep}x64${sep}runner${sep}Release${sep}ggwave.dll',
        '$cwd${sep}build${sep}windows${sep}x64${sep}runner${sep}Profile${sep}ggwave.dll',
        '$cwd${sep}build${sep}windows${sep}x64${sep}runner${sep}Debug${sep}ggwave.dll',
        '$cwd${sep}build${sep}windows${sep}x64${sep}ggwave${sep}Release${sep}ggwave.dll',
        '$cwd${sep}build${sep}windows${sep}x64${sep}ggwave${sep}Profile${sep}ggwave.dll',
        '$cwd${sep}build${sep}windows${sep}x64${sep}ggwave${sep}Debug${sep}ggwave.dll',
        '$cwd${sep}native${sep}ggwave${sep}bin${sep}windows${sep}ggwave.dll',
        'ggwave.dll',
      ],
      'android' => <String>[
        'libggwave.so',
        '$exeDir${sep}libggwave.so',
      ],
      'linux' => <String>[
        '$exeDir${sep}lib${sep}libggwave.so',
        '$exeDir${sep}libggwave.so',
        'libggwave.so',
      ],
      'macos' => <String>[
        '${File(exeDir).parent.path}/Frameworks/libggwave.dylib',
        '${File(exeDir).parent.path}/Frameworks/ggwave.framework/ggwave',
        'libggwave.dylib',
      ],
      'ios' => <String>[
        '$exeDir/Frameworks/ggwave.framework/ggwave',
        'ggwave.framework/ggwave',
        'libggwave.dylib',
      ],
      _ => const <String>[],
    };
  }

  /// Selects and opens the native GGWave library for [operatingSystem].
  /// Injectable [openByPath], [openProcess], and [fileExists] hooks allow
  /// deterministic cross-platform testing without loading foreign binaries.
  static DynamicLibrary openDynamicLibraryForPlatform({
    String? explicitPath,
    String? operatingSystem,
    String? executablePath,
    String? currentDirectory,
    DynamicLibrary Function(String path)? openByPath,
    DynamicLibrary Function()? openProcess,
    bool Function(String path)? fileExists,
  }) {
    final openPath = openByPath ?? DynamicLibrary.open;
    final openProc = openProcess ?? DynamicLibrary.process;
    final exists = fileExists ?? ((String p) => File(p).existsSync());

    if (explicitPath != null) {
      try {
        return openPath(explicitPath);
      } catch (e) {
        throw GgwaveUnavailableException(
          'Failed to load GGWave library from "$explicitPath": $e',
        );
      }
    }

    final os = operatingSystem ?? Platform.operatingSystem;
    if (os == 'ios' || os == 'macos') {
      final errors = <String>[];
      try {
        final proc = openProc();
        if (proc.providesSymbol('ggwave_getDefaultParameters')) {
          return proc;
        }
        errors.add('process (ggwave symbols not statically linked)');
      } catch (e) {
        errors.add('process ($e)');
      }
      for (final path in libraryCandidatesFor(
        operatingSystem: os,
        executablePath: executablePath,
        currentDirectory: currentDirectory,
      )) {
        final isBareLibraryName = !path.contains('/') && !path.contains('\\');
        if (!isBareLibraryName && !exists(path)) {
          continue;
        }
        try {
          return openPath(path);
        } catch (e) {
          errors.add('$path ($e)');
        }
      }
      throw GgwaveUnavailableException(
        'Could not load GGWave on $os: ${errors.join("; ")}',
      );
    }

    final candidates = libraryCandidatesFor(
      operatingSystem: os,
      executablePath: executablePath,
      currentDirectory: currentDirectory,
    );
    if (candidates.isEmpty) {
      throw GgwaveUnavailableException(
        'GGWave native backend is not configured for $os.',
      );
    }

    final errors = <String>[];
    for (final path in candidates) {
      final isBareLibraryName = !path.contains('/') && !path.contains('\\');
      if (!isBareLibraryName && !exists(path)) {
        continue;
      }
      try {
        return openPath(path);
      } catch (e) {
        errors.add('$path ($e)');
      }
    }

    throw GgwaveUnavailableException(
      'Could not load native GGWave library for $os '
      '(searched ${candidates.join(", ")}). Errors: ${errors.join("; ")}',
    );
  }

  static DynamicLibrary _openDynamicLibrary({String? explicitPath}) {
    return openDynamicLibraryForPlatform(explicitPath: explicitPath);
  }
}

class _NativeMemoryAllocator {
  _NativeMemoryAllocator._({
    required this.allocateZeroed,
    required this.free,
  });

  factory _NativeMemoryAllocator.platform() {
    if (Platform.isWindows) {
      final kernel32 = DynamicLibrary.open('kernel32.dll');
      final getProcessHeap = kernel32
          .lookupFunction<_GetProcessHeapNative, _GetProcessHeapDart>(
        'GetProcessHeap',
      );
      final heapAlloc = kernel32
          .lookupFunction<_HeapAllocNative, _HeapAllocDart>('HeapAlloc');
      final heapFree = kernel32
          .lookupFunction<_HeapFreeNative, _HeapFreeDart>('HeapFree');
      final heap = getProcessHeap();
      return _NativeMemoryAllocator._(
        allocateZeroed: (int byteCount) {
          final size = byteCount <= 0 ? 1 : byteCount;
          final ptr = heapAlloc(heap, _heapZeroMemory, size);
          if (ptr == nullptr) {
            throw GgwaveException('HeapAlloc($size) returned nullptr.');
          }
          return ptr.cast<Uint8>();
        },
        free: (Pointer<Void> ptr) {
          if (ptr != nullptr) {
            heapFree(heap, 0, ptr);
          }
        },
      );
    }

    DynamicLibrary libc;
    if (Platform.isAndroid) {
      try {
        libc = DynamicLibrary.open('libc.so');
      } catch (_) {
        libc = DynamicLibrary.process();
      }
    } else {
      libc = DynamicLibrary.process();
    }
    final callocFn = libc.lookupFunction<_CallocNative, _CallocDart>('calloc');
    final freeFn =
        libc.lookupFunction<_LibcFreeNative, _LibcFreeDart>('free');
    return _NativeMemoryAllocator._(
      allocateZeroed: (int byteCount) {
        final size = byteCount <= 0 ? 1 : byteCount;
        final ptr = callocFn(size, 1);
        if (ptr == nullptr) {
          throw GgwaveException('calloc($size) returned nullptr.');
        }
        return ptr.cast<Uint8>();
      },
      free: (Pointer<Void> ptr) {
        if (ptr != nullptr) {
          freeFn(ptr);
        }
      },
    );
  }

  final Pointer<Uint8> Function(int byteCount) allocateZeroed;
  final void Function(Pointer<Void> ptr) free;
}
