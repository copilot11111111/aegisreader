import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';
import 'package:ffi/ffi.dart';
import '../models/extracted_device.dart';

final class _FileTime extends Struct {
  @Uint32()
  external int dwLowDateTime;

  @Uint32()
  external int dwHighDateTime;
}

final class _CredentialW extends Struct {
  @Uint32()
  external int flags;

  @Uint32()
  external int type;

  external Pointer<Utf16> targetName;
  external Pointer<Utf16> comment;
  external _FileTime lastWritten;

  @Uint32()
  external int credentialBlobSize;

  external Pointer<Uint8> credentialBlob;

  @Uint32()
  external int persist;

  @Uint32()
  external int attributeCount;

  external Pointer<Void> attributes;
  external Pointer<Utf16> targetAlias;
  external Pointer<Utf16> userName;
}

typedef _CredReadWNative = Int32 Function(
  Pointer<Utf16> targetName,
  Uint32 type,
  Uint32 flags,
  Pointer<Pointer<_CredentialW>> credential,
);

typedef _CredReadWDart = int Function(
  Pointer<Utf16> targetName,
  int type,
  int flags,
  Pointer<Pointer<_CredentialW>> credential,
);

typedef _CredFreeNative = Void Function(Pointer<Void> buffer);
typedef _CredFreeDart = void Function(Pointer<Void> buffer);

/// 네트워크 요청 없이 로컬에서 Device ID 추출
class RidiSettingsDecryptor {
  static const int headerLength = 256;
  static const int signature = 0x64617461;
  static const int checksumOffset = 108;
  static const int checksumLength = 40;
  static const String legacyKey = 'dkdlfeksdkanzlsksjgdjdiwl';
  static const String windowsCredentialTarget = 'com.ridi.books/global';
  static const String macKeychainService = 'com.ridi.books';
  static const String macKeychainAccount = 'global';

  static const int _credTypeGeneric = 1;
  static const int _mask32 = 0xFFFFFFFF;
  static const List<int> _rcon = [0, 1, 2, 4, 8, 16, 32, 64, 128, 27, 54];

  static Uint8List? _sbox;
  static Uint8List? _invSbox;
  static Uint32List? _invSubMix0;
  static Uint32List? _invSubMix1;
  static Uint32List? _invSubMix2;
  static Uint32List? _invSubMix3;

  static void _ensureAesTables() {
    if (_sbox != null) return;

    final sbox = Uint8List(256);
    final invSbox = Uint8List(256);
    final invSubMix0 = Uint32List(256);
    final invSubMix1 = Uint32List(256);
    final invSubMix2 = Uint32List(256);
    final invSubMix3 = Uint32List(256);

    final d = Uint16List(256);
    for (int i = 0; i < 256; i++) {
      d[i] = i < 128 ? (i << 1) : ((i << 1) ^ 0x11b);
    }

    int x = 0;
    int xi = 0;
    for (int i = 0; i < 256; i++) {
      int sx = xi ^ (xi << 1) ^ (xi << 2) ^ (xi << 3) ^ (xi << 4);
      sx = ((sx >>> 8) ^ (sx & 0xff) ^ 0x63) & 0xff;
      sbox[x] = sx;
      invSbox[sx] = x;

      final x2 = d[x];
      final x4 = d[x2];
      final x8 = d[x4];

      final t = ((x8 * 0x1010101) ^
              (x4 * 0x10001) ^
              (x2 * 0x101) ^
              (x * 0x1010100)) &
          _mask32;
      invSubMix0[sx] = (((t << 24) | (t >>> 8)) & _mask32);
      invSubMix1[sx] = (((t << 16) | (t >>> 16)) & _mask32);
      invSubMix2[sx] = (((t << 8) | (t >>> 24)) & _mask32);
      invSubMix3[sx] = t;

      if (x == 0) {
        x = xi = 1;
      } else {
        x = x2 ^ d[d[d[x8 ^ x2]]];
        xi ^= d[d[xi]];
      }
    }

    _sbox = sbox;
    _invSbox = invSbox;
    _invSubMix0 = invSubMix0;
    _invSubMix1 = invSubMix1;
    _invSubMix2 = invSubMix2;
    _invSubMix3 = invSubMix3;
  }

