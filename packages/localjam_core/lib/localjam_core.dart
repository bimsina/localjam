/// Pure-Dart core for the LocalJam protocol: message types and codec,
/// NTP-style clock synchronization, and the anchor-based playback session
/// state machine — plus the Talk frame codec, IMA-ADPCM and the MP4 probe
/// of voice messages (protocol 1.5). No I/O — transports and audio engines
/// live in the clients.
library;

export 'src/protocol/messages.dart';
export 'src/protocol/codec.dart';
export 'src/protocol/chat_filter.dart';
export 'src/protocol/chat_text.dart';
export 'src/protocol/join_link.dart';
export 'src/protocol/talk_frame.dart';
export 'src/protocol/ima_adpcm.dart';
export 'src/media/mp4_probe.dart';
export 'src/clock/clock_sync.dart';
export 'src/session/permissions.dart';
export 'src/session/chat_log.dart';
export 'src/session/playback_state.dart';
export 'src/session/host_session.dart';
export 'src/session/drift_policy.dart';
