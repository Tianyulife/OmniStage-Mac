# Windows Spatial Object Bridge — WSOB/1

## Running the Windows sender

Run `powershell -ExecutionPolicy Bypass -File .\Start-Sender.ps1` in this directory and accept the Windows elevation prompt. Python and the `.deps` directory from this workspace are required. The sender waits on TCP **47184**, binding all IPv4 interfaces. The Mac initiates the connection to the Windows LAN IP. Capture begins after a client connects. Only one connection is accepted per invocation. Start the sender again after a disconnect. The sender currently has no authentication or encryption and is intended for a trusted LAN.

Use `Get-Content .\sender.status.json` to inspect readiness and counters. Run `.\Stop-Sender.ps1` for a graceful stop. A `.stop` file is removed at the next startup. `--duration N` limits capture time after connection. `--pid N` selects an audio engine if multiple `audiodg` processes exist. No game-process injection is performed.

For a complete local live-capture check, run `python .\spatial_sender.py --self-test --duration 10` as administrator, or use `Start-Sender.ps1 -SelfTest -Duration 10`. The test receiver checks sequence continuity, stream-frame continuity, object discovery, periodically samples Float32 data for finite values, and verifies the complete PCM SHA-256. It does not render or play sound.

The supported `audioeng.dll` is **10.0.26100.9974**, SHA-256 `0d0d3f8a235f777cc8c4cd544c03db9cbeb3086ea93b6874971275f511597500`. Hooks are resolved from this workspace's matching public symbols and checked against the loaded entry bytes. A different image requires fresh analysis. `SeDebugPrivilege` is enabled only in the sender process. A system that protects `audiodg` against attachment may still reject an elevated sender.

## TCP record envelope

TCP is a byte stream. Read the full fixed header, then exactly `payload_bytes` bytes. Do not equate one `recv` call with one record. All envelope integers use **network byte order**, unsigned. No padding is present.

| Offset | Bytes | Field |
| --- | --- | --- |
| 0 | 4 | ASCII `WSOB` |
| 4 | 2 | Version, currently 1 |
| 6 | 2 | Message type |
| 8 | 4 | Payload byte count, maximum 4,194,304 |
| 12 | 8 | Session record sequence, begins at 0 and increases by 1 |

Every payload begins with a 4-byte network-order unsigned JSON length, followed by that many UTF-8 JSON bytes. Remaining payload bytes are PCM. Message types other than QUANTUM have no PCM. Unknown versions, oversized records, invalid offsets and sequence gaps must terminate the session.

| Type | Name | Purpose |
| --- | --- | --- |
| 1 | HELLO | First record; format and clock declaration |
| 2 | QUANTUM | One complete renderer pass; inaudible object blocks may be omitted |
| 3 | END | Final session counters, PCM digest and clean/failed indicator |
| 4 | ERROR | Failure detail; stop playback and clear active objects |
| 5 | HEARTBEAT | Sent about once a second, even when no object renderer is active |
| 6 | STREAM_EVENT | Renderer-domain begin/end |

TCP disconnect without a clean END is an incomplete session. A new connection starts a new session and resets all object, stream and sequence state. The sender does not resume a previous connection.

The EXE GUI adds local approval after the TCP connection is accepted. Until the Windows user clicks **确认连接并发送**, the socket remains open without sending any protocol records or capturing audio. The Mac should display a waiting-for-approval state and allow this delay before HELLO. Rejection closes the socket without HELLO. After approval, normal WSOB/1 framing begins at sequence 0. Closing the GUI or clicking Stop requests graceful shutdown.

## HELLO

Fields include `protocol`, `session_id`, `sample_rate`, `sample_rate_source`, `pcm_format`, `object_channels`, `qpc_frequency`, `coordinates`, `capture_stage`, `property_layout` and limits. Current PCM is **mono IEEE-754 Float32, little-endian**, configured for **48,000 Hz**. PCM samples are copied before encoding, without applying the transmitted gain. The sample rate currently comes from the sender configuration; final status also reports a QPC-derived observed rate for comparison. Support for other rates requires validation.

