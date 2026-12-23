import 'dart:typed_data';

/// 纯 Dart AES-128-CBC 解密（供 HLS `METHOD=AES-128` 离线下载使用）
///
/// 不依赖第三方加密库：S 盒 / 逆 S 盒、Td 查表与轮密钥均在本文件内生成，
/// 解密 16 字节块时用 Td 表合并 InvSubBytes + InvMixColumns，性能满足
/// 短剧分片下载（数十 MB / 集）的离线解密需求。
class Aes128 {
  Aes128._();

  static final Uint8List _sbox = _buildSbox();
  static final Uint8List _invSbox = _buildInvSbox(_sbox);
  static final List<int> _td0 = _buildTdTable(0);
  static final List<int> _td1 = _buildTdTable(1);
  static final List<int> _td2 = _buildTdTable(2);
  static final List<int> _td3 = _buildTdTable(3);

  static const List<int> _rcon = [
    0x01, 0x02, 0x04, 0x08, 0x10,
    0x20, 0x40, 0x80, 0x1b, 0x36,
  ];

  /// AES-128-CBC 解密；[ciphertext] 长度必须是 16 的倍数。
  ///
  /// 返回的明文长度与密文相同（**不自动去 PKCS7 填充**，去填充由
  /// 调用方按 HLS 分片语义处理）。
  static Uint8List decryptCbc(
      List<int> key, List<int> iv, List<int> ciphertext) {
    if (key.length != 16) {
      throw ArgumentError('AES-128 密钥必须为 16 字节');
    }
    if (iv.length != 16) {
      throw ArgumentError('AES-128-CBC IV 必须为 16 字节');
    }
    if (ciphertext.isEmpty || ciphertext.length % 16 != 0) {
      throw const FormatException('AES-128-CBC 密文长度无效');
    }
    final roundKeys = _expandKey(key);
    final out = Uint8List(ciphertext.length);
    final prev = Uint8List.fromList(iv);
    final state = Uint32List(4);
    for (var offset = 0; offset < ciphertext.length; offset += 16) {
      _decryptBlock(roundKeys, ciphertext, offset, state);
      for (var i = 0; i < 16; i++) {
        final block = state[i >> 2] >> ((3 - (i & 3)) * 8);
        out[offset + i] = (block & 0xff) ^ prev[i];
      }
      for (var i = 0; i < 16; i++) {
        prev[i] = ciphertext[offset + i] & 0xff;
      }
    }
    return out;
  }

  /// 去除 HLS 分片的 PKCS7 填充；填充不是合法 PKCS7 时原样返回
  /// （部分站点用零填充或未填充，交给播放器/解复用器容错）。
  static Uint8List stripPkcs7(Uint8List data) {
    if (data.isEmpty || data.length % 16 != 0) return data;
    final pad = data.last;
    if (pad < 1 || pad > 16 || pad > data.length) return data;
    for (var i = data.length - pad; i < data.length; i++) {
      if (data[i] != pad) return data;
    }
    return Uint8List.sublistView(data, 0, data.length - pad);
  }

  static List<int> _expandKey(List<int> key) {
    final w = List<int>.filled(44, 0);
    for (var i = 0; i < 4; i++) {
      w[i] = (key[4 * i] << 24) |
          (key[4 * i + 1] << 16) |
          (key[4 * i + 2] << 8) |
          key[4 * i + 3];
    }
    for (var i = 4; i < 44; i++) {
      var temp = w[i - 1];
      if (i % 4 == 0) {
        temp = _subWord(_rotWord(temp)) ^ (_rcon[i ~/ 4 - 1] << 24);
      }
      w[i] = w[i - 4] ^ temp;
    }
    // Td 表已合并 InvMixColumns：中间轮密钥需先做 InvMixColumns
    // （等价逆密码：InvMixColumns(x ^ k) = InvMixColumns(x) ^ InvMixColumns(k)）
    for (var r = 1; r <= 9; r++) {
      for (var c = 0; c < 4; c++) {
        final i = r * 4 + c;
        w[i] = _invMixWord(w[i]);
      }
    }
    return w;
  }

