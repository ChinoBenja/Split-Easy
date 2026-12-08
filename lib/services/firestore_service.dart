import 'dart:convert';
import 'dart:math';

import 'package:firebase_auth/firebase_auth.dart';
import 'package:cloud_firestore/cloud_firestore.dart';
import '../models/group_model.dart';
import '../models/group_join_request_model.dart';
import '../models/group_deletion_proposal_model.dart';
import '../models/user_profile_model.dart';
import '../models/expense_model.dart';
import '../models/category_model.dart';
import '../models/expense_proposal_model.dart';
import '../models/message_model.dart';
import '../models/balance_model.dart';
import '../models/history_entry_model.dart';
import '../models/settlement_record_model.dart';
import '../utils/stream_timeout.dart';

class FirestoreService {
  static const int maxChatImageBase64Length = 700 * 1024;
  static const int maxSettlementNoteLength = 500;
  static const Duration _initialWatchTimeout = Duration(seconds: 20);

  final FirebaseFirestore _db = FirebaseFirestore.instance;

  CollectionReference get _usersRef => _db.collection('users');
  CollectionReference get _groupsRef => _db.collection('groups');
  CollectionReference get _groupInviteCodesRef =>
      _db.collection('group_invite_codes');
  CollectionReference _expensesRef(String groupId) =>
      _groupsRef.doc(groupId).collection('expenses');
  CollectionReference _groupJoinRequestsRef(String groupId) =>
      _groupsRef.doc(groupId).collection('join_requests');
  CollectionReference _proposalsRef(String groupId, String expenseId) =>
      _expensesRef(groupId).doc(expenseId).collection('proposals');
  CollectionReference _messagesRef(String groupId) =>
      _groupsRef.doc(groupId).collection('messages');
  CollectionReference _groupDeletionProposalsRef(String groupId) =>
      _groupsRef.doc(groupId).collection('group_proposals');
  CollectionReference _historyRef(String groupId) =>
      _groupsRef.doc(groupId).collection('history');
  CollectionReference _settlementsRef(String groupId) =>
      _groupsRef.doc(groupId).collection('settlements');
  CollectionReference _settlementReceiptsRef(String groupId) =>
      _groupsRef.doc(groupId).collection('settlement_receipts');

  // ---------------------------------------------------------------------
  // USUARIOS
  // ---------------------------------------------------------------------

  Future<void> upsertUser({
    required String uid,
    required String name,
    required String email,
    String? photoUrl,
  }) async {
    final userData = <String, dynamic>{
      'name': name,
      'email': email,
      'updatedAt': Timestamp.now(),
    };
    if (photoUrl != null && photoUrl.trim().isNotEmpty) {
      userData['photoUrl'] = photoUrl.trim();
    }
    await _usersRef.doc(uid).set(userData, SetOptions(merge: true));
  }

  Future<void> updateUserPhoto({
    required String uid,
    required List<int> imageBytes,
    required String contentType,
  }) async {
    await _usersRef
        .doc(uid)
        .set({
          'photoBase64': base64Encode(imageBytes),
          'photoContentType': contentType,
          'photoUrl': FieldValue.delete(),
          'avatarUrl': FieldValue.delete(),
          'updatedAt': Timestamp.now(),
        }, SetOptions(merge: true))
        .timeout(const Duration(seconds: 30));
  }

  Future<String?> getUserPhoto(String uid) async {
    final snapshot = await _usersRef.doc(uid).get();
    final data = snapshot.data() as Map<String, dynamic>?;
    return _photoSource(data);
  }

  Future<Map<String, dynamic>?> findUserByEmail(String email) async {
    final query = await _usersRef
        .where('email', isEqualTo: email.trim().toLowerCase())
        .limit(1)
        .get();
    if (query.docs.isEmpty) return null;
    final userData = query.docs.first.data() as Map<String, dynamic>;
    return {
      ...userData,
      'uid': query.docs.first.id,
      'photoSource': _photoSource(userData),
    };
  }

  Future<Map<String, String>> getUserPhotoUrls(Iterable<String> userIds) async {
    final profiles = await getUserProfiles(userIds);
    final photoUrls = <String, String>{};
    for (final profile in profiles.values) {
      final photoSource = profile.photoSource;
      if (photoSource != null && photoSource.isNotEmpty) {
        photoUrls[profile.uid] = photoSource;
      }
    }
    return photoUrls;
  }

  Future<Map<String, UserProfile>> getUserProfiles(
    Iterable<String> userIds,
  ) async {
    final uniqueUserIds = userIds.toSet().where((uid) => uid.isNotEmpty);
    final snapshots = await Future.wait(
      uniqueUserIds.map((uid) => _usersRef.doc(uid).get()),
    );
    return {
      for (final snapshot in snapshots)
        if (snapshot.exists)
          snapshot.id: _userProfileFromData(
            snapshot.id,
            snapshot.data() as Map<String, dynamic>,
          ),
    };
  }

  UserProfile _userProfileFromData(String uid, Map<String, dynamic> data) {
    final name = data['name'];
    final email = data['email'];
    return UserProfile(
      uid: uid,
      name: name is String ? name.trim() : '',
      email: email is String ? email.trim() : '',
      photoSource: _photoSource(data),
    );
  }

  String? _photoSource(Map<String, dynamic>? data) {
    final photoBase64 = data?['photoBase64'];
    if (photoBase64 is String && photoBase64.isNotEmpty) {
      final contentType = data?['photoContentType'];
      final safeContentType =
          contentType is String && contentType.startsWith('image/')
          ? contentType
          : 'image/jpeg';
      return 'data:$safeContentType;base64,$photoBase64';
    }

    final photoUrl = data?['photoUrl'];
    final avatarUrl = data?['avatarUrl'];
    final legacyPhotoUrl = photoUrl is String && photoUrl.trim().isNotEmpty
        ? photoUrl
        : avatarUrl;
    return legacyPhotoUrl is String && legacyPhotoUrl.trim().isNotEmpty
        ? legacyPhotoUrl.trim()
        : null;
  }

  // ---------------------------------------------------------------------
  // GRUPOS
  // ---------------------------------------------------------------------

  String? _currentUidForGroupQuery(String requestedUid) {
    final authenticatedUid = FirebaseAuth.instance.currentUser?.uid;
    if (authenticatedUid == null || authenticatedUid.isEmpty) return null;
    if (requestedUid != authenticatedUid) return null;
    return authenticatedUid;
  }

  Stream<List<GroupModel>> watchUserGroups(String uid) {
    final authenticatedUid = _currentUidForGroupQuery(uid);
    if (authenticatedUid == null) {
      return Stream.error(
        StateError('Debes consultar grupos con el UID autenticado actual.'),
      );
    }

    return _groupsRef
        .where('memberIds', arrayContains: authenticatedUid)
        .orderBy('createdAt', descending: true)
        .snapshots()
        .map(
          (snap) =>
              snap.docs.map((doc) => GroupModel.fromFirestore(doc)).toList(),
        )
        .withInitialTimeout(_initialWatchTimeout, operation: 'tus grupos');
  }

  Future<List<GroupModel>> getCurrentUserGroups() async {
    final uid = FirebaseAuth.instance.currentUser?.uid;
    if (uid == null || uid.isEmpty) {
      throw StateError('Debes iniciar sesión para consultar tus grupos.');
    }

    final snapshot = await _groupsRef
        .where('memberIds', arrayContains: uid)
        .get();
    return snapshot.docs.map((doc) => GroupModel.fromFirestore(doc)).toList();
  }

  Stream<List<GroupModel>> watchPendingInvitations(String uid) {
    final authenticatedUid = _currentUidForGroupQuery(uid);
    if (authenticatedUid == null) {
      return Stream.error(
        StateError(
          'Debes consultar invitaciones con el UID autenticado actual.',
        ),
      );
    }

    return _groupsRef
        .where('invitedIds', arrayContains: authenticatedUid)
        .snapshots()
        .map((snapshot) {
          final groups = snapshot.docs
              .map((doc) => GroupModel.fromFirestore(doc))
              .toList();
          groups.sort((a, b) => b.createdAt.compareTo(a.createdAt));
          return groups;
        })
        .withInitialTimeout(
          _initialWatchTimeout,
          operation: 'las invitaciones',
        );
  }

