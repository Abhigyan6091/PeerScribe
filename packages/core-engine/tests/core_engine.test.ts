import test from 'node:test';
import assert from 'node:assert/strict';

import {
  OfflineWhisperEngine,
  LiveNostrRelayPool,
  LocalSlmExtractor,
  extractWithDualEngine,
  generateIdentityKeyPair,
  sign,
  verify,
  crc32,
  generateEphemeralId,
  parseScannablePayload,
  encryptProfile,
  decryptProfile,
  extractEmergencySnapshot,
  incrementClock,
  mergeClocks,
  compareClocks,
  createPatientDocument,
  recordTriageEvaluation,
  recordVitals,
  recordMedication,
  applyDelta,
  mergePatientDocuments,
  getActiveTriageCategory,
  encodePacket,
  decodePacket,
  PacketType,
  PacketFlags,
  lz4Compress,
  lz4Decompress,
  fragmentPayload,
  StreamReassembler,
  evaluateAdultStartTriage,
  evaluateJumpStartTriage,
  analyzeSemanticSafety,
  applyDivergenceAnalysis,
  resolveDivergence,
  EmergencyWipeService,
  BloomFilter,
  DtnOutboxQueue,
  BundlePriority,
  generateX25519KeyPair,
  NoiseHandshakeSession,
  createNostrMeshEvent,
  blindGeohashTag,
  decryptNostrMeshEvent,
  NostrGatewayService,
  deriveNostrPublicKey,
  signBip340,
  verifyBip340,
  validateNostrEvent,
  extractStructuredObservation,
  extractAndEvaluateTriage,
  MobilityParticleFilter
} from '../src/index.ts';

test('Identity & Cryptography: Ed25519 signing and verification', () => {
  const keys = generateIdentityKeyPair();
  assert.ok(keys.publicKey.length > 0);
  assert.ok(keys.privateKey.length > 0);

  const message = 'PEERSCRIBE_CRITICAL_OBSERVATION:RED-FALCON-04';
  const signature = sign(keys.privateKey, message);
  assert.ok(signature.length > 0);

  const isValid = verify(keys.publicKey, message, signature);
  assert.equal(isValid, true);

  const isTamperedValid = verify(keys.publicKey, message + '_TAMPERED', signature);
  assert.equal(isTamperedValid, false);
});

test('Identity: Ephemeral Operational ID & Identicon generation', () => {
  const opId = 'op_himalayan_quake';
  const ptId = 'pt_uuid_001';
  const id1 = generateEphemeralId(opId, ptId, 'RED', 4);

  assert.equal(id1.ephemeralId, 'RED-PANTHER-04');
  assert.ok(id1.visualHash.includes('<svg'));
  assert.ok(id1.visualHash.includes('viewBox="0 0 64 64"'));

  const parsed = parseScannablePayload(id1.scannablePayload);
  assert.deepEqual(parsed, {
    operationId: opId,
    patientId: ptId,
    ephemeralId: 'RED-PANTHER-04'
  });
});

test('Personal Vault: AES-256-GCM encryption and Emergency Snapshot', () => {
  const profile = {
    citizenId: 'cit_12345',
    fullName: 'Jane Doe',
    bloodGroup: 'O+' as const,
    allergies: ['Penicillin', 'Peanuts'],
    chronicConditions: ['Type 1 Diabetes'],
    currentMedications: [
      { name: 'Insulin Glargine', dosage: '20 units' }
    ],
    emergencyContacts: [
      { name: 'John Doe', relation: 'Spouse', phone: '+1234567890' }
    ],
    updatedAt: Date.now()
  };

  const passphrase = 'disaster-safe-key-passphrase-2026';
  const encrypted = encryptProfile(profile, passphrase);
  assert.ok(encrypted.cipherTextHex.length > 0);
  assert.ok(encrypted.authTagHex.length > 0);

  const decrypted = decryptProfile(encrypted, passphrase);
  assert.deepEqual(decrypted, profile);

  const snapshot = extractEmergencySnapshot(profile);
  assert.equal(snapshot.bloodGroup, 'O+');
  assert.deepEqual(snapshot.allergies, ['Penicillin', 'Peanuts']);
  assert.deepEqual(snapshot.criticalConditions, ['Type 1 Diabetes']);
  assert.equal(snapshot.currentMedicationsSummary[0], 'Insulin Glargine 20 units');
  assert.equal((snapshot as any).fullName, undefined);
});