  static int _invMixWord(int w) {
    final b0 = (w >> 24) & 0xff;
    final b1 = (w >> 16) & 0xff;
    final b2 = (w >> 8) & 0xff;
    final b3 = w & 0xff;
    final r0 = _gmul(0x0e, b0) ^
        _gmul(0x0b, b1) ^
        _gmul(0x0d, b2) ^
        _gmul(0x09, b3);
    final r1 = _gmul(0x09, b0) ^
        _gmul(0x0e, b1) ^
        _gmul(0x0b, b2) ^
        _gmul(0x0d, b3);
    final r2 = _gmul(0x0d, b0) ^
        _gmul(0x09, b1) ^
        _gmul(0x0e, b2) ^
        _gmul(0x0b, b3);
    final r3 = _gmul(0x0b, b0) ^
        _gmul(0x0d, b1) ^
        _gmul(0x09, b2) ^
        _gmul(0x0e, b3);
    return (r0 << 24) | (r1 << 16) | (r2 << 8) | r3;
  }

  static int _rotWord(int w) =>
      ((w << 8) & 0xffffffff) | ((w >> 24) & 0xff);

  static int _subWord(int w) {
    var out = 0;
    for (var i = 0; i < 4; i++) {
      final b = (w >> ((3 - i) * 8)) & 0xff;
      out = (out << 8) | _sbox[b];
    }
    return out;
  }

  static void _decryptBlock(List<int> rk, List<int> input, int offset,
      Uint32List state) {
    var s0 = ((input[offset] & 0xff) << 24) |
        ((input[offset + 1] & 0xff) << 16) |
        ((input[offset + 2] & 0xff) << 8) |
        (input[offset + 3] & 0xff);
    var s1 = ((input[offset + 4] & 0xff) << 24) |
        ((input[offset + 5] & 0xff) << 16) |
        ((input[offset + 6] & 0xff) << 8) |
        (input[offset + 7] & 0xff);
    var s2 = ((input[offset + 8] & 0xff) << 24) |
        ((input[offset + 9] & 0xff) << 16) |
        ((input[offset + 10] & 0xff) << 8) |
        (input[offset + 11] & 0xff);
    var s3 = ((input[offset + 12] & 0xff) << 24) |
        ((input[offset + 13] & 0xff) << 16) |
        ((input[offset + 14] & 0xff) << 8) |
        (input[offset + 15] & 0xff);

    // 初始轮密钥（第 10 轮）
    s0 ^= rk[40];
    s1 ^= rk[41];
    s2 ^= rk[42];
    s3 ^= rk[43];

    // 第 9 ~ 1 轮：InvShiftRows + InvSubBytes + AddRoundKey + InvMixColumns
    for (var r = 9; r >= 1; r--) {
      final base = r * 4;
      final t0 = _td0[(s0 >> 24) & 0xff] ^
          _td1[(s3 >> 16) & 0xff] ^
          _td2[(s2 >> 8) & 0xff] ^
          _td3[s1 & 0xff] ^
          rk[base];
      final t1 = _td0[(s1 >> 24) & 0xff] ^
          _td1[(s0 >> 16) & 0xff] ^
          _td2[(s3 >> 8) & 0xff] ^
          _td3[s2 & 0xff] ^
          rk[base + 1];
      final t2 = _td0[(s2 >> 24) & 0xff] ^
          _td1[(s1 >> 16) & 0xff] ^
          _td2[(s0 >> 8) & 0xff] ^
          _td3[s3 & 0xff] ^
          rk[base + 2];
      final t3 = _td0[(s3 >> 24) & 0xff] ^
          _td1[(s2 >> 16) & 0xff] ^
          _td2[(s1 >> 8) & 0xff] ^
          _td3[s0 & 0xff] ^
          rk[base + 3];
      s0 = t0;
      s1 = t1;
      s2 = t2;
      s3 = t3;
    }

    // 最终轮：InvShiftRows + InvSubBytes + AddRoundKey(0)
    final b0 = (s0 >> 24) & 0xff;
    final b1 = (s0 >> 16) & 0xff;
    final b2 = (s0 >> 8) & 0xff;
    final b3 = s0 & 0xff;
    final c0 = (s1 >> 24) & 0xff;
    final c1 = (s1 >> 16) & 0xff;
    final c2 = (s1 >> 8) & 0xff;
    final c3 = s1 & 0xff;
    final d0 = (s2 >> 24) & 0xff;
    final d1 = (s2 >> 16) & 0xff;
    final d2 = (s2 >> 8) & 0xff;
    final d3 = s2 & 0xff;
    final e0 = (s3 >> 24) & 0xff;
    final e1 = (s3 >> 16) & 0xff;
    final e2 = (s3 >> 8) & 0xff;
    final e3 = s3 & 0xff;

    state[0] = ((_invSbox[b0] << 24) |
            (_invSbox[e1] << 16) |
            (_invSbox[d2] << 8) |
            _invSbox[c3]) ^
        rk[0];
    state[1] = ((_invSbox[c0] << 24) |
            (_invSbox[b1] << 16) |
            (_invSbox[e2] << 8) |
            _invSbox[d3]) ^
        rk[1];
    state[2] = ((_invSbox[d0] << 24) |
            (_invSbox[c1] << 16) |
            (_invSbox[b2] << 8) |
            _invSbox[e3]) ^
        rk[2];
    state[3] = ((_invSbox[e0] << 24) |
            (_invSbox[d1] << 16) |
            (_invSbox[c2] << 8) |
            _invSbox[b3]) ^
        rk[3];
  }