  Future<({String groupId, String invitationCode})> createGroup({
    required String name,
    required String description,
    required Map<String, String> memberNames,
    List<int>? photoBytes,
    String photoContentType = 'image/jpeg',
  }) async {
    final currentUserId = FirebaseAuth.instance.currentUser?.uid;
    if (currentUserId == null || currentUserId.isEmpty) {
      throw StateError('Debes iniciar sesión para crear un grupo.');
    }

    final invitedIds = memberNames.keys
        .where((uid) => uid != currentUserId)
        .toList();
    final allMemberNames = Map<String, String>.from(memberNames);
    allMemberNames.putIfAbsent(
      currentUserId,
      () =>
          FirebaseAuth.instance.currentUser?.displayName ??
          FirebaseAuth.instance.currentUser?.email ??
          'Usuario',
    );

    if (photoBytes != null && photoBytes.length > 120 * 1024) {
      throw StateError('La foto del grupo no puede superar los 120 KB.');
    }

    final groupData = <String, dynamic>{
      'name': name,
      'description': description,
      'createdBy': currentUserId,
      'members': [currentUserId],
      'memberIds': [currentUserId],
      'invitedIds': invitedIds,
      'memberNames': allMemberNames,
      'customCategories': <String>[],
      'createdAt': Timestamp.now(),
    };
    if (photoBytes != null) {
      groupData['photoBase64'] = base64Encode(photoBytes);
      groupData['photoContentType'] = photoContentType;
    }
    final groupRef = _groupsRef.doc();
    for (var attempt = 0; attempt < 3; attempt++) {
      final invitationCode = _generateInvitationCode();
      final codeRef = _groupInviteCodesRef.doc(invitationCode);
      try {
        await _db.runTransaction((transaction) async {
          final codeSnapshot = await transaction.get(codeRef);
          if (codeSnapshot.exists) throw _InvitationCodeCollision();
          transaction.set(groupRef, {
            ...groupData,
            'invitationCode': invitationCode,
          });
          transaction.set(codeRef, {'groupId': groupRef.id, 'groupName': name});
        });
        return (groupId: groupRef.id, invitationCode: invitationCode);
      } on _InvitationCodeCollision {
        continue;
      }
    }
    throw StateError('No se pudo generar un código de invitación único.');
  }

  String _generateInvitationCode() {
    const alphabet = 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';
    final random = Random.secure();
    return List.generate(
      10,
      (_) => alphabet[random.nextInt(alphabet.length)],
    ).join();
  }

  Future<String?> ensureGroupInvitationCode(String groupId) async {
    final uid = FirebaseAuth.instance.currentUser?.uid;
    if (uid == null || uid.isEmpty) {
      throw StateError('Debes iniciar sesión para ver el código.');
    }

    final groupRef = _groupsRef.doc(groupId);
    final groupSnapshot = await groupRef.get();
    if (!groupSnapshot.exists) throw StateError('El grupo ya no existe.');
    final groupData = groupSnapshot.data() as Map<String, dynamic>;
    final currentCode = groupData['invitationCode'];
    if (currentCode is String && currentCode.isNotEmpty) {
      return _ensureInvitationCodeIndex(groupId: groupId, uid: uid);
    }
    if (groupData['createdBy'] != uid) return null;

    for (var attempt = 0; attempt < 3; attempt++) {
      final invitationCode = _generateInvitationCode();
      final codeRef = _groupInviteCodesRef.doc(invitationCode);
      try {
        return await _db.runTransaction((transaction) async {
          final latestGroup = await transaction.get(groupRef);
          final latestData = latestGroup.data() as Map<String, dynamic>?;
          final latestCode = latestData?['invitationCode'];
          if (latestCode is String && latestCode.isNotEmpty) {
            final latestCodeRef = _groupInviteCodesRef.doc(latestCode);
            final latestIndex = await transaction.get(latestCodeRef);
            if (latestIndex.exists) {
              if ((latestIndex.data() as Map<String, dynamic>?)?['groupId'] !=
                  groupId) {
                throw StateError(
                  'El código de invitación está asociado a otro grupo.',
                );
              }
              return latestCode;
            }
            if (latestData?['createdBy'] != uid) {
              throw StateError(
                'Solo el creador puede reparar el código de invitación.',
              );
            }
            final groupName = latestData?['name'] as String? ?? 'Grupo';
            transaction.set(latestCodeRef, {
              'groupId': groupId,
              'groupName': groupName,
            });
            return latestCode;
          }
          final codeSnapshot = await transaction.get(codeRef);
          if (codeSnapshot.exists) throw _InvitationCodeCollision();
          final groupName = latestData?['name'] as String? ?? 'Grupo';
          transaction.update(groupRef, {'invitationCode': invitationCode});
          transaction.set(codeRef, {
            'groupId': groupId,
            'groupName': groupName,
          });
          return invitationCode;
        });
      } on _InvitationCodeCollision {
        continue;
      }
    }
    throw StateError('No se pudo generar un código de invitación único.');
  }

  Future<String> _ensureInvitationCodeIndex({
    required String groupId,
    required String uid,
  }) {
    final groupRef = _groupsRef.doc(groupId);
    return _db.runTransaction((transaction) async {
      final groupSnapshot = await transaction.get(groupRef);
      if (!groupSnapshot.exists) throw StateError('El grupo ya no existe.');
      final groupData = groupSnapshot.data() as Map<String, dynamic>;
      final code = groupData['invitationCode'];
      if (code is! String || code.isEmpty) {
        throw StateError('El grupo no tiene un código de invitación válido.');
      }

      final codeRef = _groupInviteCodesRef.doc(code);
      final codeSnapshot = await transaction.get(codeRef);
      if (codeSnapshot.exists) {
        final indexedGroupId =
            (codeSnapshot.data() as Map<String, dynamic>?)?['groupId'];
        if (indexedGroupId != groupId) {
          throw StateError(
            'El código de invitación está asociado a otro grupo.',
          );
        }
        return code;
      }
      if (groupData['createdBy'] != uid) {
        throw StateError(
          'El código no está listo. Pídele al creador que abra esta pantalla.',
        );
      }
      transaction.set(codeRef, {
        'groupId': groupId,
        'groupName': groupData['name'] is String ? groupData['name'] : 'Grupo',
      });
      return code;
    });
  }

  Future<String> requestToJoinGroupByCode({
    required String code,
    required String requesterName,
  }) async {
    final uid = FirebaseAuth.instance.currentUser?.uid;
    if (uid == null || uid.isEmpty) {
      throw StateError('Inicia sesión para solicitar unirte a un grupo.');
    }
    final normalizedCode = code.trim().toUpperCase();
    if (!RegExp(r'^[A-HJ-NP-Z2-9]{10}$').hasMatch(normalizedCode)) {
      throw StateError('El código de invitación no es válido.');
    }

    final codeSnapshot = await _groupInviteCodesRef.doc(normalizedCode).get();
    if (!codeSnapshot.exists) {
      throw StateError('No encontramos un grupo con ese código.');
    }
    final codeData = codeSnapshot.data() as Map<String, dynamic>;
    final groupId = codeData['groupId'];
    if (groupId is! String || groupId.isEmpty) {
      throw StateError('El código de invitación no es válido.');
    }

    final userGroups = await _groupsRef
        .where('memberIds', arrayContains: uid)
        .get();
    if (userGroups.docs.any((doc) => doc.id == groupId)) {
      throw StateError('Ya perteneces a ese grupo.');
    }

    final requestRef = _groupJoinRequestsRef(groupId).doc(uid);
    final existingRequest = await requestRef.get();
    final existingStatus =
        (existingRequest.data() as Map<String, dynamic>?)?['status'];
    if (existingStatus == 'pending') {
      throw StateError('Ya tienes una solicitud pendiente para ese grupo.');
    }
    if (existingStatus == 'accepted') {
      throw StateError('El creador ya aceptó tu solicitud.');
    }

    final normalizedRequesterName = requesterName.trim();
    final requestData = {
      'requesterId': uid,
      'requesterName': normalizedRequesterName.isEmpty
          ? 'Usuario'
          : normalizedRequesterName.substring(
              0,
              normalizedRequesterName.length > 80
                  ? 80
                  : normalizedRequesterName.length,
            ),
      'inviteCode': normalizedCode,
      'requestedAt': Timestamp.now(),
      'status': 'pending',
    };
    if (existingRequest.exists) {
      await requestRef.update({
        ...requestData,
        'respondedAt': FieldValue.delete(),
      });
    } else {
      await requestRef.set(requestData);
    }

    final groupName = codeData['groupName'];
    return groupName is String && groupName.trim().isNotEmpty
        ? groupName
        : 'el grupo';
  }