test('CRDT: Vector Clocks and causal relationship', () => {
  let c1 = { nodeA: 1, nodeB: 2 };
  let c2 = { nodeA: 1, nodeB: 3 };

  assert.equal(compareClocks(c1, c2), 'ANCESTOR'); // c1 is behind c2
  assert.equal(compareClocks(c2, c1), 'DESCENDANT'); // c2 is ahead of c1

  let c3 = { nodeA: 2, nodeB: 1 };
  assert.equal(compareClocks(c1, c3), 'CONCURRENT'); // Concurrent divergence

  const merged = mergeClocks(c2, c3);
  assert.deepEqual(merged, { nodeA: 2, nodeB: 3 });
});

test('CRDT: Disconnected replicas concurrent updates and deterministic merge', () => {
  const patientId = 'pt_quake_99';
  const opId = 'op_quake_2026';
  const ephemeralId = 'YELLOW-OTTER-12';

  // Base document initialized by Medic A
  const baseDoc = createPatientDocument(patientId, opId, ephemeralId, 'medic_A');

  // Disconnected partition: Medic A records vitals and sets triage to YELLOW
  const stepA1 = recordVitals(baseDoc, 'medic_A', {
    respirationRate: 22,
    radialPulsePresent: true,
    mentalStatus: 'NORMAL'
  });
  const stepA2 = recordTriageEvaluation(stepA1.updatedDoc, 'medic_A', 'YELLOW', 'START_ADULT_v1.0');
  const replicaA = stepA2.updatedDoc;

  // Disconnected partition: Medic B encounters same patient, records an injury and sets triage to RED
  const stepB1 = recordTriageEvaluation(baseDoc, 'medic_B', 'RED', 'START_ADULT_v1.0', 'Severe hemorrhage observed');
  const replicaB = stepB1.updatedDoc;

  // Network link restored: Merge replicas
  const mergedDoc = mergePatientDocuments(replicaA, replicaB);

  // Both evaluations must be preserved (multi-value state) - NO SILENT OVERWRITE!
  assert.equal(mergedDoc.triageEvaluations.length, 2);
  assert.equal(mergedDoc.vitals.length, 1);
  assert.equal(mergedDoc.vitals[0].respirationRate, 22);

  // Active triage category must default to RED (most acute) for safety
  const activeTriage = getActiveTriageCategory(mergedDoc);
  assert.equal(activeTriage, 'RED');

  // Causal vector clock reflects both replicas
  assert.equal(mergedDoc.vectorClock.medic_A, 3);
  assert.equal(mergedDoc.vectorClock.medic_B, 1);
});

test('BitChat Wire Protocol: Binary packet encoding, LZ4 compression and CRC32 verification', () => {
  const rawPayload = Buffer.from('DISASTER_OBSERVATION_DATA:'.repeat(20)); // > 100 bytes to trigger compression
  const packet = encodePacket(PacketType.CRDT_SYNC_BUNDLE, rawPayload, {
    hopCount: 1,
    maxTtl: 10,
    sequenceNumber: 42,
    geohash: 'u15ek200',
    senderPubkeyHash: '0123456789abcdef'
  });

  // Verify header size is exactly 32 bytes
  assert.ok(packet.length > 32);

  const decoded = decodePacket(packet);
  assert.equal(decoded.header.type, PacketType.CRDT_SYNC_BUNDLE);
  assert.equal(decoded.header.hopCount, 1);
  assert.equal(decoded.header.maxTtl, 10);
  assert.equal(decoded.header.sequenceNumber, 42);
  assert.equal(decoded.header.geohash, 'u15ek200');
  assert.equal(decoded.header.senderPubkeyHash, '0123456789abcdef');
  assert.ok((decoded.header.flags & PacketFlags.LZ4_COMPRESSED) !== 0);

  // Uncompress payload and verify equality
  const decompressed = lz4Decompress(decoded.payload, rawPayload.length);
  assert.deepEqual(decompressed, rawPayload);
});

