import 'package:cloud_firestore/cloud_firestore.dart';

class GroupJoinRequest {
  const GroupJoinRequest({
    required this.requesterId,
    required this.requesterName,
    required this.requestedAt,
  });

  final String requesterId;
  final String requesterName;
  final DateTime requestedAt;

  factory GroupJoinRequest.fromFirestore(DocumentSnapshot doc) {
    final rawData = doc.data();
    final data = rawData is Map ? rawData : const <Object?, Object?>{};
    final requestedAt = data['requestedAt'];
    return GroupJoinRequest(
      requesterId: data['requesterId'] is String
          ? data['requesterId'] as String
          : doc.id,
      requesterName: data['requesterName'] is String
          ? data['requesterName'] as String
          : 'Usuario',
      requestedAt: requestedAt is Timestamp
          ? requestedAt.toDate()
          : DateTime.fromMillisecondsSinceEpoch(0),
    );
  }
}