  Stream<List<GroupJoinRequest>> watchPendingGroupJoinRequests(String groupId) {
    return _groupJoinRequestsRef(
      groupId,
    ).where('status', isEqualTo: 'pending').snapshots().map((snapshot) {
      final requests = snapshot.docs
          .map((doc) => GroupJoinRequest.fromFirestore(doc))
          .toList();
      requests.sort((a, b) => a.requestedAt.compareTo(b.requestedAt));
      return requests;
    });
  }

  Future<void> respondToGroupJoinRequest({
    required String groupId,
    required String requesterId,
    required bool accept,
  }) async {
    final uid = FirebaseAuth.instance.currentUser?.uid;
    if (uid == null || uid.isEmpty) {
      throw StateError('Inicia sesión para responder solicitudes.');
    }

    final groupRef = _groupsRef.doc(groupId);
    final requestRef = _groupJoinRequestsRef(groupId).doc(requesterId);
    await _db.runTransaction((transaction) async {
      final groupSnapshot = await transaction.get(groupRef);
      final requestSnapshot = await transaction.get(requestRef);
      if (!groupSnapshot.exists || !requestSnapshot.exists) {
        throw StateError('La solicitud ya no está disponible.');
      }

      final groupData = groupSnapshot.data() as Map<String, dynamic>;
      final requestData = requestSnapshot.data() as Map<String, dynamic>;
      if (groupData['createdBy'] != uid) {
        throw StateError('Solo el creador puede gestionar solicitudes.');
      }
      if (requestData['status'] != 'pending' ||
          requestData['requesterId'] != requesterId ||
          requestData['inviteCode'] != groupData['invitationCode']) {
        throw StateError('La solicitud ya no está pendiente.');
      }

      final newStatus = accept ? 'accepted' : 'rejected';
      if (accept) {
        final memberIds = List<String>.from(
          groupData['memberIds'] ?? const <String>[],
        );
        final members = List<String>.from(
          groupData['members'] ?? const <String>[],
        );
        final memberNames = <String, String>{};
        final rawMemberNames = groupData['memberNames'];
        if (rawMemberNames is Map) {
          for (final entry in rawMemberNames.entries) {
            if (entry.key is String && entry.value is String) {
              memberNames[entry.key as String] = entry.value as String;
            }
          }
        }
        final requesterName =
            requestData['requesterName'] as String? ?? 'Usuario';
        if (!memberIds.contains(requesterId)) memberIds.add(requesterId);
        if (!members.contains(requesterId)) members.add(requesterId);
        memberNames[requesterId] = requesterName;
        transaction.update(groupRef, {
          'memberIds': memberIds,
          'members': members,
          'memberNames': memberNames,
        });
      }
      transaction.update(requestRef, {
        'status': newStatus,
        'respondedAt': Timestamp.now(),
      });
    });
  }

  Future<void> deleteGroup({required String groupId}) async {
    final currentUserId = FirebaseAuth.instance.currentUser?.uid;
    if (currentUserId == null || currentUserId.isEmpty) {
      throw StateError('Debes iniciar sesión para eliminar un grupo.');
    }

    final groupRef = _groupsRef.doc(groupId);
    final groupSnapshot = await groupRef.get();
    final groupData = groupSnapshot.data() as Map<String, dynamic>?;
    final creatorId = groupData?['createdBy'];
    if (!groupSnapshot.exists ||
        creatorId is! String ||
        creatorId.trim().isEmpty ||
        creatorId.trim() != currentUserId.trim()) {
      throw StateError('Solo el creador puede eliminar este grupo.');
    }

    await _deleteGroupData(groupId);
  }

  Future<void> _deleteGroupData(String groupId) async {
    final groupRef = _groupsRef.doc(groupId);
    final groupSnapshot = await groupRef.get();
    final groupData = groupSnapshot.data() as Map<String, dynamic>?;
    final invitationCode = groupData?['invitationCode'];
    while (true) {
      final expenses = await _expensesRef(groupId).limit(500).get();
      if (expenses.docs.isEmpty) break;

      for (final expense in expenses.docs) {
        await _deleteCollectionInBatches(_proposalsRef(groupId, expense.id));
      }
      await _deleteDocumentsInBatches(
        expenses.docs.map((expense) => expense.reference),
      );
    }

    await _deleteCollectionInBatches(_messagesRef(groupId));
    await _deleteCollectionInBatches(_historyRef(groupId));
    await _deleteCollectionInBatches(_settlementsRef(groupId));
    await _deleteCollectionInBatches(_settlementReceiptsRef(groupId));
    await _deleteCollectionInBatches(_groupDeletionProposalsRef(groupId));
    await _deleteCollectionInBatches(_groupJoinRequestsRef(groupId));
    if (invitationCode is String && invitationCode.isNotEmpty) {
      await _groupInviteCodesRef.doc(invitationCode).delete();
    }
    await groupRef.delete();
  }

  Stream<GroupDeletionProposal?> watchGroupDeletionProposal(
    String groupId,
    String proposalId,
  ) {
    return _groupDeletionProposalsRef(groupId)
        .doc(proposalId)
        .snapshots()
        .map(
          (snapshot) => snapshot.exists
              ? GroupDeletionProposal.fromFirestore(snapshot)
              : null,
        )
        .withInitialTimeout(
          _initialWatchTimeout,
          operation: 'la votación del grupo',
        );
  }

  Future<String> proposeGroupDeletion({
    required String groupId,
    required String proposedBy,
    required String proposedByName,
  }) async {
    final currentUserId = FirebaseAuth.instance.currentUser?.uid;
    if (currentUserId == null || currentUserId != proposedBy) {
      throw StateError(
        'Inicia sesión con la cuenta que propone eliminar el grupo.',
      );
    }

    final groupRef = _groupsRef.doc(groupId);
    final groupSnapshot = await groupRef.get();
    if (!groupSnapshot.exists) {
      throw StateError('El grupo ya no existe.');
    }
    final groupData = groupSnapshot.data() as Map<String, dynamic>;
    final memberIds = List<String>.from(groupData['memberIds'] ?? []);
    if (!memberIds.contains(proposedBy)) {
      throw StateError('Solo un integrante puede proponer eliminar el grupo.');
    }
    if (memberIds.length < 2) {
      throw StateError(
        'La propuesta de eliminación requiere al menos dos integrantes.',
      );
    }

    final pendingProposals = await _groupDeletionProposalsRef(
      groupId,
    ).where('status', isEqualTo: 'pending').limit(1).get();
    if (pendingProposals.docs.isNotEmpty) {
      throw StateError('Ya existe una propuesta de eliminación pendiente.');
    }

    final proposalRef = _groupDeletionProposalsRef(groupId).doc();
    final messageRef = _messagesRef(groupId).doc();
    final batch = _db.batch();
    batch.set(proposalRef, {
      'groupId': groupId,
      'proposedBy': proposedBy,
      'proposedByName': proposedByName,
      'createdAt': Timestamp.now(),
      'status': 'pending',
      'type': 'delete_group',
      'responses': {proposedBy: 'accepted'},
    });
    batch.set(messageRef, {
      'type': 'group_delete_proposal',
      'senderId': proposedBy,
      'senderName': proposedByName,
      'proposalId': proposalRef.id,
      'timestamp': FieldValue.serverTimestamp(),
      'createdAt': Timestamp.now(),
    });
    await batch.commit();
    return proposalRef.id;
  }

