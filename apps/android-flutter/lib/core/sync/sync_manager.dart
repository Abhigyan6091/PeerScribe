import 'dart:async';
import 'package:uuid/uuid.dart';
import '../identity/node_identity.dart';
import '../protocol/event_factory.dart';
import '../protocol/event_model.dart';
import '../protocol/event_signing.dart';
import '../protocol/sync_bundle.dart';
import '../storage/database_helper.dart';
import 'semantic_safety_analyzer.dart';

/// Explicit structured result returned from bundle ingestion.
class IngestResult {
  final String status;
  final List<String> acceptedEventIds;
  final List<String> duplicateEventIds;
  final List<Map<String, dynamic>> rejectedEvents;
  final int divergencesFlagged;
  final String timestamp;

  const IngestResult({
    required this.status,
    required this.acceptedEventIds,
    required this.duplicateEventIds,
    required this.rejectedEvents,
    required this.divergencesFlagged,
    required this.timestamp,
  });

  int get insertedCount => acceptedEventIds.length;
  int get duplicateCount => duplicateEventIds.length;

  Map<String, dynamic> toMap() => {
        'status': status,
        'inserted_events': acceptedEventIds.length,
        'duplicate_events': duplicateEventIds.length,
        'divergences_flagged': divergencesFlagged,
        'accepted_event_ids': acceptedEventIds,
        'duplicate_event_ids': duplicateEventIds,
        'rejected_events': rejectedEvents,
        'timestamp': timestamp,
      };

  dynamic operator [](String key) => toMap()[key];
}

class SyncManager {
  static final SyncManager _instance = SyncManager._internal();
  factory SyncManager() => _instance;
  SyncManager._internal()
      : _db = DatabaseHelper(),
        _identity = NodeIdentity();

  /// Independent instance bound to its own database and identity (dependency injection).
  SyncManager.isolated({required DatabaseHelper db, required NodeIdentity identity})
      : _db = db,
        _identity = identity;

  final DatabaseHelper _db;
  final NodeIdentity _identity;
  final _uuid = const Uuid();

  final _syncStatusController = StreamController<Map<String, dynamic>>.broadcast();
  Stream<Map<String, dynamic>> get syncStatusStream => _syncStatusController.stream;

  final _divergenceController = StreamController<SemanticDivergence>.broadcast();
  Stream<SemanticDivergence> get divergenceStream => _divergenceController.stream;

  String? _lastSyncTimestamp;
  int _connectedPeersCount = 0;

  String? get lastSyncTimestamp => _lastSyncTimestamp;
  int get connectedPeersCount => _connectedPeersCount;

  /// Builds one bounded page of the outbox for a peer (PS-018).
  Future<PeerScribeSyncBundle> createOutboxBundle({
    required String localNodeId,
    int maxEvents = 200,
    int maxBytes = 1500000,
    Set<String> excludeEventIds = const {},
    String? excludeActorId,
  }) async {
    final page = await _db.getOutboxPage(
      limit: maxEvents,
      maxBytes: maxBytes,
      excludeEventIds: excludeEventIds,
      excludeActorId: excludeActorId,
    );
    return bundleOf(localNodeId: localNodeId, events: page);
  }

  /// Wraps a page of events as a sync bundle.
  Future<PeerScribeSyncBundle> bundleOf({required String localNodeId, required List<PeerScribeEvent> events}) async {
    final page = events;
    final op = await _db.getActiveOperation();

    final vectorClock = <String, int>{};
    for (final e in page) {
      final cur = vectorClock[e.actorId] ?? 0;
      if (e.actorSequence > cur) vectorClock[e.actorId] = e.actorSequence;
    }

    return PeerScribeSyncBundle(
      bundleId: 'bundle_${_uuid.v4()}',
      operationId: op['operation_id'] as String? ?? 'OP_TACTICAL',
      originNodeId: localNodeId,
      priority: page.any((e) => e.eventType == 'SOS_CREATED') ? 'CRITICAL_SOS' : 'CLINICAL_DELTA',
      createdAtUtc: DateTime.now().toUtc().toIso8601String(),
      vectorClock: vectorClock,
      events: page,
    );
  }

  /// Parses raw event maps one by one so that a single malformed event is rejected instead of
  /// failing the whole bundle.
  static (List<PeerScribeEvent>, List<Map<String, dynamic>>) parseEvents(List<dynamic> raw) {
    final ok = <PeerScribeEvent>[];
    final bad = <Map<String, dynamic>>[];
    for (final r in raw) {
      try {
        ok.add(PeerScribeEvent.fromMap(Map<String, dynamic>.from(r as Map)));
      } catch (e) {
        bad.add({
          'event_id': (r is Map ? r['event_id']?.toString() : null) ?? 'unknown',
          'reason': 'Malformed event: $e',
          'rejected_at_utc': DateTime.now().toUtc().toIso8601String(),
        });
      }
    }
    return (ok, bad);
  }