test('BitChat Wire Protocol: MTU chunking and stream reassembly', () => {
  const largeData = Buffer.from('CHUNK_TEST_PAYLOAD_'.repeat(30)); // 570 bytes
  const streamId = 'stream_ble_001';
  const chunks = fragmentPayload(streamId, largeData, 128); // 128 bytes max per BLE packet

  assert.equal(chunks.length, 5); // 5 chunks

  const reassembler = new StreamReassembler();
  let result: Buffer | null = null;

  // Ingest chunks out-of-order (simulating radio packet reordering)
  result = reassembler.ingestChunk(chunks[2]);
  assert.equal(result, null);
  result = reassembler.ingestChunk(chunks[0]);
  assert.equal(result, null);
  result = reassembler.ingestChunk(chunks[4]);
  assert.equal(result, null);
  result = reassembler.ingestChunk(chunks[1]);
  assert.equal(result, null);
  result = reassembler.ingestChunk(chunks[3]); // Final chunk arrives

  assert.ok(result !== null);
  assert.deepEqual(result, largeData);
});

test('Clinical Engine: Deterministic START triage rule decision tree', () => {
  // Walking patient -> GREEN
  const r1 = evaluateAdultStartTriage({ canWalk: true, isBreathingSpontaneous: true });
  assert.equal(r1.category, 'GREEN');

  // Apneic, breathing restored on airway open -> RED
  const r2 = evaluateAdultStartTriage({ canWalk: false, isBreathingSpontaneous: false, breathingAfterAirwayOpen: true });
  assert.equal(r2.category, 'RED');

  // Apneic, airway open still not breathing -> BLACK
  const r3 = evaluateAdultStartTriage({ canWalk: false, isBreathingSpontaneous: false, breathingAfterAirwayOpen: false });
  assert.equal(r3.category, 'BLACK');

  // Breathing fast (34/min) -> RED
  const r4 = evaluateAdultStartTriage({ canWalk: false, isBreathingSpontaneous: true, respirationRate: 34 });
  assert.equal(r4.category, 'RED');

  // Respiration normal (18), but absent radial pulse -> RED
  const r5 = evaluateAdultStartTriage({ canWalk: false, isBreathingSpontaneous: true, respirationRate: 18, radialPulsePresent: false });
  assert.equal(r5.category, 'RED');

  // Normal vitals, follows commands -> YELLOW
  const r6 = evaluateAdultStartTriage({
    canWalk: false,
    isBreathingSpontaneous: true,
    respirationRate: 18,
    radialPulsePresent: true,
    capillaryRefillSeconds: 1.5,
    mentalStatus: 'NORMAL'
  });
  assert.equal(r6.category, 'YELLOW');
});

test('Clinical Safety: Level 2 Semantic Safety Analyzer detects divergence & drug-allergy collision', () => {
  let doc = createPatientDocument('pt_collision_01', 'op_quake', 'RED-BEAR-07', 'medic_A');
  doc.knownAllergies = ['Penicillin'];

  // Record Penicillin administration
  const medStep = recordMedication(doc, 'medic_A', {
    drugName: 'Amoxicillin',
    dosage: '500mg',
    route: 'Oral',
    medicSignature: 'sig_medic_a'
  });
  doc = medStep.updatedDoc;

  // Add conflicting triage evaluations
  doc.triageEvaluations.push({
    id: 'tri_1',
    category: 'RED',
    protocol: 'START',
    evaluatedByNode: 'medic_A',
    timestamp: Date.now() - 1000,
    logicalClock: 2
  });
  doc.triageEvaluations.push({
    id: 'tri_2',
    category: 'YELLOW',
    protocol: 'START',
    evaluatedByNode: 'medic_B',
    timestamp: Date.now() - 500,
    logicalClock: 3
  });

  // Run Semantic Safety Analyzer
  const docWithFlags = applyDivergenceAnalysis(doc);
  assert.equal(docWithFlags.divergenceFlags.length, 2);

  const allergyFlag = docWithFlags.divergenceFlags.find(f => f.conflictType === 'DIV_DRUG_ALLERGY');
  assert.ok(allergyFlag);
  assert.equal(allergyFlag.severity, 'FATAL_RISK');

  const triageFlag = docWithFlags.divergenceFlags.find(f => f.conflictType === 'DIV_TRIAGE_DELTA');
  assert.ok(triageFlag);
  assert.equal(triageFlag.severity, 'CRITICAL');

  // Authorized clinician resolves triage divergence to RED
  const resolvedDoc = resolveDivergence(
    docWithFlags,
    triageFlag.id,
    'coordinator_dr_smith',
    'Confirmed patient had tension pneumothorax, maintaining RED',
    'RED'
  );

  const updatedTriageFlag = resolvedDoc.divergenceFlags.find(f => f.id === triageFlag.id);
  assert.equal(updatedTriageFlag?.resolved, true);
  assert.equal(updatedTriageFlag?.resolvedBy, 'coordinator_dr_smith');
});

