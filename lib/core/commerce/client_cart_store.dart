import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'commerce_models.dart';

@immutable
class ClientCartItem {
  const ClientCartItem({
    required this.productId,
    required this.workshopId,
    required this.workshopName,
    required this.productName,
    required this.brand,
    required this.unitPriceCents,
    required this.quantity,
    required this.addedAt,
  });

  final String productId;
  final String workshopId;
  final String workshopName;
  final String productName;
  final String brand;
  final int unitPriceCents;
  final int quantity;
  final DateTime addedAt;

  String get key => '$workshopId:$productId';
  int get totalCents => unitPriceCents * quantity;

  ClientCartItem copyWith({int? quantity, int? unitPriceCents}) =>
      ClientCartItem(
        productId: productId,
        workshopId: workshopId,
        workshopName: workshopName,
        productName: productName,
        brand: brand,
        unitPriceCents: unitPriceCents ?? this.unitPriceCents,
        quantity: quantity ?? this.quantity,
        addedAt: addedAt,
      );

  Map<String, dynamic> toJson() => {
    'product_id': productId,
    'workshop_id': workshopId,
    'workshop_name': workshopName,
    'product_name': productName,
    'brand': brand,
    'unit_price_cents': unitPriceCents,
    'quantity': quantity,
    'added_at': addedAt.toIso8601String(),
  };

  factory ClientCartItem.fromJson(Map<String, dynamic> json) => ClientCartItem(
    productId: json['product_id']?.toString() ?? '',
    workshopId: json['workshop_id']?.toString() ?? '',
    workshopName: json['workshop_name']?.toString() ?? 'Taller',
    productName: json['product_name']?.toString() ?? 'Producto',
    brand: json['brand']?.toString() ?? '',
    unitPriceCents: (json['unit_price_cents'] as num?)?.toInt() ?? 0,
    quantity: (json['quantity'] as num?)?.toInt() ?? 1,
    addedAt:
        DateTime.tryParse(json['added_at']?.toString() ?? '') ?? DateTime.now(),
  );
}

/// Carrito persistente del cliente. Se mantiene separado por cuenta y no
/// depende del taller actualmente abierto, por eso permite comprar productos
/// de varios talleres sin perderlos al cambiar de directorio.
class ClientCartStore {
  static const _prefix = 'client_cart_v1_';
  static final ValueNotifier<int> revision = ValueNotifier<int>(0);

  String _key(String clientId) =>
      '$_prefix${clientId.trim().toLowerCase().replaceAll(RegExp(r'[^a-z0-9]'), '_')}';

  Future<List<ClientCartItem>> list(String clientId) async {
    final preferences = await SharedPreferences.getInstance();
    final raw = preferences.getString(_key(clientId));
    if (raw == null || raw.isEmpty) return const [];
    try {
      final decoded = jsonDecode(raw) as List;
      final items = decoded
          .whereType<Map>()
          .map((row) => ClientCartItem.fromJson(Map<String, dynamic>.from(row)))
          .where((item) => item.productId.isNotEmpty && item.workshopId.isNotEmpty)
          .toList();
      items.sort((a, b) => b.addedAt.compareTo(a.addedAt));
      return items;
    } catch (_) {
      return const [];
    }
  }

  Future<void> add({
    required String clientId,
    required CommerceProduct product,
    required String workshopName,
  }) async {
    final items = (await list(clientId)).toList();
    final index = items.indexWhere(
      (item) => item.productId == product.id && item.workshopId == product.workshopId,
    );
    if (index >= 0) {
      final current = items[index];
      items[index] = current.copyWith(
        quantity: (current.quantity + 1).clamp(1, product.stock).toInt(),
        unitPriceCents: product.priceCents,
      );
    } else {
      items.add(
        ClientCartItem(
          productId: product.id,
          workshopId: product.workshopId,
          workshopName: workshopName,
          productName: product.name,
          brand: product.brand,
          unitPriceCents: product.priceCents,
          quantity: 1,
          addedAt: DateTime.now(),
        ),
      );
    }
    await _save(clientId, items);
  }

  Future<void> setQuantity(
    String clientId,
    ClientCartItem item,
    int quantity,
  ) async {
    final items = (await list(clientId)).toList();
    final index = items.indexWhere((value) => value.key == item.key);
    if (index < 0) return;
    if (quantity < 1) {
      items.removeAt(index);
    } else {
      items[index] = item.copyWith(quantity: quantity);
    }
    await _save(clientId, items);
  }

  Future<void> remove(String clientId, ClientCartItem item) async {
    final items = (await list(clientId))
        .where((value) => value.key != item.key)
        .toList();
    await _save(clientId, items);
  }

  Future<void> _save(String clientId, List<ClientCartItem> items) async {
    final preferences = await SharedPreferences.getInstance();
    await preferences.setString(
      _key(clientId),
      jsonEncode(items.map((item) => item.toJson()).toList()),
    );
    revision.value++;
  }
}