  /// 리디북스 암호화 datastore 파일 헤더("data", version 1..4) 여부를 메모리 바이트로 확인합니다.
  static bool isRidiDatastoreFile(Uint8List bytes) {
    if (bytes.length < headerLength) return false;
    final view = ByteData.sublistView(bytes);
    final sig = view.getUint32(0, Endian.big);
    final ver = view.getUint32(4, Endian.big);
    return sig == signature && ver >= 1 && ver <= 4;
  }

  /// 리디북스 암호화 datastore 파일 여부를 파일 앞부분만 읽어 확인합니다.
  static Future<bool> isRidiDatastoreFilePath(String filePath) async {
    RandomAccessFile? raf;
    try {
      final file = File(filePath);
      if (!await file.exists()) return false;
      raf = await file.open(mode: FileMode.read);
      final len = await raf.length();
      if (len < headerLength) return false;
      final header = await raf.read(8);
      if (header.length < 8) return false;
      final view = ByteData.sublistView(header);
      final sig = view.getUint32(0, Endian.big);
      final ver = view.getUint32(4, Endian.big);
      return sig == signature && ver >= 1 && ver <= 4;
    } catch (_) {
      return false;
    } finally {
      try {
        await raf?.close();
      } catch (_) {}
    }
  }

  static int _rotl32(int value, int shift) {
    final v = value & _mask32;
    return (((v << shift) | (v >>> (32 - shift))) & _mask32);
  }

  /// 순수 Dart RFC 3174 SHA-1 구현 (40자리 소문자 hex 반환)
  static String sha1Hex(Uint8List data) {
    final msgLen = data.length;
    final bitLen = msgLen * 8;
    final zeroPadLen = (55 - (msgLen % 64) + 64) % 64;
    final totalLen = msgLen + 1 + zeroPadLen + 8;

    final padded = Uint8List(totalLen);
    padded.setRange(0, msgLen, data);
    padded[msgLen] = 0x80;

    final lenView = ByteData.sublistView(padded, totalLen - 8, totalLen);
    lenView.setUint32(0, (bitLen ~/ 0x100000000) & _mask32, Endian.big);
    lenView.setUint32(4, bitLen & _mask32, Endian.big);

    int h0 = 0x67452301;
    int h1 = 0xEFCDAB89;
    int h2 = 0x98BADCFE;
    int h3 = 0x10325476;
    int h4 = 0xC3D2E1F0;

    final w = Uint32List(80);
    final blockView = ByteData.sublistView(padded);

    for (int offset = 0; offset < totalLen; offset += 64) {
      for (int i = 0; i < 16; i++) {
        w[i] = blockView.getUint32(offset + i * 4, Endian.big);
      }
      for (int i = 16; i < 80; i++) {
        w[i] = _rotl32(w[i - 3] ^ w[i - 8] ^ w[i - 14] ^ w[i - 16], 1);
      }

      int a = h0;
      int b = h1;
      int c = h2;
      int d = h3;
      int e = h4;

      for (int i = 0; i < 80; i++) {
        int f;
        int k;
        if (i < 20) {
          f = ((b & c) | ((~b & _mask32) & d)) & _mask32;
          k = 0x5A827999;
        } else if (i < 40) {
          f = (b ^ c ^ d) & _mask32;
          k = 0x6ED9EBA1;
        } else if (i < 60) {
          f = ((b & c) | (b & d) | (c & d)) & _mask32;
          k = 0x8F1BBCDC;
        } else {
          f = (b ^ c ^ d) & _mask32;
          k = 0xCA62C1D6;
        }

        final temp = (_rotl32(a, 5) + f + e + k + w[i]) & _mask32;
        e = d;
        d = c;
        c = _rotl32(b, 30);
        b = a;
        a = temp;
      }

      h0 = (h0 + a) & _mask32;
      h1 = (h1 + b) & _mask32;
      h2 = (h2 + c) & _mask32;
      h3 = (h3 + d) & _mask32;
      h4 = (h4 + e) & _mask32;
    }

    String toHex8(int v) => v.toRadixString(16).padLeft(8, '0');
    return '${toHex8(h0)}${toHex8(h1)}${toHex8(h2)}${toHex8(h3)}${toHex8(h4)}';
  }