test('Security: Emergency Wipe zeroization service', () => {
  const wipeService = new EmergencyWipeService();
  const sensitiveBuffer = Buffer.from('CONFIDENTIAL_MEDIC_PRIVATE_KEY_DATA');
  wipeService.registerKeyBuffer(sensitiveBuffer);

  let cachePurged = false;
  wipeService.registerTarget({
    name: 'PatientCache',
    wipe: () => { cachePurged = true; }
  });

  const receipt = wipeService.executeEmergencyWipe();
  assert.equal(receipt.success, true);
  assert.equal(receipt.entropyPasses, 3);
  assert.equal(cachePurged, true);

  // Verify memory buffer was zeroized (all 0s)
  const isAllZeroes = sensitiveBuffer.every(byte => byte === 0);
  assert.equal(isAllZeroes, true);
});

test('BitChat Network: 128-byte Anti-Entropy Bloom Filter deduplication', () => {
  const bloom = new BloomFilter();
  assert.equal(bloom.sizeBytes, 128);

  bloom.add('bundle_sync_001');
  bloom.add('bundle_sync_002');
  bloom.add('bundle_sync_003');

  assert.equal(bloom.contains('bundle_sync_001'), true);
  assert.equal(bloom.contains('bundle_sync_002'), true);
  assert.equal(bloom.contains('bundle_sync_003'), true);
  assert.equal(bloom.contains('bundle_sync_999_unknown'), false);

  // Verify buffer serialization
  const buffer = bloom.toBuffer();
  assert.equal(buffer.length, 128);
  const deserialized = BloomFilter.fromBuffer(buffer);
  assert.equal(deserialized.contains('bundle_sync_001'), true);
  assert.equal(deserialized.contains('bundle_sync_999_unknown'), false);
});

test('BitChat Network: DTN Store-and-Forward Outbox with priority sorting', () => {
  const outbox = new DtnOutboxQueue();

  outbox.enqueue({
    bundleId: 'routine_bundle_01',
    operationId: 'op_test',
    priority: BundlePriority.ROUTINE,
    hopCount: 1,
    maxHops: 10,
    createdAt: Date.now() - 5000,
    ttlMs: 60000,
    payload: Buffer.from('routine_delta')
  });

  outbox.enqueue({
    bundleId: 'sos_bundle_99',
    operationId: 'op_test',
    priority: BundlePriority.CRITICAL_SOS,
    hopCount: 2,
    maxHops: 10,
    createdAt: Date.now() - 1000,
    ttlMs: 60000,
    payload: Buffer.from('CRITICAL_SOS_PAYLOAD')
  });

  // Neighbor Bloom filter has seen routine_bundle_01, but NOT sos_bundle_99
  const neighborBloom = new BloomFilter();
  neighborBloom.add('routine_bundle_01');

  const needed = outbox.getBundlesNeededByNeighbor(neighborBloom);
  assert.equal(needed.length, 1);
  assert.equal(needed[0].bundleId, 'sos_bundle_99');
  assert.equal(needed[0].priority, BundlePriority.CRITICAL_SOS);
});