The low-latency sender adds optional HELLO fields `silent_object_pruning` (boolean) and `sender_queue_limit_ms` (currently 150). The envelope and PCM format remain WSOB/1. Receivers must already implement the missing-object silence rule below.

`qpc_frequency` and all `qpc` values are decimal strings, avoiding JSON's 53-bit precision limit. QPC indicates Windows capture time and is not a shared wall clock with the Mac. The receiver chooses a local playout epoch and uses `start_frame` for sample scheduling. Use a jitter buffer, initially around 100 ms, and handle independent Windows/Mac clock drift through resampling or equivalent clock recovery. QPC is diagnostic and useful for estimating the source rate; do not schedule objects independently from packet arrival times.

Positions use the Windows listener-relative right-handed coordinate convention: meters, +X right, +Y up, +Z behind. Map that convention explicitly to the chosen Mac mixer. The listener origin is the center of the listener's ears. Static channels carry their channel type rather than a dynamic XYZ position.

## QUANTUM

Top-level metadata:

| Field | Meaning |
| --- | --- |
| `stream_id` | Decimal string identifying a renderer lifetime within this session |
| `quantum` | Per-stream quantum counter, beginning at 0 |
| `start_frame` | Per-stream audio frame index, beginning at 0 |
| `frames` | Frames in this block; currently observed as 480, maximum 2048 |
| `sample_rate` | Configured rate, currently 48000 |
| `qpc` | Renderer pass entry timestamp, decimal string |
| `capture_qpc` | Capture completion timestamp, decimal string; optional in earlier senders |
| `sender_queue_age_ms` | Capture completion to packet encoding, milliseconds; diagnostic |
| `silent_objects_omitted` | Number of inaudible submissions omitted from this block |
| `objects` | Array of object descriptors |
| `events` | Object discovery, creation and end events |

`start_frame` advances by `frames` once per quantum, regardless of the number of objects. Every object in a quantum begins at that same frame and has the same frame count. Multiple streams have independent frame origins. Use their QPC observations to align streams before mixing. Do not concatenate objects as sequential time segments.

Each object descriptor contains:

| Field | Meaning |
| --- | --- |
| `object_id` | Sender-assigned decimal string; stable during this observed lifetime |
| `source_host`, `source_id` | Raw source identity, scoped by stream and type; diagnostic |
| `type` | Windows `AudioObjectType` bit value |
| `flags` | Raw property updates: 1=create, 2=gain update, 4=position update, 8=end |
| `position` | Cached listener-relative `[x,y,z]`, or null |
| `position_known` | Whether dynamic XYZ is available; static types are identified by their channel |
| `gain` | Cached property gain, or null |
| `gain_known` | Whether property gain has been observed or initialized by a create event |
| `call_gain` | Current submission gain multiplier |
| `effective_gain` | `gain * call_gain`, or null when gain is unknown |
| `xyz_update`, `gain_update` | This call's explicit updates, otherwise null |
| `pcm_offset` | Byte offset into this record's PCM section |
| `pcm_bytes` | Exactly `frames * 4` |
| `pcm_null` | Null source buffer represented as zero Float32 samples |
| `end_after_block` | Retire the object after consuming this block |

Apply `effective_gain` once. PCM may already contain game-side attenuation and effects. Additional distance attenuation, reverberation and normalization in the Mac mixer must be configured deliberately. A null gain or unknown dynamic position must remain explicitly unknown; mute or defer that object until state is known. Do not replace unknown state with guessed origin or unity gain.

The sender caches gain and position when update bits are absent. A create event initializes position to origin and gain to 1, then applies explicit updates. A source end retires the cache after its current block. The sender attaches midstream, so initial discovery can precede a later state update.