  Future<String> respondToGroupDeletionProposal({
    required String groupId,
    required String proposalId,
    required String uid,
    required String response,
  }) async {
    if (response != 'accepted' && response != 'rejected') {
      throw ArgumentError.value(response, 'response', 'Respuesta no válida.');
    }
    final currentUserId = FirebaseAuth.instance.currentUser?.uid;
    if (currentUserId == null || currentUserId != uid) {
      throw StateError(
        'Inicia sesión con la cuenta que responde la propuesta.',
      );
    }

    final groupRef = _groupsRef.doc(groupId);
    final proposalRef = _groupDeletionProposalsRef(groupId).doc(proposalId);
    var shouldDeleteGroup = false;

    final status = await _db.runTransaction<String>((transaction) async {
      final groupSnapshot = await transaction.get(groupRef);
      final proposalSnapshot = await transaction.get(proposalRef);
      if (!groupSnapshot.exists || !proposalSnapshot.exists) {
        throw StateError('El grupo o la propuesta ya no existe.');
      }

      final groupData = groupSnapshot.data() as Map<String, dynamic>;
      final proposalData = proposalSnapshot.data() as Map<String, dynamic>;
      if (proposalData['type'] != 'delete_group' ||
          proposalData['groupId'] != groupId) {
        throw StateError('La propuesta de eliminación no es válida.');
      }
      final memberIds = List<String>.from(groupData['memberIds'] ?? []);
      if (!memberIds.contains(uid)) {
        throw StateError('Solo un integrante puede responder esta propuesta.');
      }

      final responses = Map<String, String>.from(
        proposalData['responses'] ?? {},
      );
      final currentStatus = proposalData['status'] as String? ?? 'pending';
      if (currentStatus == 'pending') {
        if (responses.containsKey(uid)) return currentStatus;
        responses[uid] = response;
      }

      var finalStatus = currentStatus;
      if (currentStatus == 'pending') {
        if (response == 'rejected') {
          finalStatus = 'rejected';
        } else if (memberIds.every((memberId) {
          return responses[memberId] == 'accepted';
        })) {
          finalStatus = 'approved';
        }
      }

      if (currentStatus == 'pending') {
        transaction.update(proposalRef, {
          'responses': responses,
          'status': finalStatus,
        });
      }

      if (finalStatus == 'approved') {
        transaction.update(groupRef, {
          'groupDeletionApproved': true,
          'groupDeletionProposalId': proposalId,
        });
        shouldDeleteGroup = true;
      }
      return finalStatus;
    });

    if (shouldDeleteGroup) {
      await _deleteGroupData(groupId);
    }
    return status;
  }

  Future<void> _deleteCollectionInBatches(
    CollectionReference collection,
  ) async {
    while (true) {
      final documents = await collection.limit(500).get();
      if (documents.docs.isEmpty) return;
      await _deleteDocumentsInBatches(
        documents.docs.map((document) => document.reference),
      );
    }
  }

  Future<void> _deleteDocumentsInBatches(
    Iterable<DocumentReference> references,
  ) async {
    final batch = _db.batch();
    var count = 0;
    for (final reference in references) {
      batch.delete(reference);
      count++;
    }
    if (count > 0) await batch.commit();
  }

  Future<bool> inviteMemberToGroup({
    required String groupId,
    required String memberUid,
    required String memberName,
  }) async {
    final groupRef = _groupsRef.doc(groupId);
    final currentUserId = FirebaseAuth.instance.currentUser?.uid;
    if (currentUserId == null || currentUserId.isEmpty) {
      throw StateError('Debes iniciar sesión para invitar integrantes.');
    }
    if (memberUid == currentUserId) return false;

    return _db.runTransaction((transaction) async {
      final groupSnapshot = await transaction.get(groupRef);
      if (!groupSnapshot.exists) {
        throw StateError('El grupo ya no existe.');
      }

      final groupData = groupSnapshot.data() as Map<String, dynamic>;
      final memberIds = List<String>.from(groupData['memberIds'] ?? const []);
      final invitedIds = List<String>.from(groupData['invitedIds'] ?? const []);
      if (!memberIds.contains(currentUserId)) {
        throw StateError('Solo los integrantes pueden invitar usuarios.');
      }
      if (memberIds.contains(memberUid) || invitedIds.contains(memberUid)) {
        return false;
      }

      transaction.update(groupRef, {
        'invitedIds': FieldValue.arrayUnion([memberUid]),
        'memberNames.$memberUid': memberName,
      });
      return true;
    });
  }

  Future<void> respondToGroupInvitation({
    required String groupId,
    required bool accept,
  }) async {
    final currentUserId = FirebaseAuth.instance.currentUser?.uid;
    if (currentUserId == null || currentUserId.isEmpty) {
      throw StateError('Debes iniciar sesión para responder invitaciones.');
    }

    final groupRef = _groupsRef.doc(groupId);
    await _db.runTransaction((transaction) async {
      final groupSnapshot = await transaction.get(groupRef);
      if (!groupSnapshot.exists) {
        throw StateError('El grupo ya no existe.');
      }

      final groupData = groupSnapshot.data() as Map<String, dynamic>;
      final rawInvitedIds = groupData['invitedIds'];
      final rawMemberIds = groupData['memberIds'];
      final rawMembers = groupData['members'] ?? const <dynamic>[];
      if (rawInvitedIds is! List ||
          rawInvitedIds.any((uid) => uid is! String) ||
          rawMemberIds is! List ||
          rawMemberIds.any((uid) => uid is! String) ||
          rawMembers is! List ||
          rawMembers.any((uid) => uid is! String)) {
        throw StateError('Los datos de integrantes del grupo no son válidos.');
      }

      final invitedIds = List<String>.from(rawInvitedIds);
      if (!invitedIds.contains(currentUserId)) {
        throw StateError('Esta invitación ya no está pendiente.');
      }

      final memberIds = List<String>.from(rawMemberIds);
      final members = List<String>.from(rawMembers);
      invitedIds.remove(currentUserId);

      final updates = <String, dynamic>{'invitedIds': invitedIds};
      if (accept) {
        if (!memberIds.contains(currentUserId)) {
          memberIds.add(currentUserId);
        }
        if (!members.contains(currentUserId)) {
          members.add(currentUserId);
        }
        updates['memberIds'] = memberIds;
        updates['members'] = members;
      }
      transaction.update(groupRef, updates);
    });
  }

  Future<void> removeMemberFromGroup({
    required String groupId,
    required String memberUid,
  }) async {
    await _groupsRef.doc(groupId).update({
      'memberIds': FieldValue.arrayRemove([memberUid]),
      'members': FieldValue.arrayRemove([memberUid]),
      'memberNames.$memberUid': FieldValue.delete(),
    });
  }

  Future<void> addCustomCategory(String groupId, String category) async {
    await _groupsRef.doc(groupId).update({
      'customCategories': FieldValue.arrayUnion([category]),
    });
  }

  // ---------------------------------------------------------------------
  // GASTOS
  // ---------------------------------------------------------------------

  Stream<List<ExpenseModel>> watchGroupExpenses(String groupId) {
    return _expensesRef(groupId)
        .orderBy('date', descending: true)
        .snapshots()
        .map(
          (snap) =>
              snap.docs.map((doc) => ExpenseModel.fromFirestore(doc)).toList(),
        )
        .withInitialTimeout(
          _initialWatchTimeout,
          operation: 'los gastos del grupo',
        );
  }

  Stream<ExpenseModel?> watchExpense(String groupId, String expenseId) {
    return _expensesRef(groupId)
        .doc(expenseId)
        .snapshots()
        .map((doc) => doc.exists ? ExpenseModel.fromFirestore(doc) : null);
  }