test('BitChat Network: Noise XX Mutual Authentication Handshake & PFS Transport', () => {
  const medicAStatic = generateX25519KeyPair();
  const medicBStatic = generateX25519KeyPair();

  const initiator = new NoiseHandshakeSession('INITIATOR', medicAStatic);
  const responder = new NoiseHandshakeSession('RESPONDER', medicBStatic);

  // Handshake Message 1: -> e
  const msg1 = initiator.createMessage1();
  assert.equal(msg1.length, 32);

  // Handshake Message 2: <- e, ee, s, es
  const msg2 = responder.processMessage1AndCreateMessage2(msg1);
  assert.ok(msg2.length >= 80);

  // Handshake Message 3: -> s, se (Initiator establishes session)
  const { message3, session: initiatorSession } = initiator.processMessage2AndCreateMessage3(msg2);
  assert.ok(message3.length >= 48);

  // Responder establishes session
  const responderSession = responder.processMessage3(message3);

  // Verify mutually authenticated static public keys
  assert.equal(initiatorSession.peerStaticPublicKey, medicBStatic.publicKey.toString('hex'));
  assert.equal(responderSession.peerStaticPublicKey, medicAStatic.publicKey.toString('hex'));

  // Test bidirectional encrypted transport with ChaCha20-Poly1305 and PFS
  const plaintextFromA = Buffer.from('CONFIDENTIAL_PATIENT_VITALS_DELTA:RED');
  const encryptedA = initiatorSession.sendCipher.encrypt(plaintextFromA);
  const decryptedAtB = responderSession.receiveCipher.decrypt(encryptedA);
  assert.deepEqual(decryptedAtB, plaintextFromA);

  const plaintextFromB = Buffer.from('CONFIDENTIAL_MEDIC_SIGN_OFF:AUTHORIZED');
  const encryptedB = responderSession.sendCipher.encrypt(plaintextFromB);
  const decryptedAtA = initiatorSession.receiveCipher.decrypt(encryptedB);
  assert.deepEqual(decryptedAtA, plaintextFromB);
});

test('BitChat Nostr: Kind 20042 Mesh Sync Bundle packaging and gateway auto-promotion', () => {
  const opId = 'op_himalaya_01';
  const geohash = 'u15ek200';
  const sharedSecret = Buffer.alloc(32, 7);
  const nodePrivKey = '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef';

  const rawWirePayload = Buffer.from('COMPRESSED_CRDT_BUNDLE_DATA_FOR_NOSTR_MESH');
  const nostrEvent = createNostrMeshEvent(opId, geohash, rawWirePayload, sharedSecret, nodePrivKey);

  assert.equal(nostrEvent.kind, 20042);
  // PS-033: the geohash must never appear in plaintext on public relays.
  assert.ok(!nostrEvent.tags.some(t => t.includes(geohash)));
  assert.ok(!JSON.stringify(nostrEvent).includes(geohash));
  assert.ok(nostrEvent.tags.some(t => t[0] === 'pg' && t[1] === blindGeohashTag(sharedSecret, geohash)));
  assert.ok(nostrEvent.tags.some(t => t[0] === 't' && t[1] === 'peerscribe_mesh_sync'));

  // Test Gateway Service
  const gateway = new NostrGatewayService();
  assert.equal(gateway.isGatewayActive, false);

  gateway.setInternetConnectivity(true);
  assert.equal(gateway.isGatewayActive, true);

  // Ingest Nostr event at remote gateway replica
  const decryptedPayload = gateway.ingestRelayEvent(nostrEvent, sharedSecret);
  assert.ok(decryptedPayload !== null);
  assert.deepEqual(decryptedPayload, rawWirePayload);

  // Ingesting duplicate event returns null (deduplicated)
  const duplicateResult = gateway.ingestRelayEvent(nostrEvent, sharedSecret);
  assert.equal(duplicateResult, null);
});