Object lifecycle `events` use `object_begin` with reason `observed` or `created`, and `object_end` with reason `source_end` or `recreated`. Process begin events before the block and end events after it. An object absent from a complete quantum contributes silence for that quantum; retain its cached state until an explicit end, stream end or session end. Never replay its previous PCM. IDs can be reused internally by Windows; sender-assigned IDs change on an observed create event. An unobserved lifetime change before attachment cannot be recovered.

The low-latency sender omits PCM only for exact zero sample bytes, a null source buffer, or known zero effective gain. It keeps discovery/recreation/end blocks present so lifecycle events retain their descriptors. Cached state is updated for every source submission before pruning, and each later transmitted descriptor includes its normalized current state. An empty `objects` list still represents `frames` samples of silence. Schedule the stream from `start_frame`, including those empty quanta. Silence pruning is exact and does not apply an amplitude threshold.

Static type values observed in the test:

| Value | Channel |
| --- | --- |
| 1 | Dynamic object |
| 2, 4, 8, 16 | Front left, front right, front center, LFE |
| 32, 64 | Side left, side right |
| 128, 256 | Back left, back right |
| 512, 1024 | Top front left, top front right |
| 2048, 4096 | Top back left, top back right |

For static types, `position` is null. The receiver maps the channel identity to its output configuration and preserves LFE handling separately.

## Stream and session lifecycle

STREAM_EVENT has `event`, `stream_id`, `reason`, and `qpc`. A `begin` is discovery of a renderer, not proof of its original creation time. Reset/destroy closes the stream. Clear all cached sources belonging to that stream. A later renderer gets a new stream ID and starts at frame 0.

END contains `clean`, `reason`, `quanta`, `pcm_bytes`, and `pcm_sha256`. The digest covers only PCM sections of all QUANTUM records, in TCP order, including zero-filled null buffers. It excludes JSON and headers. A clean END retires all remaining objects after buffered audio. ERROR or connection loss invalidates the session and requires clearing pending state.

## Experimental limits

Low-latency mode limits the capture queue to 16 messages, sets `SO_SNDBUF` to 65,536 bytes, and uses a 100 ms socket-write timeout. A source block older than 150 ms on entering sender processing causes an ERROR and session shutdown. This bounds stale-data accumulation through explicit failure; it cannot remove data already buffered by the Mac. ERROR/disconnect handling must clear stale receiver state before reconnecting. The receiver's local audio queue and its 100 ms buffer are outside the sender's measurements.

Status `latency_ms` reports recent-window means, P95s and peaks for `render_pass_ms`, `capture_to_python_ms`, `python_queue_ms`, `encode_ms`, `socket_send_ms`, `capture_to_socket_ms` and `render_to_socket_ms`. The last metric begins at renderer pass entry and ends when `sendall` returns; it excludes network arrival and Mac rendering. Local self-tests additionally measure `capture_to_client_ms` using the same machine's QPC clock. These results cannot directly establish cross-machine end-to-end delay.

The internal object structure follows the upstream Foundation Sunshine capture analysis, adapted to the local public symbols. Short captures contain plausible finite Float32 data, gain flags and nonzero positions. Controlled-source coordinate/gain calibration, long-duration performance, multiple simultaneous renderer domains and audible Mac playback still require validation. Captured streams are not independently attributed to a game process. Multiple active `audiodg` processes require an explicit PID.

Only full-quantum ordinary object submissions are supported. Extended metadata submissions, partial blocks, concurrent passes on one encoder, invalid fields or bounded-queue exhaustion end the session with an error. Network transmission runs outside the Hook, but Frida JavaScript interception itself adds overhead on the Windows audio threads. This is an experimental sender for this machine, not a production real-time audio driver.

## Reference implementation

`object_protocol.py` implements the framing and exact reads. `spatial_sender.py` implements state caching, TCP output and the self-test receiver. `capture_objects.js` binds renderer passes and copies the pre-encoder submissions. `probe_spatial_engine.py` supplies exact-image verification and the debug privilege helper. Keep these files, `audioeng_symbols.json`, and `.deps` together when running the sender.