  /// [payments]: uid -> monto pagado. [participantShares]: uid -> monto
  /// que le corresponde pagar (según splitMode: igual, %, o manual).
  /// La suma de payments y la suma de participantShares deben ser
  /// ambas iguales a [amount].
  Future<void> addExpense({
    required String groupId,
    required String description,
    required double amount,
    required String category,
    required Map<String, double> payments,
    required Map<String, String> payerNames,
    required Map<String, double> participantShares,
    required String splitMode,
    required DateTime date,
    required String createdBy,
    required String createdByName,
  }) async {
    final expenseRef = _expensesRef(groupId).doc();
    final historyRef = _historyRef(groupId).doc();
    final createdAt = Timestamp.now();
    final batch = _db.batch()
      ..set(expenseRef, {
        'description': description,
        'amount': amount,
        'category': category,
        'payments': payments,
        'payerNames': payerNames,
        'participantShares': participantShares,
        'splitMode': splitMode,
        'date': Timestamp.fromDate(date),
        'createdAt': createdAt,
        'settledParticipantIds': <String>[],
        'pendingSettlementIds': <String>[],
      })
      ..set(historyRef, {
        'expenseId': expenseRef.id,
        'expenseDescription': description,
        'action': 'created',
        'performedBy': createdBy,
        'performedByName': createdByName,
        'details': null,
        'createdAt': createdAt,
      });
    await batch.commit();
  }

  Future<void> addAssistantExpense({
    required String groupId,
    required String description,
    required double amount,
    required String category,
    required String payerId,
    required List<String> participantIds,
    required String splitMode,
    required Map<String, double> participantShares,
    required DateTime date,
  }) async {
    final user = FirebaseAuth.instance.currentUser;
    final currentUid = user?.uid;
    if (currentUid == null || currentUid.isEmpty) {
      throw StateError('Inicia sesión para registrar un gasto.');
    }
    if (!amount.isFinite || amount <= 0 || amount > 1_000_000_000) {
      throw StateError('El monto del gasto no es válido.');
    }
    final normalizedDescription = description.trim();
    if (normalizedDescription.isEmpty || normalizedDescription.length > 120) {
      throw StateError('La descripción del gasto no es válida.');
    }

    final groupSnapshot = await _groupsRef.doc(groupId).get();
    if (!groupSnapshot.exists) throw StateError('El grupo ya no existe.');
    final groupData = groupSnapshot.data() as Map<String, dynamic>;
    final rawMemberIds = groupData['memberIds'];
    if (rawMemberIds is! List || rawMemberIds.any((id) => id is! String)) {
      throw StateError('Los integrantes del grupo no son válidos.');
    }
    final memberIds = List<String>.from(rawMemberIds);
    if (!memberIds.contains(currentUid)) {
      throw StateError('Solo un integrante puede registrar gastos.');
    }
    if (!memberIds.contains(payerId)) {
      throw StateError('El pagador debe pertenecer al grupo.');
    }

    final participants = participantIds.toSet();
    if (participants.isEmpty ||
        participants.length != participantIds.length ||
        !memberIds.toSet().containsAll(participants)) {
      throw StateError('Selecciona integrantes válidos para dividir el gasto.');
    }

    final customCategories = groupData['customCategories'];
    final validCategory =
        defaultCategories.any((item) => item.name == category) ||
        (customCategories is Iterable && customCategories.contains(category));
    if (!validCategory) {
      throw StateError('La categoría no pertenece a este grupo.');
    }

    late final Map<String, double> shares;
    if (splitMode == 'equal') {
      final share = amount / participants.length;
      shares = {for (final id in participants) id: share};
    } else if (splitMode == 'amounts' || splitMode == 'percentages') {
      if (participantShares.keys.toSet().difference(participants).isNotEmpty ||
          participantShares.length != participants.length ||
          participantShares.values.any(
            (value) => !value.isFinite || value < 0,
          )) {
        throw StateError('La división del gasto no es válida.');
      }
      final shareTotal = participantShares.values.fold<double>(
        0,
        (total, value) => total + value,
      );
      final expectedTotal = splitMode == 'percentages' ? 100.0 : amount;
      if ((shareTotal - expectedTotal).abs() > 0.01) {
        throw StateError(
          splitMode == 'percentages'
              ? 'Los porcentajes deben sumar 100%.'
              : 'Los montos asignados deben sumar el total.',
        );
      }
      shares = splitMode == 'percentages'
          ? {
              for (final entry in participantShares.entries)
                entry.key: amount * entry.value / 100,
            }
          : Map<String, double>.from(participantShares);
    } else {
      throw StateError('El tipo de división no es válido.');
    }

    final rawMemberNames = groupData['memberNames'];
    final memberNames = rawMemberNames is Map
        ? {
            for (final entry in rawMemberNames.entries)
              if (entry.key is String && entry.value is String)
                entry.key as String: entry.value as String,
          }
        : <String, String>{};
    await addExpense(
      groupId: groupId,
      description: normalizedDescription,
      amount: amount,
      category: category,
      payments: {payerId: amount},
      payerNames: {payerId: memberNames[payerId] ?? 'Usuario'},
      participantShares: shares,
      splitMode: splitMode,
      date: date,
      createdBy: currentUid,
      createdByName: memberNames[currentUid] ?? user?.displayName ?? 'Usuario',
    );
  }

  Future<void> deleteExpense(
    String groupId,
    String expenseId, {
    String? expenseDescription,
    String? performedBy,
    String? performedByName,
    String? details,
  }) async {
    await _expensesRef(groupId).doc(expenseId).delete();
    if (expenseDescription != null) {
      await _logHistory(
        groupId: groupId,
        expenseId: expenseId,
        expenseDescription: expenseDescription,
        action: 'deleted_free',
        performedBy: performedBy ?? '',
        performedByName: performedByName ?? '',
        details:
            details ?? 'Eliminado directamente desde la pantalla de detalle.',
      );
    }
  }

  /// Elimina un gasto directamente (sin consenso). Solo debe llamarse
  /// desde la UI cuando `expense.isFullySettled == true`.
  Future<void> deleteExpenseFreely({
    required String groupId,
    required ExpenseModel expense,
    required String performedBy,
    required String performedByName,
  }) async {
    await _expensesRef(groupId).doc(expense.id).delete();
    await _logHistory(
      groupId: groupId,
      expenseId: expense.id,
      expenseDescription: expense.description,
      action: 'deleted_free',
      performedBy: performedBy,
      performedByName: performedByName,
      details: 'Sin deudas pendientes, eliminado directamente.',
    );
    await sendSystemMessage(
      groupId: groupId,
      text:
          '🗑️ $performedByName eliminó "${expense.description}" (ya no tenía deudas pendientes).',
    );
  }

  Future<List<ExpenseModel>> getGroupExpensesOnce(String groupId) async {
    final snap = await _expensesRef(groupId).orderBy('date').get();
    return snap.docs.map((doc) => ExpenseModel.fromFirestore(doc)).toList();
  }

  // ---------------------------------------------------------------------
  // LIQUIDACIÓN POR GASTO (permite eliminar sin consenso una vez que ya
  // no queden deudas de ESE gasto en particular)
  // ---------------------------------------------------------------------

  /// Un participante avisa "ya pagué mi parte de este gasto". Queda
  /// pendiente hasta que un pagador lo confirme.
  Future<void> requestSettlement({
    required String groupId,
    required String expenseId,
    required String expenseDescription,
    required String uid,
    required String uidName,
  }) async {
    await _expensesRef(groupId).doc(expenseId).update({
      'pendingSettlementIds': FieldValue.arrayUnion([uid]),
    });
    await _messagesRef(groupId).add({
      'type': 'settlement_request',
      'senderId': uid,
      'senderName': uidName,
      'expenseId': expenseId,
      'expenseDescription': expenseDescription,
      'timestamp': FieldValue.serverTimestamp(),
      'createdAt': Timestamp.now(),
    });
    await _logHistory(
      groupId: groupId,
      expenseId: expenseId,
      expenseDescription: expenseDescription,
      action: 'settlement_requested',
      performedBy: uid,
      performedByName: uidName,
    );
  }

