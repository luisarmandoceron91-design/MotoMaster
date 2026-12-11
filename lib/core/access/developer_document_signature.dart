import '../networking/api_client.dart';

/// Firma que el propietario de la plataforma puede mostrar u ocultar en los
/// comprobantes y órdenes descargables de todos los talleres.
class DeveloperDocumentSignature {
  const DeveloperDocumentSignature({
    required this.enabled,
    required this.name,
    required this.title,
    required this.contact,
  });

  final bool enabled;
  final String name;
  final String title;
  final String contact;

  static const fallback = DeveloperDocumentSignature(
    enabled: true,
    name: 'luis armando ordoñez',
    title: 'Arquitecto y desarrollador de la aplicación',
    contact: 'luisarmandoceron91@gmail.com · 3207539325',
  );

  static Future<DeveloperDocumentSignature> load() async {
    if (!ApiClient.cloudEnabled || !ApiClient().isInitialized) return fallback;
    try {
      final raw = await ApiClient().client.rpc(
        'get_developer_document_signature',
      );
      if (raw is! Map) return fallback;
      final value = Map<String, dynamic>.from(raw);
      return DeveloperDocumentSignature(
        enabled: value['enabled'] is bool ? value['enabled'] as bool : true,
        name: _text(value['name'], fallback.name),
        title: _text(value['title'], fallback.title),
        contact: _text(value['contact'], fallback.contact),
      );
    } catch (_) {
      return fallback;
    }
  }

  static String _text(Object? value, String fallbackValue) {
    final text = value?.toString().trim() ?? '';
    return text.isEmpty ? fallbackValue : text;
  }
}