  static int _gmul(int a, int b) {
    var x = a & 0xff;
    var y = b & 0xff;
    var p = 0;
    for (var i = 0; i < 8; i++) {
      if ((y & 1) != 0) p ^= x;
      final hi = x & 0x80;
      x = (x << 1) & 0xff;
      if (hi != 0) x ^= 0x1b;
      y >>= 1;
    }
    return p;
  }

  static Uint8List _buildSbox() {
    final s = Uint8List(256);
    for (var x = 0; x < 256; x++) {
      var inv = 0;
      if (x != 0) {
        var base = x;
        var exp = 254;
        var result = 1;
        while (exp > 0) {
          if ((exp & 1) != 0) result = _gmul(result, base);
          base = _gmul(base, base);
          exp >>= 1;
        }
        inv = result;
      }
      final y = inv & 0xff;
      final r1 = ((y << 1) | (y >> 7)) & 0xff;
      final r2 = ((y << 2) | (y >> 6)) & 0xff;
      final r3 = ((y << 3) | (y >> 5)) & 0xff;
      final r4 = ((y << 4) | (y >> 4)) & 0xff;
      s[x] = (y ^ r1 ^ r2 ^ r3 ^ r4 ^ 0x63) & 0xff;
    }
    return s;
  }

  static Uint8List _buildInvSbox(Uint8List sbox) {
    final inv = Uint8List(256);
    for (var i = 0; i < 256; i++) {
      inv[sbox[i]] = i;
    }
    return inv;
  }

  static List<int> _buildTdTable(int index) {
    final table = List<int>.filled(256, 0);
    for (var x = 0; x < 256; x++) {
      final s = _invSbox[x];
      final a = _gmul(0x0e, s);
      final b = _gmul(0x09, s);
      final c = _gmul(0x0d, s);
      final d = _gmul(0x0b, s);
      switch (index) {
        case 0:
          table[x] = (a << 24) | (b << 16) | (c << 8) | d;
        case 1:
          table[x] = (d << 24) | (a << 16) | (b << 8) | c;
        case 2:
          table[x] = (c << 24) | (d << 16) | (a << 8) | b;
        case 3:
          table[x] = (b << 24) | (c << 16) | (d << 8) | a;
      }
    }
    return table;
  }
}
