import 'dart:async';

import 'package:flutter/material.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../networking/api_client.dart';

/// Bandeja compartida en la nube para avisos relevantes de la cuenta.
class AppNotificationsButton extends StatefulWidget {
  const AppNotificationsButton({super.key, this.color, this.onOpen});

  final Color? color;
  final FutureOr<void> Function(Map<String, dynamic> notification)? onOpen;

  @override
  State<AppNotificationsButton> createState() => _AppNotificationsButtonState();
}

class _AppNotificationsButtonState extends State<AppNotificationsButton> {
  SupabaseClient get _client => ApiClient().client;

  Stream<List<Map<String, dynamic>>> get _stream => _client
      .from('user_notifications')
      .stream(primaryKey: ['id'])
      .order('created_at', ascending: false)
      .limit(60)
      .map((rows) => rows.cast<Map<String, dynamic>>());

  @override
  void initState() {
    super.initState();
    _cleanupOldNotifications();
  }

  Future<void> _cleanupOldNotifications() async {
    if (!ApiClient.cloudEnabled || _client.auth.currentUser == null) return;
    try {
      // Solo se limpia la bandeja; facturas, órdenes y chats se conservan.
      await _client.rpc('cleanup_my_notifications');
    } catch (_) {
      // Una falla temporal de conexión no impide ver las notificaciones.
    }
  }

  Future<void> _open(List<Map<String, dynamic>> items) async {
    final unread = items
        .where((item) => item['read_at'] == null)
        .map((item) => item['id'].toString())
        .toList();
    if (unread.isNotEmpty) {
      // Abrir la bandeja es más importante que confirmar la lectura. Si una
      // política de seguridad demora o rechaza esta actualización, la persona
      // aún puede ver y abrir la notificación correspondiente.
      try {
        await _client
            .from('user_notifications')
            .update({'read_at': DateTime.now().toUtc().toIso8601String()})
            .inFilter('id', unread);
      } catch (_) {}
    }
    if (!mounted) return;
    await showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      backgroundColor: Colors.transparent,
      builder: (sheetContext) => SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 560),
            child: Container(
              height: 500,
              margin: const EdgeInsets.fromLTRB(12, 8, 12, 16),
              decoration: BoxDecoration(
                color: const Color(0xFF1B1E23),
                borderRadius: BorderRadius.circular(24),
                border: Border.all(color: const Color(0xFF363B44)),
                boxShadow: const [
                  BoxShadow(color: Colors.black54, blurRadius: 28),
                ],
              ),
              child: items.isEmpty
                  ? const Center(
                      child: Text(
                        'Todo está al día.',
                        style: TextStyle(color: Colors.white70),
                      ),
                    )
                  : ListView.builder(
                      padding: const EdgeInsets.fromLTRB(16, 16, 16, 24),
                      itemCount: items.length + 1,
                      itemBuilder: (_, index) {
                        if (index == 0) {
                          return const Padding(
                            padding: EdgeInsets.fromLTRB(4, 0, 4, 14),
                            child: Text(
                              'Notificaciones',
                              style: TextStyle(
                                color: Colors.white,
                                fontSize: 21,
                                fontWeight: FontWeight.w800,
                              ),
                            ),
                          );
                        }
                        final item = items[index - 1];
                        final created = DateTime.tryParse(
                          item['created_at']?.toString() ?? '',
                        )?.toLocal();
                        final when = created == null
                            ? ''
                            : '${created.day.toString().padLeft(2, '0')}/${created.month.toString().padLeft(2, '0')} · ${created.hour.toString().padLeft(2, '0')}:${created.minute.toString().padLeft(2, '0')}';
                        return Container(
                          margin: const EdgeInsets.only(bottom: 10),
                          decoration: BoxDecoration(
                            color: const Color(0xFF24282F),
                            borderRadius: BorderRadius.circular(16),
                          ),
                          child: ListTile(
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(16),
                            ),
                            leading: CircleAvatar(
                              backgroundColor:
                                  (widget.color ?? const Color(0xFFFF6A00))
                                      .withValues(alpha: .16),
                              child: Icon(
                                item['type'] == 'chat_message'
                                    ? Icons.forum_rounded
                                    : Icons.notifications_active_outlined,
                                color: widget.color ?? const Color(0xFFFF6A00),
                              ),
                            ),
                            title: Text(
                              item['title']?.toString() ?? 'Nueva notificación',
                              style: const TextStyle(
                                color: Colors.white,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                            subtitle: Text(
                              '${item['body'] ?? ''}${when.isEmpty ? '' : '\n$when'}',
                              maxLines: 3,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(color: Color(0xFFB6BBC4)),
                            ),
                            trailing: const Icon(
                              Icons.chevron_right_rounded,
                              color: Colors.white70,
                            ),
                            onTap: () async {
                              Navigator.of(sheetContext).pop();
                              await widget.onOpen?.call(item);
                            },
                          ),
                        );
                      },
                    ),
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (!ApiClient.cloudEnabled || _client.auth.currentUser == null) {
      return const Icon(Icons.notifications_none_rounded);
    }
    return StreamBuilder<List<Map<String, dynamic>>>(
      stream: _stream,
      builder: (context, snapshot) {
        final items = snapshot.data ?? const <Map<String, dynamic>>[];
        final unread = items.where((item) => item['read_at'] == null).length;
        return IconButton(
          tooltip: 'Notificaciones',
          onPressed: () => _open(items),
          icon: Badge(
            isLabelVisible: unread > 0,
            label: Text(unread > 9 ? '9+' : '$unread'),
            backgroundColor: widget.color ?? const Color(0xFFFF6A00),
            child: const Icon(Icons.notifications_none_rounded),
          ),
        );
      },
    );
  }
}