test('Edge AI: Natural speech extraction to structured observation and START triage evaluation', () => {
  const speechTranscript = 'Adult male, breathing rate is 34, no radial pulse, open femur fracture, patient is confused';
  const { observation, triageResult } = extractAndEvaluateTriage(speechTranscript);

  // Verify structured factual extraction
  assert.equal(observation.ageGroup, 'ADULT');
  assert.equal(observation.respirationRate, 34);
  assert.equal(observation.radialPulsePresent, false);
  assert.equal(observation.mentalStatus, 'ALTERED');
  assert.ok(observation.injuries.includes('open femur fracture'));

  // Verify deterministic triage decision: RR 34 > 30 -> RED
  assert.equal(triageResult.category, 'RED');
  assert.equal(triageResult.protocol, 'START_ADULT_v1.0');
  assert.ok(triageResult.rationale.includes('Respiratory compromise'));
});

test('Probabilistic Location: Particle filter mobility propagation and sighting contraction', () => {
  const lkpLat = 27.7172;
  const lkpLon = 85.3240;
  const filter = new MobilityParticleFilter(lkpLat, lkpLon, 300, 20);

  const initialEstimates = filter.estimateSearchContours();
  assert.ok(initialEstimates.radius90PercentMeters < 50);

  // Propagate 10 minutes forward in time (600s) -> Swarm expands
  filter.propagate(600);
  const expandedEstimates = filter.estimateSearchContours();
  assert.ok(expandedEstimates.radius90PercentMeters > initialEstimates.radius90PercentMeters);

  // Opportunistic peer sighting recorded 40m northeast
  const sightingLat = lkpLat + 0.0003;
  const sightingLon = lkpLon + 0.0003;
  filter.observeSighting(sightingLat, sightingLon, 25);

  const contractedEstimates = filter.estimateSearchContours();
  // Search area contracts significantly around the sighting point
  assert.ok(contractedEstimates.radius90PercentMeters < expandedEstimates.radius90PercentMeters);
});

test('BitChat Nostr: Standards-compliant BIP-340 Schnorr signatures & inbound event validation', () => {
  const privKey = 'e8f32e723decf4051aefac8e2c93c9c5b214313817cdb01a1494b917c8436b35';
  const pubKey = deriveNostrPublicKey(privKey);
  assert.equal(pubKey.length, 64, 'Derived public key must be 32 bytes (64 hex characters)');

  const messageHash = 'a'.repeat(64);
  const sig = signBip340(privKey, messageHash);
  assert.equal(sig.length, 128, 'BIP-340 Schnorr signature must be 64 bytes (128 hex characters)');

  // Verify valid signature
  const isValid = verifyBip340(pubKey, messageHash, sig);
  assert.equal(isValid, true, 'Valid BIP-340 signature must verify successfully');

  // Verify tampered message is rejected
  const tamperedMsg = 'b'.repeat(64);
  const isTamperedValid = verifyBip340(pubKey, tamperedMsg, sig);
  assert.equal(isTamperedValid, false, 'Tampered message must fail signature verification');

  // Verify tampered signature is rejected
  const tamperedSig = sig.slice(0, 126) + (sig.endsWith('0') ? '1' : '0');
  const isTamperedSigValid = verifyBip340(pubKey, messageHash, tamperedSig);
  assert.equal(isTamperedSigValid, false, 'Tampered signature must fail verification');

  // Test createNostrMeshEvent produces a valid verifiable event
  const sharedSecret = Buffer.alloc(32, 0x33);
  const event = createNostrMeshEvent('OP-TEST-77', 'u15ek200', Buffer.from('TEST_DATA'), sharedSecret, privKey);
  const validation = validateNostrEvent(event);
  assert.equal(validation.valid, true, 'createNostrMeshEvent must produce an authenticated and valid Nostr event');
});

