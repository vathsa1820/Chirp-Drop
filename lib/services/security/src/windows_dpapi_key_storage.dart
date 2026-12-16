import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import '../chirp_crypto.dart';

const int _cryptProtectUiForbidden = 0x01;
const int _heapZeroMemory = 0x00000008;

final class _DataBlob extends Struct {
  @Uint32()
  external int cbData;
  external Pointer<Uint8> pbData;
}

typedef _CryptProtectDataNative =
    Int32 Function(
      Pointer<_DataBlob> pDataIn,
      Pointer<Uint16> szDataDescr,
      Pointer<_DataBlob> pOptionalEntropy,
      Pointer<Void> pvReserved,
      Pointer<Void> pPromptStruct,
      Uint32 dwFlags,
      Pointer<_DataBlob> pDataOut,
    );
typedef _CryptProtectDataDart =
    int Function(
      Pointer<_DataBlob> pDataIn,
      Pointer<Uint16> szDataDescr,
      Pointer<_DataBlob> pOptionalEntropy,
      Pointer<Void> pvReserved,
      Pointer<Void> pPromptStruct,
      int dwFlags,
      Pointer<_DataBlob> pDataOut,
    );

typedef _CryptUnprotectDataNative =
    Int32 Function(
      Pointer<_DataBlob> pDataIn,
      Pointer<Pointer<Uint16>> ppszDataDescr,
      Pointer<_DataBlob> pOptionalEntropy,
      Pointer<Void> pvReserved,
      Pointer<Void> pPromptStruct,
      Uint32 dwFlags,
      Pointer<_DataBlob> pDataOut,
    );
typedef _CryptUnprotectDataDart =
    int Function(
      Pointer<_DataBlob> pDataIn,
      Pointer<Pointer<Uint16>> ppszDataDescr,
      Pointer<_DataBlob> pOptionalEntropy,
      Pointer<Void> pvReserved,
      Pointer<Void> pPromptStruct,
      int dwFlags,
      Pointer<_DataBlob> pDataOut,
    );

typedef _GetProcessHeapNative = IntPtr Function();
typedef _GetProcessHeapDart = int Function();

typedef _HeapAllocNative =
    Pointer<Void> Function(IntPtr hHeap, Uint32 dwFlags, IntPtr dwBytes);
typedef _HeapAllocDart =
    Pointer<Void> Function(int hHeap, int dwFlags, int dwBytes);

typedef _HeapFreeNative =
    Int32 Function(IntPtr hHeap, Uint32 dwFlags, Pointer<Void> lpMem);
typedef _HeapFreeDart = int Function(int hHeap, int dwFlags, Pointer<Void> lpMem);

typedef _LocalFreeNative = Pointer<Void> Function(Pointer<Void> hMem);
typedef _LocalFreeDart = Pointer<Void> Function(Pointer<Void> hMem);

/// Windows DPAPI-backed secret protector using `crypt32.dll`
/// (`CryptProtectData` / `CryptUnprotectData`) with per-user OS master keys.
class WindowsDpapiBackend {
  WindowsDpapiBackend._() {
    _crypt32 = DynamicLibrary.open('crypt32.dll');
    _kernel32 = DynamicLibrary.open('kernel32.dll');

    _cryptProtectData = _crypt32
        .lookupFunction<_CryptProtectDataNative, _CryptProtectDataDart>(
          'CryptProtectData',
        );
    _cryptUnprotectData = _crypt32
        .lookupFunction<_CryptUnprotectDataNative, _CryptUnprotectDataDart>(
          'CryptUnprotectData',
        );
    _getProcessHeap = _kernel32
        .lookupFunction<_GetProcessHeapNative, _GetProcessHeapDart>(
          'GetProcessHeap',
        );
    _heapAlloc = _kernel32.lookupFunction<_HeapAllocNative, _HeapAllocDart>(
      'HeapAlloc',
    );
    _heapFree = _kernel32.lookupFunction<_HeapFreeNative, _HeapFreeDart>(
      'HeapFree',
    );
    _localFree = _kernel32.lookupFunction<_LocalFreeNative, _LocalFreeDart>(
      'LocalFree',
    );
  }

  static WindowsDpapiBackend? _instance;
  static WindowsDpapiBackend get instance {
    if (!Platform.isWindows) {
      throw UnsupportedError('WindowsDpapiBackend requires Windows OS.');
    }
    return _instance ??= WindowsDpapiBackend._();
  }

  late final DynamicLibrary _crypt32;
  late final DynamicLibrary _kernel32;
  late final _CryptProtectDataDart _cryptProtectData;
  late final _CryptUnprotectDataDart _cryptUnprotectData;
  late final _GetProcessHeapDart _getProcessHeap;
  late final _HeapAllocDart _heapAlloc;
  late final _HeapFreeDart _heapFree;
  late final _LocalFreeDart _localFree;

  static final Uint8List _appEntropy = Uint8List.fromList(
    utf8.encode('ChirpDrop2-DPAPI-KeyStore-v2'),
  );

  Pointer<Uint8> _allocAndCopy(int heap, Uint8List bytes) {
    final len = bytes.isEmpty ? 1 : bytes.length;
    final ptr = _heapAlloc(heap, _heapZeroMemory, len).cast<Uint8>();
    if (ptr == nullptr) {
      throw const ChirpSecurityException('Windows HeapAlloc failed.');
    }
    if (bytes.isNotEmpty) {
      ptr.asTypedList(bytes.length).setAll(0, bytes);
    }
    return ptr;
  }