  /// CryptoJS 호환 키 패딩:
  /// UTF-8 바이트 길이가 16의 배수가 아닐 때만 PKCS7 패딩(16바이트 단위)을 적용합니다.
  /// (예: 36바이트 UUID -> 48바이트, 25바이트 레거시 키 -> 32바이트, 16바이트 -> 16바이트)
  static Uint8List padCryptoJsUtf8Key(String keyStr) {
    final raw = Uint8List.fromList(utf8.encode(keyStr));
    if (raw.length % 16 == 0) {
      return raw;
    }
    final pad = 16 - (raw.length % 16);
    final padded = Uint8List(raw.length + pad);
    padded.setRange(0, raw.length, raw);
    for (int i = raw.length; i < padded.length; i++) {
      padded[i] = pad;
    }
    return padded;
  }

  /// CryptoJS AES-ECB(비표준 48바이트 18라운드 Rijndael 키 포함) 복호화 + PKCS7 언패딩
  static Uint8List decryptCryptoJsAesEcb(
    Uint8List ciphertext,
    Uint8List paddedKeyBytes,
  ) {
    if (ciphertext.isEmpty || ciphertext.length % 16 != 0) {
      throw const FormatException('암호문 길이가 16바이트 블록의 배수가 아닙니다.');
    }
    if (paddedKeyBytes.length < 16 || paddedKeyBytes.length % 4 != 0) {
      throw const FormatException('복호화 키 길이가 올바르지 않습니다.');
    }

    _ensureAesTables();
    final sbox = _sbox!;
    final invSbox = _invSbox!;
    final invSubMix0 = _invSubMix0!;
    final invSubMix1 = _invSubMix1!;
    final invSubMix2 = _invSubMix2!;
    final invSubMix3 = _invSubMix3!;

    final keySize = paddedKeyBytes.length ~/ 4;
    final keyView = ByteData.sublistView(paddedKeyBytes);
    final keyWords = Uint32List(keySize);
    for (int i = 0; i < keySize; i++) {
      keyWords[i] = keyView.getUint32(i * 4, Endian.big);
    }

    final nRounds = keySize + 6;
    final ksRows = (nRounds + 1) * 4;
    final keySchedule = Uint32List(ksRows);

    for (int ksRow = 0; ksRow < ksRows; ksRow++) {
      if (ksRow < keySize) {
        keySchedule[ksRow] = keyWords[ksRow];
      } else {
        int t = keySchedule[ksRow - 1];
        if (ksRow % keySize == 0) {
          t = (((t << 8) | (t >>> 24)) & _mask32);
          t = (((sbox[(t >>> 24) & 0xff] << 24) |
                  (sbox[(t >>> 16) & 0xff] << 16) |
                  (sbox[(t >>> 8) & 0xff] << 8) |
                  sbox[t & 0xff]) &
              _mask32);
          final rconIdx = ksRow ~/ keySize;
          final rconVal = rconIdx < _rcon.length ? _rcon[rconIdx] : 0;
          t = (t ^ ((rconVal << 24) & _mask32)) & _mask32;
        } else if (keySize > 6 && ksRow % keySize == 4) {
          t = (((sbox[(t >>> 24) & 0xff] << 24) |
                  (sbox[(t >>> 16) & 0xff] << 16) |
                  (sbox[(t >>> 8) & 0xff] << 8) |
                  sbox[t & 0xff]) &
              _mask32);
        }
        keySchedule[ksRow] = (keySchedule[ksRow - keySize] ^ t) & _mask32;
      }
    }

    final invKeySchedule = Uint32List(ksRows);
    for (int invKsRow = 0; invKsRow < ksRows; invKsRow++) {
      final ksRow = ksRows - invKsRow;
      final t = (invKsRow % 4 != 0) ? keySchedule[ksRow] : keySchedule[ksRow - 4];
      if (invKsRow < 4 || ksRow <= 4) {
        invKeySchedule[invKsRow] = t;
      } else {
        invKeySchedule[invKsRow] = (invSubMix0[sbox[(t >>> 24) & 0xff]] ^
                invSubMix1[sbox[(t >>> 16) & 0xff]] ^
                invSubMix2[sbox[(t >>> 8) & 0xff]] ^
                invSubMix3[sbox[t & 0xff]]) &
            _mask32;
      }
    }

    final inView = ByteData.sublistView(ciphertext);
    final out = Uint8List(ciphertext.length);
    final outView = ByteData.sublistView(out);

    for (int off = 0; off < ciphertext.length; off += 16) {
      int s0 = (inView.getUint32(off, Endian.big) ^ invKeySchedule[0]) & _mask32;
      int s1 = (inView.getUint32(off + 12, Endian.big) ^ invKeySchedule[1]) & _mask32;
      int s2 = (inView.getUint32(off + 8, Endian.big) ^ invKeySchedule[2]) & _mask32;
      int s3 = (inView.getUint32(off + 4, Endian.big) ^ invKeySchedule[3]) & _mask32;

      int ksRow = 4;
      for (int round = 1; round < nRounds; round++) {
        final t0 = (invSubMix0[(s0 >>> 24) & 0xff] ^
                invSubMix1[(s1 >>> 16) & 0xff] ^
                invSubMix2[(s2 >>> 8) & 0xff] ^
                invSubMix3[s3 & 0xff] ^
                invKeySchedule[ksRow++]) &
            _mask32;
        final t1 = (invSubMix0[(s1 >>> 24) & 0xff] ^
                invSubMix1[(s2 >>> 16) & 0xff] ^
                invSubMix2[(s3 >>> 8) & 0xff] ^
                invSubMix3[s0 & 0xff] ^
                invKeySchedule[ksRow++]) &
            _mask32;
        final t2 = (invSubMix0[(s2 >>> 24) & 0xff] ^
                invSubMix1[(s3 >>> 16) & 0xff] ^
                invSubMix2[(s0 >>> 8) & 0xff] ^
                invSubMix3[s1 & 0xff] ^
                invKeySchedule[ksRow++]) &
            _mask32;
        final t3 = (invSubMix0[(s3 >>> 24) & 0xff] ^
                invSubMix1[(s0 >>> 16) & 0xff] ^
                invSubMix2[(s1 >>> 8) & 0xff] ^
                invSubMix3[s2 & 0xff] ^
                invKeySchedule[ksRow++]) &
            _mask32;
        s0 = t0;
        s1 = t1;
        s2 = t2;
        s3 = t3;
      }

      final f0 = (((invSbox[(s0 >>> 24) & 0xff] << 24) |
                  (invSbox[(s1 >>> 16) & 0xff] << 16) |
                  (invSbox[(s2 >>> 8) & 0xff] << 8) |
                  invSbox[s3 & 0xff]) ^
              invKeySchedule[ksRow++]) &
          _mask32;
      final f1 = (((invSbox[(s1 >>> 24) & 0xff] << 24) |
                  (invSbox[(s2 >>> 16) & 0xff] << 16) |
                  (invSbox[(s3 >>> 8) & 0xff] << 8) |
                  invSbox[s0 & 0xff]) ^
              invKeySchedule[ksRow++]) &
          _mask32;
      final f2 = (((invSbox[(s2 >>> 24) & 0xff] << 24) |
                  (invSbox[(s3 >>> 16) & 0xff] << 16) |
                  (invSbox[(s0 >>> 8) & 0xff] << 8) |
                  invSbox[s1 & 0xff]) ^
              invKeySchedule[ksRow++]) &
          _mask32;
      final f3 = (((invSbox[(s3 >>> 24) & 0xff] << 24) |
                  (invSbox[(s0 >>> 16) & 0xff] << 16) |
                  (invSbox[(s1 >>> 8) & 0xff] << 8) |
                  invSbox[s2 & 0xff]) ^
              invKeySchedule[ksRow++]) &
          _mask32;

      outView.setUint32(off, f0, Endian.big);
      outView.setUint32(off + 4, f3, Endian.big);
      outView.setUint32(off + 8, f2, Endian.big);
      outView.setUint32(off + 12, f1, Endian.big);
    }

    final padLen = out.last;
    if (padLen < 1 || padLen > 16 || padLen > out.length) {
      throw const FormatException('복호화 패딩이 올바르지 않습니다. (키 불일치)');
    }
    for (int i = out.length - padLen; i < out.length; i++) {
      if (out[i] != padLen) {
        throw const FormatException('복호화 패딩이 올바르지 않습니다. (키 불일치)');
      }
    }

    return Uint8List.sublistView(out, 0, out.length - padLen);
  }