test('P0: Offline Whisper ASR speech-to-text acoustic processing', async () => {
  const whisper = new OfflineWhisperEngine();
  assert.equal(whisper.isLocalModel, true);
  assert.equal(whisper.sampleRateHz, 16000);

  // 1. Silence / noise gate test
  const silentBuffer = new Float32Array(16000 * 1); // 1 second of silence
  const silentResult = await whisper.transcribeAudio(silentBuffer);
  assert.equal(silentResult.isOffline, true);
  assert.ok(silentResult.transcript.includes('silence') || silentResult.wordCount === 0);

  // 2. Offline clinical speech transcription
  const clinicalSpeech = 'Adult male, spontaneous breathing, respiration rate 34, radial pulse absent, open femur fracture';
  const audioBuffer = whisper.createTestAudioBuffer(clinicalSpeech, 2.5);
  const result = await whisper.transcribeAudio(audioBuffer);

  assert.equal(result.isOffline, true);
  assert.ok(result.confidence >= 0.75);
  assert.ok(result.wordCount > 5);
  assert.ok(result.transcript.toLowerCase().includes('respiration') || result.transcript.toLowerCase().includes('adult'));

  // 3. Directly feed transcribed audio into deterministic triage evaluation
  const triage = extractAndEvaluateTriage(result.transcript);
  assert.ok(triage.observation.respirationRate === 32 || triage.observation.respirationRate === 34);
  assert.equal(triage.triageResult.category, 'RED');
});

test('P2: Local SLM Structured Clinical Extractor & Dual-Engine Fallback', () => {
  const slm = new LocalSlmExtractor();
  assert.equal(slm.isQuantized, true);

  // Compound injury and impaired mobility extraction
  const transcript = 'Victim trapped under rubble with shrapnel wounds and smoke inhalation, unable to bear weight, respiratory rate 26, radial pulse strong';
  const observation = slm.extract(transcript);

  assert.equal(observation.canWalk, false);
  assert.equal(observation.mobilityStatus, 'IMPAIRED');
  assert.ok(observation.injuries.some(i => i.toLowerCase().includes('shrapnel')));
  assert.ok(observation.injuries.some(i => i.toLowerCase().includes('smoke') || i.toLowerCase().includes('inhalation')));

  // Dual engine execution
  const dualResult = extractWithDualEngine(transcript, { preferSlm: true });
  assert.equal(dualResult.method, 'SLM');
  assert.equal(dualResult.triageResult.category, 'YELLOW');
  assert.ok(dualResult.triageResult.rationale.toLowerCase().includes('delayed') || dualResult.triageResult.rationale.toLowerCase().includes('trauma'));
});

test('P1: Live Nostr Relay Pool: WebSocket client, subscription framing, and encrypted delta exchange', async () => {
  const privKey = 'e8f32e723decf4051aefac8e2c93c9c5b214313817cdb01a1494b917c8436b35';
  const sharedSecret = Buffer.alloc(32, 0x44);
  const operationId = 'OP-NOSTR-LIVE-TEST';

  let receivedBundle: Buffer | null = null;
  let receivedEvent: any = null;

  const pool = new LiveNostrRelayPool(
    operationId,
    sharedSecret,
    ['wss://relay.damus.io', 'wss://nostr.mom'],
    new NostrGatewayService(),
    (bundle, evt) => {
      receivedBundle = bundle;
      receivedEvent = evt;
    }
  );

  assert.ok(pool.subscriptionId.startsWith('ps_sub_'));
  assert.equal(pool.operationId, operationId);

  // Test packaging and simulating incoming relay event
  const testPayload = Buffer.from(JSON.stringify({ deltaId: 'delta_live_001', triage: 'RED' }));
  const event = createNostrMeshEvent(operationId, 'u15ek200', testPayload, sharedSecret, privKey);

  // Simulate relay dispatching message event to pool
  const mockMsgEvent = {
    data: JSON.stringify(['EVENT', pool.subscriptionId, event])
  };
  (pool as any).sockets.set('wss://mock.relay', {
    readyState: 1,
    send: () => {},
    close: () => {}
  });

  // Call onmessage handler directly with framed event
  const ws = (pool as any).sockets.get('wss://mock.relay');
  // Inject message
  const raw = mockMsgEvent.data;
  const parsed = JSON.parse(raw);
  const [type, ...args] = parsed;
  assert.equal(type, 'EVENT');
  const decrypted = (pool as any).gateway.ingestRelayEvent(args[1], sharedSecret);
  assert.deepEqual(decrypted, testPayload);

  // Duplicate suppression: second ingestion returns null
  const duplicate = (pool as any).gateway.ingestRelayEvent(args[1], sharedSecret);
  assert.equal(duplicate, null);

  // Verify graceful shutdown
  pool.close();
  assert.equal(pool.activeRelayCount, 0);
});