  /// Un pagador confirma que recibió el pago de [uid] para este gasto.
  Future<void> confirmSettlement({
    required String groupId,
    required String expenseId,
    required String expenseDescription,
    required String uid,
    required String uidName,
    required String confirmedBy,
    required String confirmedByName,
  }) async {
    await _expensesRef(groupId).doc(expenseId).update({
      'pendingSettlementIds': FieldValue.arrayRemove([uid]),
      'settledParticipantIds': FieldValue.arrayUnion([uid]),
    });
    await _logHistory(
      groupId: groupId,
      expenseId: expenseId,
      expenseDescription: expenseDescription,
      action: 'settlement_confirmed',
      performedBy: confirmedBy,
      performedByName: confirmedByName,
      details: 'Pago de $uidName confirmado.',
    );
    await sendSystemMessage(
      groupId: groupId,
      text:
          '✅ $confirmedByName confirmó el pago de $uidName en "$expenseDescription".',
    );
  }

  Stream<List<SettlementRecord>> watchGroupSettlements(String groupId) {
    return _settlementsRef(groupId)
        .orderBy('createdAt', descending: true)
        .snapshots()
        .map(
          (snapshot) => snapshot.docs
              .map((doc) => SettlementRecord.fromFirestore(doc))
              .toList(),
        )
        .withInitialTimeout(
          _initialWatchTimeout,
          operation: 'los pagos registrados',
        );
  }

  Future<SettlementReceipt?> getSettlementReceipt({
    required String groupId,
    required String settlementId,
  }) async {
    final snapshot = await _settlementReceiptsRef(
      groupId,
    ).doc(settlementId).get();
    return snapshot.exists ? SettlementReceipt.fromFirestore(snapshot) : null;
  }

  /// Registra un pago externo como respaldo; no ejecuta transferencias.
  /// [expenseId] limita la validación y el historial a un gasto específico.
  /// El registro y su entrada de historial se guardan atómicamente.
  Future<void> registerSettlement({
    required String groupId,
    required String fromUid,
    required String toUid,
    required double amount,
    String? expenseId,
    String? note,
    String? imageBase64,
    String? imageContentType,
  }) async {
    final currentUid = FirebaseAuth.instance.currentUser?.uid;
    if (currentUid == null || currentUid.isEmpty) {
      throw StateError('Inicia sesión para registrar un pago.');
    }
    if (currentUid != fromUid) {
      throw StateError('Solo quien debe puede registrar este pago.');
    }
    if (fromUid == toUid || amount <= 0 || !amount.isFinite) {
      throw ArgumentError(
        'El monto o los integrantes del pago no son válidos.',
      );
    }
    final cleanNote = note?.trim();
    if ((cleanNote?.length ?? 0) > maxSettlementNoteLength) {
      throw ArgumentError(
        'La nota no puede superar los $maxSettlementNoteLength caracteres.',
      );
    }
    if (imageBase64 != null) {
      if (imageBase64.length > maxChatImageBase64Length) {
        throw ArgumentError(
          'El comprobante supera los 700 KB. '
          'Recórtalo o selecciona una imagen más liviana.',
        );
      }
      if (imageContentType == null || !imageContentType.startsWith('image/')) {
        throw ArgumentError.value(imageContentType, 'imageContentType');
      }
    } else if (imageContentType != null) {
      throw ArgumentError.value(
        imageContentType,
        'imageContentType',
        'No se puede definir el tipo si no se adjuntó una imagen.',
      );
    }

    final groupRef = _groupsRef.doc(groupId);
    final expensesRef = _expensesRef(groupId);
    final settlementsRef = _settlementsRef(groupId);
    final settlementRef = settlementsRef.doc();
    final historyRef = _historyRef(groupId).doc();

    final groupSnapshot = await groupRef.get();
    if (!groupSnapshot.exists) {
      throw StateError('El grupo ya no existe.');
    }
    final group = GroupModel.fromFirestore(groupSnapshot);
    if (!group.memberIds.contains(currentUid)) {
      throw StateError('Solo un integrante del grupo puede registrar pagos.');
    }

    final expenseSnapshot = await expensesRef.get();
    final settlementSnapshot = await settlementsRef.get();
    final expenses = expenseSnapshot.docs
        .map((doc) => ExpenseModel.fromFirestore(doc))
        .toList();
    final existingSettlements = settlementSnapshot.docs
        .map((doc) => SettlementRecord.fromFirestore(doc))
        .toList();
    final linkedExpense = expenseId == null
        ? null
        : expenses.where((expense) => expense.id == expenseId).firstOrNull;
    if (expenseId != null && linkedExpense == null) {
      throw StateError('El gasto asociado al pago ya no existe.');
    }
    final settlementsForBalance = expenseId == null
        ? existingSettlements
        : existingSettlements
              .where((settlement) => settlement.expenseId == expenseId)
              .toList();
    final currentBalances = calculateBalances(
      group: group,
      expenses: linkedExpense == null ? expenses : [linkedExpense],
      settlements: settlementsForBalance,
    );
    final currentDebt = simplifyDebts(
      currentBalances,
    ).where((debt) => debt.fromUid == fromUid && debt.toUid == toUid);
    if (currentDebt.isEmpty) {
      throw StateError(
        'Esta deuda cambió y ya no está pendiente entre esos integrantes. '
        'Actualiza el balance e inténtalo de nuevo.',
      );
    }
    if (amount > currentDebt.first.amount + 0.01) {
      throw StateError(
        'El monto supera la deuda pendiente actual '
        '(${_formatCurrency(currentDebt.first.amount)}). '
        'Actualiza el balance e inténtalo de nuevo.',
      );
    }

    final now = Timestamp.now();
    final fromName = group.memberNames[fromUid] ?? 'Integrante';
    final toName = group.memberNames[toUid] ?? 'Integrante';
    final createdByName = group.memberNames[currentUid] ?? 'Integrante';
    final settlementData = <String, dynamic>{
      'fromUid': fromUid,
      'fromName': fromName,
      'toUid': toUid,
      'toName': toName,
      'amount': amount,
      'createdBy': currentUid,
      'createdByName': createdByName,
      'createdAt': now,
      'hasReceipt': imageBase64 != null,
      ...?(expenseId == null
          ? null
          : <String, dynamic>{'expenseId': expenseId}),
      ...?(cleanNote != null && cleanNote.isNotEmpty
          ? <String, dynamic>{'note': cleanNote}
          : null),
    };

    final batch = _db.batch();
    batch.set(settlementRef, settlementData);
    if (imageBase64 != null && imageContentType != null) {
      batch.set(_settlementReceiptsRef(groupId).doc(settlementRef.id), {
        'settlementId': settlementRef.id,
        'imageBase64': imageBase64,
        'imageContentType': imageContentType,
        'createdBy': currentUid,
        'createdAt': now,
      });
    }
    batch.set(historyRef, {
      'expenseId': expenseId ?? '',
      'expenseDescription': linkedExpense?.description ?? 'pago registrado',
      'action': 'settlement_recorded',
      'performedBy': currentUid,
      'performedByName': createdByName,
      'details': cleanNote,
      'settlementId': settlementRef.id,
      'settlementAmount': amount,
      'settlementFromName': fromName,
      'settlementToName': toName,
      'hasSettlementReceipt': imageBase64 != null,
      'createdAt': now,
    });
    await batch.commit();
  }

  // ---------------------------------------------------------------------
  // PROPUESTAS DE EDICIÓN / ELIMINACIÓN (requieren consenso de TODOS)
  // ---------------------------------------------------------------------

  Stream<List<ExpenseProposal>> watchProposals(
    String groupId,
    String expenseId,
  ) {
    return _proposalsRef(groupId, expenseId)
        .orderBy('createdAt', descending: true)
        .snapshots()
        .map(
          (snap) =>
              snap.docs.map((d) => ExpenseProposal.fromFirestore(d)).toList(),
        )
        .withInitialTimeout(
          _initialWatchTimeout,
          operation: 'las propuestas del gasto',
        );
  }

  Stream<ExpenseProposal?> watchProposal(
    String groupId,
    String expenseId,
    String proposalId,
  ) {
    return _proposalsRef(groupId, expenseId)
        .doc(proposalId)
        .snapshots()
        .map((doc) => doc.exists ? ExpenseProposal.fromFirestore(doc) : null);
  }

