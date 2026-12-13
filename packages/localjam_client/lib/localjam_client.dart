/// The embeddable LocalJam client engine.
///
/// One dependency for UI apps (a music player, a game, ...):
///
/// * [JamHostEngine] — host a session and play along locally.
/// * [JamGuestEngine] — join a session, prefetch media, play in sync.
/// * [AudioSyncController] / [DriftSample] — the shared sync engine and its
///   telemetry, for apps that want to wire the pieces themselves.
///
/// The public surfaces of `localjam_net` (which re-exports `localjam_core`)
/// and `localjam_audio` are re-exported so consumers need only this package.
library;

export 'package:localjam_audio/localjam_audio.dart';
export 'package:localjam_net/localjam_net.dart';

export 'src/audio_sync_controller.dart';
export 'src/catalog_source.dart';
export 'src/guest_engine.dart';
export 'src/host_engine.dart';
export 'src/jam_app_roots.dart';
export 'src/jam_chat.dart';
export 'src/jam_discovery.dart';
export 'src/jam_engine.dart';
export 'src/jam_history.dart';
export 'src/jam_identity.dart';
export 'src/jam_voice.dart';
export 'src/latency_prefs.dart';
export 'src/mdns_announcer.dart';
export 'src/media_cache.dart';
export 'src/media_store.dart';
export 'src/media_store_file.dart';
export 'src/media_store_memory.dart';
export 'src/media_mime.dart';
export 'src/media_session_controller.dart';
export 'src/media_scan.dart';
export 'src/session_keepalive.dart';