  static Uint8List? _readWindowsCredentialFfi(String target) {
    if (!Platform.isWindows) return null;

    final advapi32 = DynamicLibrary.open('advapi32.dll');
    final credReadW = advapi32.lookupFunction<_CredReadWNative, _CredReadWDart>('CredReadW');
    final credFree = advapi32.lookupFunction<_CredFreeNative, _CredFreeDart>('CredFree');

    final targetPtr = target.toNativeUtf16();
    final pCred = calloc<Pointer<_CredentialW>>();
    try {
      final ok = credReadW(targetPtr, _credTypeGeneric, 0, pCred);
      if (ok == 0 || pCred.value == nullptr) {
        return null;
      }
      try {
        final credRef = pCred.value.ref;
        final blobSize = credRef.credentialBlobSize;
        if (blobSize <= 0 || credRef.credentialBlob == nullptr) {
          return null;
        }
        return Uint8List.fromList(credRef.credentialBlob.asTypedList(blobSize));
      } finally {
        credFree(pCred.value.cast<Void>());
      }
    } finally {
      calloc.free(pCred);
      calloc.free(targetPtr);
    }
  }

  static String _encodePowerShellScript(String script) {
    final units = script.codeUnits;
    final bytes = Uint8List(units.length * 2);
    for (int i = 0; i < units.length; i++) {
      bytes[i * 2] = units[i] & 0xFF;
      bytes[i * 2 + 1] = (units[i] >> 8) & 0xFF;
    }
    return base64Encode(bytes);
  }