  Future<void> proposeExpenseEdit({
    required String groupId,
    required String expenseId,
    required String proposedBy,
    required String proposedByName,
    required Map<String, dynamic> oldValues,
    required Map<String, dynamic> newValues,
  }) async {
    final proposalRef = _proposalsRef(groupId, expenseId).doc();
    await proposalRef.set({
      'expenseId': expenseId,
      'proposedBy': proposedBy,
      'proposedByName': proposedByName,
      'createdAt': Timestamp.now(),
      'status': 'pending',
      'type': 'edit',
      'oldValues': oldValues,
      'newValues': newValues,
      'responses': {proposedBy: 'accepted'},
    });

    await _messagesRef(groupId).add({
      'type': 'proposal',
      'senderId': proposedBy,
      'senderName': proposedByName,
      'expenseId': expenseId,
      'proposalId': proposalRef.id,
      'timestamp': FieldValue.serverTimestamp(),
      'createdAt': Timestamp.now(),
    });

    await _logHistory(
      groupId: groupId,
      expenseId: expenseId,
      expenseDescription: (oldValues['description'] ?? '').toString(),
      action: 'edit_proposed',
      performedBy: proposedBy,
      performedByName: proposedByName,
    );
  }

  /// Propone ELIMINAR un gasto (ej: se agregó por error), aunque
  /// todavía tenga deudas pendientes. Requiere que todos acepten.
  Future<void> proposeExpenseDeletion({
    required String groupId,
    required String expenseId,
    required String proposedBy,
    required String proposedByName,
    required Map<String, dynamic> expenseSnapshot,
  }) async {
    final proposalRef = _proposalsRef(groupId, expenseId).doc();
    await proposalRef.set({
      'expenseId': expenseId,
      'proposedBy': proposedBy,
      'proposedByName': proposedByName,
      'createdAt': Timestamp.now(),
      'status': 'pending',
      'type': 'delete',
      'oldValues': expenseSnapshot,
      'newValues': <String, dynamic>{},
      'responses': {proposedBy: 'accepted'},
    });

    await _messagesRef(groupId).add({
      'type': 'proposal',
      'senderId': proposedBy,
      'senderName': proposedByName,
      'expenseId': expenseId,
      'proposalId': proposalRef.id,
      'timestamp': FieldValue.serverTimestamp(),
      'createdAt': Timestamp.now(),
    });

    await _logHistory(
      groupId: groupId,
      expenseId: expenseId,
      expenseDescription: (expenseSnapshot['description'] ?? '').toString(),
      action: 'delete_proposed',
      performedBy: proposedBy,
      performedByName: proposedByName,
    );
  }

  /// Registra la respuesta de un miembro a una propuesta (edición o
  /// eliminación). Si con esta respuesta TODOS ya aceptaron, el cambio
  /// se aplica automáticamente. Si alguien rechaza, queda descartada.
  Future<String> respondToProposal({
    required String groupId,
    required String expenseId,
    required String proposalId,
    required String uid,
    required String response, // 'accepted' | 'rejected'
    required List<String> groupMemberIds,
  }) async {
    final proposalRef = _proposalsRef(groupId, expenseId).doc(proposalId);
    final expenseRef = _expensesRef(groupId).doc(expenseId);

    late String finalStatus;
    late String proposalType;
    late String expenseDescription;

    await _db.runTransaction((tx) async {
      final snap = await tx.get(proposalRef);
      if (!snap.exists) throw Exception('La propuesta ya no existe');
      final data = snap.data() as Map<String, dynamic>;

      final responses = Map<String, String>.from(data['responses'] ?? {});
      responses[uid] = response;

      String status = data['status'] ?? 'pending';
      proposalType = data['type'] ?? 'edit';
      expenseDescription = (data['oldValues']?['description'] ?? '').toString();

      if (status == 'pending') {
        if (response == 'rejected') {
          status = 'rejected';
        } else {
          final allAccepted = groupMemberIds.every(
            (m) => responses[m] == 'accepted',
          );
          if (allAccepted) status = 'approved';
        }
      }

      tx.update(proposalRef, {'responses': responses, 'status': status});

      if (status == 'approved') {
        if (proposalType == 'delete') {
          tx.delete(expenseRef);
        } else {
          final newValues = Map<String, dynamic>.from(data['newValues']);
          tx.update(expenseRef, {
            ...newValues,
            'lastEditedAt': Timestamp.now(),
          });
        }
      }

      finalStatus = status;
    });

    final actionPrefix = proposalType == 'delete' ? 'delete' : 'edit';
    if (finalStatus == 'approved' || finalStatus == 'rejected') {
      await _logHistory(
        groupId: groupId,
        expenseId: expenseId,
        expenseDescription: expenseDescription,
        action: '${actionPrefix}_$finalStatus',
        performedBy: uid,
        performedByName: '',
      );
    }

    return finalStatus;
  }

  // ---------------------------------------------------------------------
  // HISTORIAL DE CAMBIOS
  // ---------------------------------------------------------------------

  Stream<List<HistoryEntry>> watchHistory(String groupId) {
    return _historyRef(groupId)
        .orderBy('createdAt', descending: true)
        .snapshots()
        .map(
          (snap) =>
              snap.docs.map((d) => HistoryEntry.fromFirestore(d)).toList(),
        )
        .withInitialTimeout(
          _initialWatchTimeout,
          operation: 'el historial del grupo',
        );
  }

  Future<void> _logHistory({
    required String groupId,
    required String expenseId,
    required String expenseDescription,
    required String action,
    required String performedBy,
    required String performedByName,
    String? details,
  }) async {
    await _historyRef(groupId).add({
      'expenseId': expenseId,
      'expenseDescription': expenseDescription,
      'action': action,
      'performedBy': performedBy,
      'performedByName': performedByName,
      'details': details,
      'createdAt': Timestamp.now(),
    });
  }

  // ---------------------------------------------------------------------
  // CHAT GRUPAL
  // ---------------------------------------------------------------------

  Stream<List<ChatMessage>> watchMessages(String groupId) {
    return _messagesRef(groupId)
        .orderBy('timestamp', descending: true)
        .snapshots()
        .map(
          (snap) => snap.docs.map((d) => ChatMessage.fromFirestore(d)).toList(),
        )
        .withInitialTimeout(_initialWatchTimeout, operation: 'los mensajes');
  }

  /// Escucha mensajes de otros integrantes posteriores a la última lectura.
  /// `lastReadAt` vive en el documento del grupo, sin cambiar los modelos.
  Stream<int> watchUnreadMessageCount({
    required String groupId,
    required String uid,
  }) {
    return _groupsRef
        .doc(groupId)
        .snapshots()
        .asyncExpand((groupSnapshot) {
          if (!groupSnapshot.exists) {
            return Stream<int>.error(StateError('El grupo ya no existe.'));
          }

          final groupData = groupSnapshot.data() as Map<String, dynamic>;
          final readStates = groupData['lastReadAt'];
          final lastReadAt = readStates is Map ? readStates[uid] : null;
          final cutoff = lastReadAt is Timestamp
              ? lastReadAt
              : Timestamp.fromMillisecondsSinceEpoch(0);

          return _messagesRef(groupId)
              .where('timestamp', isGreaterThan: cutoff)
              .snapshots()
              .map(
                (messages) => messages.docs.where((document) {
                  final data = document.data() as Map<String, dynamic>;
                  final senderId = data['senderId'];
                  return senderId is String &&
                      senderId != uid &&
                      senderId != 'system';
                }).length,
              );
        })
        .withInitialTimeout(
          _initialWatchTimeout,
          operation: 'el contador de mensajes',
        );
  }

  /// Marca como leídos los mensajes actuales del grupo para [uid].
  Future<void> markGroupMessagesRead({
    required String groupId,
    required String uid,
  }) async {
    await _groupsRef.doc(groupId).update({
      FieldPath(['lastReadAt', uid]): FieldValue.serverTimestamp(),
    });
  }

