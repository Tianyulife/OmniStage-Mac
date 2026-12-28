"""Local shared-secret pairing and mutually authenticated, replay-resistant sessions."""
import hashlib
import hmac
import ipaddress
import json
import secrets
import struct

from object_protocol import read_exact


def lan_address(address):
    ip = ipaddress.ip_address(address)
    return ip.version == 4 and (ip.is_loopback or ip.is_link_local or
        any(ip in network for network in (ipaddress.ip_network('10.0.0.0/8'),
            ipaddress.ip_network('172.16.0.0/12'), ipaddress.ip_network('192.168.0.0/16'))))


def load_identity(path):
    if path.exists():
        identity = json.loads(path.read_text(encoding='utf-8'))
        if len(bytes.fromhex(identity['secret'])) != 32:
            raise ValueError('Invalid local pairing key')
        return identity
    identity = {'device_id': secrets.token_hex(16), 'secret': secrets.token_hex(32)}
    path.parent.mkdir(parents=True, exist_ok=True)
    # Never overwrite another instance's identity.
    with path.open('x', encoding='utf-8') as output:
        json.dump(identity, output)
    return identity


def send_json(connection, value):
    data = json.dumps(value, separators=(',', ':')).encode('utf-8')
    if len(data) > 2048:
        raise ValueError('Pairing frame too large')
    connection.sendall(struct.pack('!I', len(data)) + data)


def receive_json(connection):
    size = struct.unpack('!I', read_exact(connection, 4))[0]
    if not 1 <= size <= 2048:
        raise ValueError('Invalid pairing frame size')
    value = json.loads(read_exact(connection, size))
    if not isinstance(value, dict):
        raise ValueError('Invalid pairing message')
    return value


def proof(secret, label, transcript):
    return hmac.digest(bytes.fromhex(secret), label + transcript, 'sha256').hex()


def server_auth(connection, identity):
    nonce = secrets.token_hex(32)
    context = (identity['device_id'] + ':' + nonce).encode('ascii')
    send_json(connection, {'protocol': 'OST/1', 'device_id': identity['device_id'], 'nonce': nonce,
                          'proof': proof(identity['secret'], b'server:', context)})
    response = receive_json(connection)
    client_nonce = response.get('nonce', '')
    if len(client_nonce) != 64 or len(bytes.fromhex(client_nonce)) != 32:
        raise ValueError('Invalid client nonce')
    transcript = context + b':' + client_nonce.encode('ascii')
    expected = proof(identity['secret'], b'client:', transcript)
    if not hmac.compare_digest(str(response.get('proof', '')), expected):
        raise ValueError('Local pairing authentication failed')
    send_json(connection, {'accepted': True, 'proof': proof(identity['secret'], b'accepted:', transcript)})
    return bytes.fromhex(proof(identity['secret'], b'session:', transcript))


def client_auth(connection, secret, expected_device=None):
    hello = receive_json(connection)
    if hello.get('protocol') != 'OST/1' or (expected_device and hello['device_id'] != expected_device):
        raise ValueError('Unexpected OST sender')
    context = (hello['device_id'] + ':' + hello['nonce']).encode('ascii')
    if not hmac.compare_digest(hello['proof'], proof(secret, b'server:', context)):
        raise ValueError('Sender pairing authentication failed')
    nonce = secrets.token_hex(32)
    transcript = context + b':' + nonce.encode('ascii')
    send_json(connection, {'nonce': nonce, 'proof': proof(secret, b'client:', transcript)})
    accepted = receive_json(connection)
    if accepted.get('accepted') is not True or not hmac.compare_digest(
            accepted.get('proof', ''), proof(secret, b'accepted:', transcript)):
        raise ValueError('Pairing was not accepted')
    return bytes.fromhex(proof(secret, b'session:', transcript))
