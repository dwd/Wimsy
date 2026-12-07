/// A received XEP-0045 mediated or XEP-0249 direct room invitation that the
/// user has not yet accepted or declined. Held in memory only; it is never
/// persisted as a roster entry or bookmark.
class PendingRoomInvite {
  PendingRoomInvite({
    required this.roomJid,
    this.roomName,
    this.inviterJid,
    this.reason,
    this.password,
    this.mediated = false,
  });

  final String roomJid;
  final String? roomName;
  final String? inviterJid;
  final String? reason;
  final String? password;

  /// True when the invitation was relayed by the room (XEP-0045), so a
  /// decline can be sent back through the room.
  final bool mediated;

  String get displayName => roomName?.isNotEmpty == true ? roomName! : roomJid;
}