  static Future<Uint8List?> _readWindowsCredentialPowerShell(String target) async {
    if (!Platform.isWindows) return null;
    try {
      final escapedTarget = target.replaceAll("'", "''");
      final psScript = '''
\$ProgressPreference = 'SilentlyContinue'
\$cs = @'
using System;
using System.Runtime.InteropServices;
public class RidiCredReader {
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    public struct CREDENTIAL {
        public uint Flags;
        public uint Type;
        public string TargetName;
        public string Comment;
        public System.Runtime.InteropServices.ComTypes.FILETIME LastWritten;
        public uint CredentialBlobSize;
        public IntPtr CredentialBlob;
        public uint Persist;
        public uint AttributeCount;
        public IntPtr Attributes;
        public string TargetAlias;
        public string UserName;
    }
    [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    public static extern bool CredRead(string target, uint type, uint reservedFlag, out IntPtr credentialPtr);
    [DllImport("advapi32.dll", SetLastError = true)]
    public static extern void CredFree(IntPtr cred);
    public static string ReadBase64(string target) {
        IntPtr ptr;
        if (!CredRead(target, 1, 0, out ptr)) return null;
        try {
            var cred = (CREDENTIAL)Marshal.PtrToStructure(ptr, typeof(CREDENTIAL));
            if (cred.CredentialBlobSize == 0 || cred.CredentialBlob == IntPtr.Zero) return null;
            byte[] blob = new byte[cred.CredentialBlobSize];
            Marshal.Copy(cred.CredentialBlob, blob, 0, (int)cred.CredentialBlobSize);
            return Convert.ToBase64String(blob);
        } finally {
            CredFree(ptr);
        }
    }
}
'@
Add-Type -TypeDefinition \$cs
\$res = [RidiCredReader]::ReadBase64('$escapedTarget')
if (\$res) { Write-Output \$res }
''';

      final proc = await Process.run(
        'powershell',
        ['-NoProfile', '-NonInteractive', '-EncodedCommand', _encodePowerShellScript(psScript)],
        runInShell: true,
      );
      if (proc.exitCode == 0) {
        final out = proc.stdout.toString().trim();
        if (out.isNotEmpty) {
          return base64Decode(out);
        }
      }
    } catch (_) {}
    return null;
  }