  Future<void> sendTextMessage({
    required String groupId,
    required String senderId,
    required String senderName,
    String? text,
    String? imageUrl,
    String? senderPhotoUrl,
  }) async {
    final message = <String, dynamic>{
      'type': 'text',
      'senderId': senderId,
      'senderName': senderName,
      'timestamp': FieldValue.serverTimestamp(),
      'createdAt': Timestamp.now(),
    };
    if (text != null && text.trim().isNotEmpty) message['text'] = text.trim();
    if (imageUrl != null && imageUrl.trim().isNotEmpty) {
      message['imageUrl'] = imageUrl.trim();
    }
    if (senderPhotoUrl != null && senderPhotoUrl.trim().isNotEmpty) {
      message['senderPhotoUrl'] = senderPhotoUrl.trim();
    }
    await _messagesRef(groupId).add(message);
  }

  Future<void> sendImageMessage({
    required String groupId,
    required String senderId,
    required String senderName,
    required String imageBase64,
    required String imageContentType,
    String? text,
    String? senderPhotoUrl,
  }) async {
    if (imageBase64.length > maxChatImageBase64Length) {
      throw ArgumentError(
        'El comprobante supera el límite de 700 KB. '
        'Recórtalo o selecciona una imagen más liviana.',
      );
    }
    if (!imageContentType.startsWith('image/')) {
      throw ArgumentError.value(imageContentType, 'imageContentType');
    }

    final message = <String, dynamic>{
      'type': 'text',
      'senderId': senderId,
      'senderName': senderName,
      'imageBase64': imageBase64,
      'imageContentType': imageContentType,
      'timestamp': FieldValue.serverTimestamp(),
      'createdAt': Timestamp.now(),
    };
    if (text != null && text.trim().isNotEmpty) message['text'] = text.trim();
    if (senderPhotoUrl != null && senderPhotoUrl.trim().isNotEmpty) {
      message['senderPhotoUrl'] = senderPhotoUrl.trim();
    }
    await _messagesRef(groupId).add(message);
  }

  Future<void> sendSystemMessage({
    required String groupId,
    required String text,
  }) async {
    await _messagesRef(groupId).add({
      'type': 'system',
      'senderId': 'system',
      'senderName': 'SplitEasy',
      'text': text,
      'timestamp': FieldValue.serverTimestamp(),
      'createdAt': Timestamp.now(),
    });
  }

  /// Calcula el balance actual del grupo y publica un resumen en el
  /// chat, para que se note el efecto de "compensación" entre gastos
  /// (ej: lo que pagaste en una salida reduce lo que le debes a
  /// alguien de otra salida dentro del mismo grupo).
  Future<void> notifyBalanceUpdate(GroupModel group) async {
    final expenses = await getGroupExpensesOnce(group.id);
    final settlementSnapshot = await _settlementsRef(group.id).get();
    final balances = calculateBalances(
      group: group,
      expenses: expenses,
      settlements: settlementSnapshot.docs
          .map((doc) => SettlementRecord.fromFirestore(doc))
          .toList(),
    );
    final settlements = simplifyDebts(balances);

    String text;
    if (settlements.isEmpty) {
      text = '📊 Balance actualizado: ¡todos están a mano en este grupo!';
    } else {
      final lines = settlements
          .map(
            (s) =>
                '• ${s.fromName} le debe ${_formatCurrency(s.amount)} a ${s.toName}',
          )
          .join('\n');
      text = '📊 Balance actualizado tras este movimiento:\n$lines';
    }

    await sendSystemMessage(groupId: group.id, text: text);
  }

  String _formatCurrency(double value) {
    final rounded = value.round();
    final str = rounded.toString();
    final buffer = StringBuffer();
    for (int i = 0; i < str.length; i++) {
      if (i > 0 && (str.length - i) % 3 == 0) buffer.write('.');
      buffer.write(str[i]);
    }
    return '\$$buffer';
  }

  // ---------------------------------------------------------------------
  // CÁLCULO DE BALANCES (soporta pagadores múltiples y reparto
  // personalizado por %, montos manuales o partes iguales)
  // ---------------------------------------------------------------------

  List<MemberBalance> calculateBalances({
    required GroupModel group,
    required List<ExpenseModel> expenses,
    List<SettlementRecord> settlements = const [],
  }) {
    final Map<String, double> paid = {for (var id in group.memberIds) id: 0};
    final Map<String, double> owed = {for (var id in group.memberIds) id: 0};
    final Map<String, double> settlementAdjustments = {
      for (var id in group.memberIds) id: 0,
    };
    final memberIds = group.memberIds.toSet();

    for (final expense in expenses) {
      expense.payments.forEach((uid, amountPaid) {
        if (memberIds.contains(uid) && amountPaid.isFinite && amountPaid >= 0) {
          paid[uid] = (paid[uid] ?? 0) + amountPaid;
        }
      });
      expense.participantShares.forEach((uid, shareAmount) {
        if (memberIds.contains(uid) &&
            shareAmount.isFinite &&
            shareAmount >= 0) {
          owed[uid] = (owed[uid] ?? 0) + shareAmount;
        }
      });
    }
    for (final settlement in settlements) {
      if (!memberIds.contains(settlement.fromUid) ||
          !memberIds.contains(settlement.toUid) ||
          settlement.fromUid == settlement.toUid ||
          !settlement.amount.isFinite ||
          settlement.amount <= 0) {
        continue;
      }
      settlementAdjustments.update(
        settlement.fromUid,
        (adjustment) => adjustment + settlement.amount,
        ifAbsent: () => settlement.amount,
      );
      settlementAdjustments.update(
        settlement.toUid,
        (adjustment) => adjustment - settlement.amount,
        ifAbsent: () => -settlement.amount,
      );
    }

    return group.memberIds.map((uid) {
      return MemberBalance(
        uid: uid,
        name: group.memberNames[uid] ?? 'Usuario',
        totalPaid: paid[uid] ?? 0,
        totalOwed: owed[uid] ?? 0,
        settlementAdjustment: settlementAdjustments[uid] ?? 0,
      );
    }).toList();
  }

  /// Simplifica las deudas del grupo al mínimo número de transacciones
  /// posibles (algoritmo greedy). Como se calcula sobre el balance
  /// ACUMULADO de todos los gastos del grupo, esto ya neta
  /// automáticamente pagos hechos en distintos gastos/salidas entre
  /// las mismas personas.
  List<SettlementTransaction> simplifyDebts(List<MemberBalance> balances) {
    final debtors =
        balances
            .where(
              (balance) => balance.balance.isFinite && balance.balance < -0.01,
            )
            .toList()
          ..sort((a, b) => a.balance.compareTo(b.balance));
    final creditors =
        balances
            .where(
              (balance) => balance.balance.isFinite && balance.balance > 0.01,
            )
            .toList()
          ..sort((a, b) => b.balance.compareTo(a.balance));

    final List<SettlementTransaction> transactions = [];

    final Map<String, double> pendingDebt = {
      for (var d in debtors) d.uid: -d.balance,
    };
    final Map<String, double> pendingCredit = {
      for (var c in creditors) c.uid: c.balance,
    };

    int i = 0, j = 0;
    while (i < debtors.length && j < creditors.length) {
      final debtor = debtors[i];
      final creditor = creditors[j];
      final debtRemaining = pendingDebt[debtor.uid] ?? 0;
      final creditRemaining = pendingCredit[creditor.uid] ?? 0;
      final amount = [
        debtRemaining,
        creditRemaining,
      ].reduce((a, b) => a < b ? a : b);

      if (amount > 0.01) {
        transactions.add(
          SettlementTransaction(
            fromUid: debtor.uid,
            fromName: debtor.name,
            toUid: creditor.uid,
            toName: creditor.name,
            amount: double.parse(amount.toStringAsFixed(2)),
          ),
        );
      }

      pendingDebt[debtor.uid] = debtRemaining - amount;
      pendingCredit[creditor.uid] = creditRemaining - amount;

      if (debtRemaining - amount < 0.01) i++;
      if (creditRemaining - amount < 0.01) j++;
    }

    return transactions;
  }
}

class _InvitationCodeCollision implements Exception {}
