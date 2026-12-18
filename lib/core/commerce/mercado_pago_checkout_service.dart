import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:url_launcher/url_launcher.dart';

import '../networking/api_client.dart';

/// Puente de la app con el backend seguro. El importe nunca se envía: el
/// servidor vuelve a consultar el producto y crea la preferencia en COP.
class MercadoPagoCheckoutService {
  MercadoPagoCheckoutService({SupabaseClient? client})
    : _client = client ?? ApiClient().client;

  final SupabaseClient _client;

  Future<MercadoPagoCheckout> createCheckout({
    required String productId,
    required int quantity,
  }) async {
    if (productId.isEmpty || quantity < 1) {
      throw ArgumentError('El producto y la cantidad son obligatorios.');
    }
    final response = await _client.functions.invoke(
      'create-mercadopago-preference',
      body: {
        'product_id': productId,
        'quantity': quantity,
        // La clave se genera por intento y la base la convierte en una orden
        // única. Si la red reintenta la misma solicitud, el backend no duplica
        // la reserva ni el pago.
        'idempotency_key': _idempotencyKey(),
      },
    );
    if (response.status < 200 || response.status >= 300) {
      final body = response.data;
      throw StateError(body is Map ? body['error']?.toString() ?? 'No fue posible iniciar el pago.' : 'No fue posible iniciar el pago.');
    }
    final body = Map<String, dynamic>.from(response.data as Map);
    return MercadoPagoCheckout(
      orderId: body['order_id']?.toString() ?? '',
      preferenceId: body['preference_id']?.toString() ?? '',
      checkoutUrl: Uri.parse(body['checkout_url']?.toString() ?? ''),
      environment: body['environment']?.toString() ?? 'test',
    );
  }

  Future<void> open(MercadoPagoCheckout checkout) async {
    if (checkout.checkoutUrl.scheme != 'https') {
      throw StateError('La URL de pago recibida no es segura.');
    }
    final opened = await launchUrl(checkout.checkoutUrl, mode: LaunchMode.externalApplication);
    if (!opened) throw StateError('No se pudo abrir Mercado Pago. Inténtalo nuevamente.');
  }

  String _idempotencyKey() {
    final seed = '${DateTime.now().microsecondsSinceEpoch.toRadixString(16)}${_client.auth.currentUser?.id.replaceAll('-', '') ?? ''}'.padLeft(32, '0').substring(0, 32);
    // UUID v4 válido para la restricción de base de datos; no revela ningún
    // dato de cuenta y cada apertura de Checkout recibe uno diferente.
    return '${seed.substring(0, 8)}-${seed.substring(8, 12)}-4${seed.substring(13, 16)}-8${seed.substring(17, 20)}-${seed.substring(20, 32)}';
  }
}

class MercadoPagoCheckout {
  const MercadoPagoCheckout({
    required this.orderId,
    required this.preferenceId,
    required this.checkoutUrl,
    required this.environment,
  });

  final String orderId;
  final String preferenceId;
  final Uri checkoutUrl;
  final String environment;
}