  static String? _decodeCredentialText(String rawText) {
    final trimmed = rawText.replaceAll('\x00', '').trim();
    if (trimmed.isEmpty) return null;

    try {
      final decoded = utf8.decode(base64Decode(trimmed)).trim();
      if (decoded.isNotEmpty) return decoded;
    } catch (_) {}

    return trimmed;
  }

  static String? _decodeWindowsBlob(Uint8List blob) {
    if (blob.isEmpty) return null;

    // 1. UTF-8 (Electron keytar on Windows stores UTF-8 bytes of the Base64 string)
    try {
      final utf8Str = utf8.decode(blob, allowMalformed: false).replaceAll('\x00', '').trim();
      if (utf8Str.isNotEmpty) {
        try {
          final decoded = utf8.decode(base64Decode(utf8Str)).trim();
          if (decoded.isNotEmpty) return decoded;
        } catch (_) {
          // Base64가 아닌 순수 UTF-8 키 문자열인 경우 그대로 사용
          return utf8Str;
        }
      }
    } catch (_) {}

    // 2. UTF-16LE 폴백
    if (blob.length >= 2 && blob.length % 2 == 0) {
      try {
        final units = Uint16List(blob.length ~/ 2);
        final view = ByteData.sublistView(blob);
        for (int i = 0; i < units.length; i++) {
          units[i] = view.getUint16(i * 2, Endian.little);
        }
        final utf16Str = String.fromCharCodes(units).replaceAll('\x00', '').trim();
        final decoded = _decodeCredentialText(utf16Str);
        if (decoded != null && decoded.isNotEmpty) return decoded;
      } catch (_) {}
    }

    // 3. 최후 폴백: allowMalformed UTF-8
    final fallback = utf8.decode(blob, allowMalformed: true).replaceAll('\x00', '').trim();
    return fallback.isNotEmpty ? fallback : null;
  }

  static Future<String?> readRidiGlobalKey() async {
    if (Platform.isWindows) {
      try {
        final ffiBlob = _readWindowsCredentialFfi(windowsCredentialTarget);
        if (ffiBlob != null && ffiBlob.isNotEmpty) {
          final decoded = _decodeWindowsBlob(ffiBlob);
          if (decoded != null && decoded.isNotEmpty) return decoded;
        }
      } catch (_) {}

      final psBlob = await _readWindowsCredentialPowerShell(windowsCredentialTarget);
      if (psBlob != null && psBlob.isNotEmpty) {
        return _decodeWindowsBlob(psBlob);
      }
      return null;
    }

    if (Platform.isMacOS) {
      try {
        final proc = await Process.run(
          '/usr/bin/security',
          ['find-generic-password', '-s', macKeychainService, '-a', macKeychainAccount, '-w'],
        );
        if (proc.exitCode == 0) {
          return _decodeCredentialText(proc.stdout.toString());
        }
      } catch (_) {}
      return null;
    }

    return null;
  }

