"""OST/1 lossless records. No Float32 arithmetic: every PCM bit is preserved."""
import hashlib
import hmac
import json
import struct
import zlib

from object_protocol import HEADER, MAX_PAYLOAD, read_exact

PORT = 47186
MAGIC = b'OST1'
MAX_PCM = 4 * 1024 * 1024


def pack_pcm(pcm):
    if len(pcm) % 4:
        raise ValueError('PCM must contain complete Float32 words')
    if not pcm:
        return 'raw', pcm
    shuffled = b''.join(pcm[lane::4] for lane in range(4))
    packed = zlib.compress(shuffled, 1)
    return ('shuffle32-zlib1', packed) if len(packed) < len(pcm) else ('raw', pcm)


def unpack_pcm(codec, packed, size):
    if type(size) is not int or not 0 <= size <= MAX_PCM or size % 4:
        raise ValueError('Invalid decoded PCM size')
    if codec == 'raw':
        pcm = packed
    elif codec == 'shuffle32-zlib1':
        decoder = zlib.decompressobj()
        shuffled = decoder.decompress(packed, size + 1)
        if len(shuffled) != size or not decoder.eof or decoder.unused_data or decoder.unconsumed_tail:
            raise ValueError('Invalid compressed PCM')
        pcm = bytearray(size)
        words = size // 4
        for lane in range(4):
            pcm[lane::4] = shuffled[lane * words:(lane + 1) * words]
        pcm = bytes(pcm)
    else:
        raise ValueError('Unsupported OST Lossless codec')
    if len(pcm) != size:
        raise ValueError('PCM size mismatch')
    return pcm


class RecordCodec:
    def __init__(self, session_key):
        if len(session_key) != 32:
            raise ValueError('Missing authenticated session key')
        self.key = session_key
        self.expected_sequence = 0

    def encode(self, kind, sequence, metadata, pcm=b''):
        if '_ost' in metadata or len(pcm) > MAX_PCM:
            raise ValueError('Reserved metadata or oversized PCM')
        codec, packed = pack_pcm(pcm)
        meta = dict(metadata, _ost={'codec': codec, 'pcm_bytes': len(pcm),
                                  'sha256': hashlib.sha256(pcm).hexdigest()})
        text = json.dumps(meta, ensure_ascii=False, allow_nan=False, separators=(',', ':')).encode('utf-8')
        payload = struct.pack('!I', len(text)) + text + packed
        if len(payload) + 32 > MAX_PAYLOAD:
            raise ValueError('OST record exceeds 4 MiB')
        packet = HEADER.pack(MAGIC, 1, kind, len(payload) + 32, sequence) + payload
        return packet + hmac.digest(self.key, packet, 'sha256')

    def receive(self, connection):
        header = read_exact(connection, HEADER.size)
        magic, version, kind, size, sequence = HEADER.unpack(header)
        if magic != MAGIC or version != 1 or kind not in range(1, 7) or not 36 <= size <= MAX_PAYLOAD:
            raise ValueError('Invalid OST header')
        if sequence != self.expected_sequence:
            raise ValueError('OST sequence gap or replay')
        payload = read_exact(connection, size)
        if not hmac.compare_digest(payload[-32:], hmac.digest(self.key, header + payload[:-32], 'sha256')):
            raise ValueError('OST record authentication failed')
        body = payload[:-32]
        text_size = struct.unpack_from('!I', body)[0]
        if text_size > len(body) - 4:
            raise ValueError('Invalid OST metadata size')
        metadata = json.loads(body[4:4 + text_size])
        transport = metadata.pop('_ost')
        pcm = unpack_pcm(transport['codec'], body[4 + text_size:], transport['pcm_bytes'])
        if hashlib.sha256(pcm).hexdigest() != transport['sha256']:
            raise ValueError('OST PCM checksum mismatch')
        self.expected_sequence += 1
        return kind, sequence, metadata, pcm
