import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:jianju/core/services/aes128.dart';

Uint8List _hex(String s) {
  final out = Uint8List(s.length ~/ 2);
  for (var i = 0; i < out.length; i++) {
    out[i] = int.parse(s.substring(i * 2, i * 2 + 2), radix: 16);
  }
  return out;
}

String _toHex(List<int> bytes) =>
    bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();

void main() {
  group('AES-128-CBC 解密', () {
    test('NIST 单块向量（CBC + 零 IV = ECB）', () {
      final key = _hex('000102030405060708090a0b0c0d0e0f');
      final cipher = _hex('69c4e0d86a7b0430d8cdb78070b4c55a');
      final plain = Aes128.decryptCbc(key, Uint8List(16), cipher);
      expect(_toHex(plain), '00112233445566778899aabbccddeeff');
    });

    test('双块 CBC 解密并去除 PKCS7 填充', () {
      final key = _hex('000102030405060708090a0b0c0d0e0f');
      final iv = _hex('101112131415161718191a1b1c1d1e1f');
      final cipher =
          _hex('5ecc188eecfe7208d1031d99c4cea4aea72ab0c235940a8514cf703b4a07bf1c');
      final plain = Aes128.stripPkcs7(Aes128.decryptCbc(key, iv, cipher));
      expect(utf8.decode(plain), 'hello aes-128-cbc world');
    });

    test('非法密钥/IV/密文长度抛出异常', () {
      expect(
        () => Aes128.decryptCbc(List.filled(15, 0), Uint8List(16), _hex('00' * 16)),
        throwsArgumentError,
      );
      expect(
        () => Aes128.decryptCbc(List.filled(16, 0), List.filled(15, 0), _hex('00' * 16)),
        throwsArgumentError,
      );
      expect(
        () => Aes128.decryptCbc(
            List.filled(16, 0), Uint8List(16), List.filled(15, 0)),
        throwsFormatException,
      );
    });

    test('无合法 PKCS7 填充时保留原数据', () {
      final data = Uint8List.fromList(List.filled(16, 0xaa));
      expect(Aes128.stripPkcs7(data), data);
    });
  });
}