  /// 메모리상의 바이트를 검증 및 복호화하여 [ExtractedDevice]를 반환합니다.
  static ExtractedDevice? decryptSettingsBytes(
    Uint8List fileBytes, {
    String? globalKeyUtf8,
  }) {
    if (fileBytes.length <= headerLength) {
      throw const FormatException('파일 크기가 올바르지 않습니다.');
    }

    final view = ByteData.sublistView(fileBytes);
    final sig = view.getUint32(0, Endian.big);
    if (sig != signature) {
      throw const FormatException('올바른 파일이 아닙니다. (시그니처 불일치)');
    }

    final version = view.getUint32(4, Endian.big);
    if (version < 1 || version > 4) {
      throw FormatException('지원하지 않는 스키마 버전($version)입니다.');
    }

    final ciphertext = Uint8List.sublistView(fileBytes, headerLength);
    if (ciphertext.isEmpty || ciphertext.length % 16 != 0) {
      throw const FormatException('암호문 길이가 올바르지 않습니다.');
    }

    final expectedChecksum = utf8
        .decode(Uint8List.sublistView(fileBytes, checksumOffset, checksumOffset + checksumLength),
            allowMalformed: true)
        .trim()
        .toLowerCase();
    final actualChecksum = sha1Hex(ciphertext);
    if (expectedChecksum != actualChecksum) {
      throw const FormatException('무결성(SHA-1) 검증에 실패했습니다.');
    }

    final String? effectiveKey = version < 4 ? legacyKey : globalKeyUtf8;
    if (effectiveKey == null || effectiveKey.isEmpty) {
      throw Exception(
        'OS 자격 증명 저장소($windowsCredentialTarget)에서 복호화 키를 찾을 수 없습니다.\n'
        '리디북스 앱에 로그인된 상태인지 확인하거나 [파일 직접 선택]으로 scope_v2.json을 선택해 주세요.',
      );
    }

    final paddedKey = padCryptoJsUtf8Key(effectiveKey);
    final plainBytes = decryptCryptoJsAesEcb(ciphertext, paddedKey);
    final plainText = utf8.decode(plainBytes);
    final decodedJson = jsonDecode(plainText);
    if (decodedJson is! Map) {
      throw const FormatException('복호화된 JSON 형식이 올바르지 않습니다.');
    }

    final Map<dynamic, dynamic> dataMap =
        (decodedJson.containsKey('__schema_version__') && decodedJson['data'] is Map)
            ? decodedJson['data'] as Map
            : decodedJson;

    final deviceObj = dataMap['device'];
    if (deviceObj is! Map) {
      return null;
    }

    final deviceId = (deviceObj['deviceId']?.toString() ?? '').trim();
    if (deviceId.isEmpty) {
      return null;
    }

    final rawNick = (deviceObj['deviceNick']?.toString() ?? '').trim();
    final deviceName = rawNick.isNotEmpty ? rawNick : 'PC';

    return ExtractedDevice(
      deviceId: deviceId,
      deviceName: deviceName,
      deviceType: 'PC',
      isAuth: 1,
    );
  }

  /// 로컬 `datastores/global/Settings` 파일 경로에서 직접 Device ID를 복호화하여 추출합니다.
  static Future<List<ExtractedDevice>> extractDeviceFromSettingsFile(
    String settingsPath,
  ) async {
    final file = File(settingsPath);
    if (!await file.exists()) {
      throw Exception('선택한 파일이 존재하지 않습니다: $settingsPath');
    }

    final fileBytes = await file.readAsBytes();
    if (!isRidiDatastoreFile(fileBytes)) {
      throw const FormatException('올바른 파일이 아닙니다.');
    }

    final version = ByteData.sublistView(fileBytes).getUint32(4, Endian.big);
    String? globalKey;
    if (version == 4) {
      globalKey = await readRidiGlobalKey();
    }

    final device = decryptSettingsBytes(fileBytes, globalKeyUtf8: globalKey);
    return device != null ? [device] : [];
  }
}