  void _zeroAndFree(int heap, Pointer<Uint8> ptr, int len) {
    if (ptr == nullptr) return;
    if (len > 0) {
      ptr.asTypedList(len).fillRange(0, len, 0);
    }
    _heapFree(heap, 0, ptr.cast<Void>());
  }

  Uint8List protect(Uint8List plaintext) {
    final heap = _getProcessHeap();
    final inBlob = _heapAlloc(heap, _heapZeroMemory, sizeOf<_DataBlob>())
        .cast<_DataBlob>();
    final entropyBlob = _heapAlloc(heap, _heapZeroMemory, sizeOf<_DataBlob>())
        .cast<_DataBlob>();
    final outBlob = _heapAlloc(heap, _heapZeroMemory, sizeOf<_DataBlob>())
        .cast<_DataBlob>();
    Pointer<Uint8> inPtr = nullptr.cast<Uint8>();
    Pointer<Uint8> entropyPtr = nullptr.cast<Uint8>();

    try {
      inPtr = _allocAndCopy(heap, plaintext);
      entropyPtr = _allocAndCopy(heap, _appEntropy);

      inBlob.ref.cbData = plaintext.length;
      inBlob.ref.pbData = inPtr;
      entropyBlob.ref.cbData = _appEntropy.length;
      entropyBlob.ref.pbData = entropyPtr;

      final ok = _cryptProtectData(
        inBlob,
        nullptr,
        entropyBlob,
        nullptr,
        nullptr,
        _cryptProtectUiForbidden,
        outBlob,
      );
      if (ok == 0 || outBlob.ref.pbData == nullptr) {
        throw const ChirpSecurityException(
          'Windows DPAPI CryptProtectData failed.',
        );
      }
      final protectedBytes = Uint8List.fromList(
        outBlob.ref.pbData.asTypedList(outBlob.ref.cbData),
      );
      return protectedBytes;
    } finally {
      if (outBlob != nullptr && outBlob.ref.pbData != nullptr) {
        _localFree(outBlob.ref.pbData.cast<Void>());
      }
      _zeroAndFree(heap, inPtr, plaintext.length);
      _zeroAndFree(heap, entropyPtr, _appEntropy.length);
      if (inBlob != nullptr) _heapFree(heap, 0, inBlob.cast<Void>());
      if (entropyBlob != nullptr) _heapFree(heap, 0, entropyBlob.cast<Void>());
      if (outBlob != nullptr) _heapFree(heap, 0, outBlob.cast<Void>());
    }
  }

  Uint8List unprotect(Uint8List protectedBytes) {
    if (protectedBytes.isEmpty) {
      throw const ChirpSecurityException('DPAPI blob must not be empty.');
    }
    final heap = _getProcessHeap();
    final inBlob = _heapAlloc(heap, _heapZeroMemory, sizeOf<_DataBlob>())
        .cast<_DataBlob>();
    final entropyBlob = _heapAlloc(heap, _heapZeroMemory, sizeOf<_DataBlob>())
        .cast<_DataBlob>();
    final outBlob = _heapAlloc(heap, _heapZeroMemory, sizeOf<_DataBlob>())
        .cast<_DataBlob>();
    Pointer<Uint8> inPtr = nullptr.cast<Uint8>();
    Pointer<Uint8> entropyPtr = nullptr.cast<Uint8>();

    try {
      inPtr = _allocAndCopy(heap, protectedBytes);
      entropyPtr = _allocAndCopy(heap, _appEntropy);

      inBlob.ref.cbData = protectedBytes.length;
      inBlob.ref.pbData = inPtr;
      entropyBlob.ref.cbData = _appEntropy.length;
      entropyBlob.ref.pbData = entropyPtr;

      final ok = _cryptUnprotectData(
        inBlob,
        nullptr,
        entropyBlob,
        nullptr,
        nullptr,
        _cryptProtectUiForbidden,
        outBlob,
      );
      if (ok == 0 || outBlob.ref.pbData == nullptr) {
        throw const ChirpSecurityException(
          'Windows DPAPI CryptUnprotectData failed (blob corrupted or wrong user).',
        );
      }
      final clear = Uint8List.fromList(
        outBlob.ref.pbData.asTypedList(outBlob.ref.cbData),
      );
      outBlob.ref.pbData.asTypedList(outBlob.ref.cbData).fillRange(
        0,
        outBlob.ref.cbData,
        0,
      );
      return clear;
    } finally {
      if (outBlob != nullptr && outBlob.ref.pbData != nullptr) {
        _localFree(outBlob.ref.pbData.cast<Void>());
      }
      _zeroAndFree(heap, inPtr, protectedBytes.length);
      _zeroAndFree(heap, entropyPtr, _appEntropy.length);
      if (inBlob != nullptr) _heapFree(heap, 0, inBlob.cast<Void>());
      if (entropyBlob != nullptr) _heapFree(heap, 0, entropyBlob.cast<Void>());
      if (outBlob != nullptr) _heapFree(heap, 0, outBlob.cast<Void>());
    }
  }
}
