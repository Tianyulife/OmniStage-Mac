"""WSOB/1 framing. Shared by the sender and its verification receiver."""
import json
import struct

PORT = 47184
HEADER = struct.Struct('!4sHHIQ')
MAGIC = b'WSOB'
VERSION = 1
HELLO, QUANTUM, END, ERROR, HEARTBEAT, STREAM_EVENT = range(1, 7)
MAX_PAYLOAD = 4 * 1024 * 1024


def encode(kind, sequence, metadata, pcm=b''):
    text = json.dumps(metadata, ensure_ascii=False, allow_nan=False,
                      separators=(',', ':')).encode('utf-8')
    payload = struct.pack('!I', len(text)) + text + pcm
    if len(payload) > MAX_PAYLOAD:
        raise ValueError('Protocol payload exceeds 4 MiB')
    return HEADER.pack(MAGIC, VERSION, kind, len(payload), sequence) + payload


def read_exact(connection, size):
    chunks = bytearray()
    while len(chunks) < size:
        block = connection.recv(size - len(chunks))
        if not block:
            raise EOFError('Connection closed before complete record')
        chunks.extend(block)
    return bytes(chunks)


def receive(connection):
    magic, version, kind, length, sequence = HEADER.unpack(read_exact(connection, HEADER.size))
    if magic != MAGIC or version != VERSION or kind not in range(1, 7):
        raise ValueError('Unsupported protocol header')
    if not 4 <= length <= MAX_PAYLOAD:
        raise ValueError('Invalid record size')
    payload = read_exact(connection, length)
    text_size = struct.unpack_from('!I', payload)[0]
    if text_size > length - 4:
        raise ValueError('Invalid metadata size')
    metadata = json.loads(payload[4:4 + text_size])
    return kind, sequence, metadata, payload[4 + text_size:]
