import 'dart:ffi';
import 'dart:io' show Platform;
import 'dart:isolate';

final class _OpenFileNameW extends Struct {
  @Uint32()
  external int lStructSize;
  @IntPtr()
  external int hwndOwner;
  @IntPtr()
  external int hInstance;
  external Pointer<Uint16> lpstrFilter;
  external Pointer<Uint16> lpstrCustomFilter;
  @Uint32()
  external int nMaxCustFilter;
  @Uint32()
  external int nFilterIndex;
  external Pointer<Uint16> lpstrFile;
  @Uint32()
  external int nMaxFile;
  external Pointer<Uint16> lpstrFileTitle;
  @Uint32()
  external int nMaxFileTitle;
  external Pointer<Uint16> lpstrInitialDir;
  external Pointer<Uint16> lpstrTitle;
  @Uint32()
  external int flags;
  @Uint16()
  external int nFileOffset;
  @Uint16()
  external int nFileExtension;
  external Pointer<Uint16> lpstrDefExt;
  @IntPtr()
  external int lCustData;
  external Pointer<Void> lpfnHook;
  external Pointer<Uint16> lpTemplateName;
  external Pointer<Void> pvReserved;
  @Uint32()
  external int dwReserved;
  @Uint32()
  external int flagsEx;
}

/// Opens a native Windows file-selection dialog (`comdlg32.dll!GetOpenFileNameW`)
/// inside a background isolate without blocking the Flutter UI thread or
/// modifying the process working directory.
Future<String?> pickFileWithSystemDialog() {
  if (!Platform.isWindows) {
    throw UnsupportedError(
      'Native file selection dialog is currently implemented for Windows only.',
    );
  }
  return Isolate.run(
    () => _openFileBlockingWindows(
      filterText: 'All Files (*.*)\x00*.*\x00\x00',
      titleText: 'Select file to transmit via ChirpDrop\x00',
    ),
  );
}

/// Opens a native Windows image-selection dialog filtered to JPG/PNG/WEBP/GIF
/// inside a background isolate without modifying image bytes or metadata.
Future<String?> pickImageWithSystemDialog() {
  if (!Platform.isWindows) {
    throw UnsupportedError(
      'Native image selection dialog is currently implemented for Windows only.',
    );
  }
  return Isolate.run(
    () => _openFileBlockingWindows(
      filterText:
          'Images (*.jpg;*.jpeg;*.png;*.webp;*.gif)\x00*.jpg;*.jpeg;*.png;*.webp;*.gif\x00'
          'All Files (*.*)\x00*.*\x00\x00',
      titleText: 'Select image to transmit via ChirpDrop\x00',
    ),
  );
}

String? _openFileBlockingWindows({
  required String filterText,
  required String titleText,
}) {
  final k32 = DynamicLibrary.open('kernel32.dll');
  final comdlg = DynamicLibrary.open('comdlg32.dll');

  final getProcessHeap = k32.lookupFunction<
    Pointer<Void> Function(),
    Pointer<Void> Function()
  >('GetProcessHeap');
  final heapAlloc = k32.lookupFunction<
    Pointer<Void> Function(Pointer<Void>, Uint32, IntPtr),
    Pointer<Void> Function(Pointer<Void>, int, int)
  >('HeapAlloc');
  final heapFree = k32.lookupFunction<
    Int32 Function(Pointer<Void>, Uint32, Pointer<Void>),
    int Function(Pointer<Void>, int, Pointer<Void>)
  >('HeapFree');
  final getOpenFileNameW = comdlg.lookupFunction<
    Int32 Function(Pointer<_OpenFileNameW>),
    int Function(Pointer<_OpenFileNameW>)
  >('GetOpenFileNameW');

  const heapZeroMemory = 0x00000008;
  const maxFileChars = 2048;
  const ofnNoChangeDir = 0x00000008;
  const ofnPathMustExist = 0x00000800;
  const ofnFileMustExist = 0x00001000;

  final heap = getProcessHeap();
  final ofn = heapAlloc(
    heap,
    heapZeroMemory,
    sizeOf<_OpenFileNameW>(),
  ).cast<_OpenFileNameW>();
  final fileBuf = heapAlloc(
    heap,
    heapZeroMemory,
    maxFileChars * 2,
  ).cast<Uint16>();

  final filterBuf = heapAlloc(
    heap,
    heapZeroMemory,
    filterText.length * 2,
  ).cast<Uint16>();
  for (int i = 0; i < filterText.length; i++) {
    filterBuf[i] = filterText.codeUnitAt(i);
  }

  final titleBuf = heapAlloc(
    heap,
    heapZeroMemory,
    titleText.length * 2,
  ).cast<Uint16>();
  for (int i = 0; i < titleText.length; i++) {
    titleBuf[i] = titleText.codeUnitAt(i);
  }

  try {
    ofn.ref
      ..lStructSize = sizeOf<_OpenFileNameW>()
      ..hwndOwner = 0
      ..lpstrFilter = filterBuf
      ..nFilterIndex = 1
      ..lpstrFile = fileBuf
      ..nMaxFile = maxFileChars
      ..lpstrTitle = titleBuf
      ..flags = ofnNoChangeDir | ofnPathMustExist | ofnFileMustExist;

    final ok = getOpenFileNameW(ofn);
    if (ok == 0) {
      return null;
    }

    final codes = <int>[];
    for (int i = 0; i < maxFileChars; i++) {
      final c = fileBuf[i];
      if (c == 0) break;
      codes.add(c);
    }
    return codes.isEmpty ? null : String.fromCharCodes(codes);
  } finally {
    heapFree(heap, 0, ofn.cast());
    heapFree(heap, 0, fileBuf.cast());
    heapFree(heap, 0, filterBuf.cast());
    heapFree(heap, 0, titleBuf.cast());
  }
}
