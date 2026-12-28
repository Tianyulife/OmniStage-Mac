"""Portable OST verification receiver for Windows/macOS. Does not render audio."""
import argparse
import getpass
import hashlib
import json
import socket

from ost_pairing import client_auth, lan_address
from ost_protocol import PORT, RecordCodec
from object_protocol import QUANTUM, END, ERROR


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('host', help='Sender LAN IPv4; avoid DNS/cloud routing')
    parser.add_argument('--port', type=int, default=PORT)
    parser.add_argument('--device-id', help='Expected device_id from discovery')
    args = parser.parse_args()
    if not lan_address(args.host):
        parser.error('LAN IPv4 required')
    secret = getpass.getpass('Local pairing key (64 hex characters): ').strip()
    digest = hashlib.sha256()
    pcm_bytes = quanta = 0
    with socket.create_connection((args.host, args.port), timeout=5) as connection:
        codec = RecordCodec(client_auth(connection, secret, args.device_id))
        connection.settimeout(120)  # Allows sender-side manual confirmation.
        print('Authenticated. Confirm this receiver in the Windows sender window.', flush=True)
        while True:
            kind, sequence, metadata, pcm = codec.receive(connection)
            if kind == QUANTUM:
                # Production Mac receiver should enqueue to its bounded render queue here.
                digest.update(pcm)
                pcm_bytes += len(pcm)
                quanta += 1
                if quanta % 100 == 0:
                    print(f'{quanta} quanta; {pcm_bytes / 1e6:.2f} MB decoded PCM', flush=True)
            elif kind == ERROR:
                raise RuntimeError(metadata['error'])
            elif kind == END:
                match = (metadata['pcm_sha256'] == digest.hexdigest() and
                         metadata['pcm_bytes'] == pcm_bytes and metadata['quanta'] == quanta)
                print(json.dumps({'clean': metadata['clean'], 'match': match,
                                  'pcm_bytes': pcm_bytes, 'quanta': quanta}, indent=2))
                if not match or not metadata['clean']:
                    raise SystemExit(1)
                return


if __name__ == '__main__':
    main()