  /// Ingests a bundle received over an authenticated session with [authenticatedPeerId].
  ///
  /// Each event is verified (see [EventVerifier]); invalid, forged or unauthorized events are
  /// rejected individually and never acknowledged. Valid events are stored (and re-queued for
  /// store-and-forward relay), with semantic safety analysis against the causal projection.
  Future<IngestResult> ingestBundle(
    PeerScribeSyncBundle bundle, {
    required String? authenticatedPeerId,
    List<Map<String, dynamic>> preRejected = const [],
  }) async {
    final acceptedEventIds = <String>[];
    final duplicateEventIds = <String>[];
    final rejectedEvents = <Map<String, dynamic>>[...preRejected];
    final flaggedDivergences = <SemanticDivergence>[];
    final entityCache = <String, List<PeerScribeEvent>>{};

    final existing = await _db.getExistingEventIds(bundle.events.map((e) => e.eventId));

    for (final incomingEvent in bundle.events) {
      if (existing.contains(incomingEvent.eventId)) {
        duplicateEventIds.add(incomingEvent.eventId);
        continue;
      }

      final verdict = await EventVerifier.verify(incomingEvent, authenticatedPeerId: authenticatedPeerId);
      if (!verdict.accepted) {
        rejectedEvents.add({
          'event_id': incomingEvent.eventId.isNotEmpty ? incomingEvent.eventId : 'unknown',
          'reason': verdict.reason,
          'rejected_at_utc': DateTime.now().toUtc().toIso8601String(),
        });
        continue;
      }

      final patientEvents =
          entityCache[incomingEvent.entityId] ??= await _db.getEventsForPatient(incomingEvent.entityId);

      final divergence = SemanticSafetyAnalyzer.analyzeEvents(
        existingPatientEvents: patientEvents,
        incomingEvent: incomingEvent,
      );

      bool inserted = false;
      try {
        inserted = await _db.insertEvent(incomingEvent);
      } catch (dbErr) {
        rejectedEvents.add({
          'event_id': incomingEvent.eventId,
          'reason': 'Database transaction error',
          'rejected_at_utc': DateTime.now().toUtc().toIso8601String(),
        });
        continue;
      }

      final verified = await _db.getEventById(incomingEvent.eventId);
      if (verified == null) {
        rejectedEvents.add({
          'event_id': incomingEvent.eventId,
          'reason': 'Durable verification failed',
          'rejected_at_utc': DateTime.now().toUtc().toIso8601String(),
        });
        continue;
      }
      if (inserted) {
        acceptedEventIds.add(incomingEvent.eventId);
        patientEvents.add(incomingEvent);
      } else {
        duplicateEventIds.add(incomingEvent.eventId);
      }

      if (inserted && divergence != null) {
        flaggedDivergences.add(divergence);
        _divergenceController.add(divergence);
        if (_identity.isInitialized) {
          try {
            final ack = await EventFactory(db: _db, identity: _identity).record(
              entityId: incomingEvent.entityId,
              eventType: 'DIVERGENCE_ACKNOWLEDGED',
              payload: {
                'conflict_type': divergence.conflictType,
                'severity': divergence.severity,
                'reason': divergence.description,
                'metadata': divergence.metadata,
              },
              idPrefix: 'div',
            );
            patientEvents.add(ack);
          } catch (_) {
            // The conflict stays visible through the projection even if the audit note fails.
          }
        }
      }
    }

    _lastSyncTimestamp = DateTime.now().toUtc().toIso8601String();
    _syncStatusController.add({
      'last_sync': _lastSyncTimestamp,
      'inserted': acceptedEventIds.length,
      'duplicates': duplicateEventIds.length,
      'rejected': rejectedEvents.length,
      'divergences': flaggedDivergences.length,
    });

    return IngestResult(
      status: 'SUCCESS',
      acceptedEventIds: acceptedEventIds,
      duplicateEventIds: duplicateEventIds,
      rejectedEvents: rejectedEvents,
      divergencesFlagged: flaggedDivergences.length,
      timestamp: _lastSyncTimestamp!,
    );
  }

  void updatePeerCount(int count) {
    _connectedPeersCount = count;
  }
}
